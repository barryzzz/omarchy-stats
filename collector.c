/*
 * collector.c — Ultra-low-overhead native Linux telemetry collector for
 * Stats for Omarchy (io.github.barryzzz.stats).
 *
 * Designed for minimal RSS (~150 KB without NVML) and sub-millisecond bar ticks:
 *   - Kept-open file descriptors + pread() for /proc and /sys counters
 *   - Module bitmask filtering (disabled modules do zero syscalls)
 *   - Active-tab detail filtering (only the open tab queries heavy telemetry)
 *   - Zero NVMe SMART hwmon wakeups while panel is closed
 *   - Lazy NVML dlopen with util-only fast path (~0.09 ms) when bar-only
 *   - True idle pause (poll timeout = -1) when bar is hidden/fullscreen/locked
 *   - Clean exit on stdin EOF or parent death (PR_SET_PDEATHSIG)
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <malloc.h>
#include <math.h>
#include <net/if.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum {
    MOD_CPU     = 1 << 0,
    MOD_GPU     = 1 << 1,
    MOD_RAM     = 1 << 2,
    MOD_DISK    = 1 << 3,
    MOD_NET     = 1 << 4,
    MOD_SENSORS = 1 << 5,
    MOD_ALL     = 0x3F
};

typedef enum {
    TAB_NONE = 0,
    TAB_ALL,
    TAB_CPU,
    TAB_GPU,
    TAB_RAM,
    TAB_DISK,
    TAB_NET,
    TAB_SENSORS,
    TAB_SETTINGS
} DetailTab;

#define MAX_CORES 256
#define MAX_DISKS 32
#define MAX_MOUNTS 16
#define MAX_NICS 64
#define MAX_GPUS 8
#define MAX_TEMPS 128
#define MAX_FANS 32
#define MAX_POWERS 32
#define MAX_VOLTS 64
#define MAX_PROCS 2048
#define TOP_N 5

/* ---- Reusable JSON output buffer ---- */
typedef struct {
    char *data;
    size_t len;
    size_t cap;
} JsonBuf;

static void jbuf_init(JsonBuf *b, size_t initial) {
    b->cap = initial;
    b->len = 0;
    b->data = (char *)malloc(initial);
    if (b->data) b->data[0] = '\0';
}

static void jbuf_reset(JsonBuf *b) {
    b->len = 0;
    if (b->data) b->data[0] = '\0';
}

static void jbuf_reserve(JsonBuf *b, size_t extra) {
    if (b->len + extra + 1 <= b->cap) return;
    size_t ncap = b->cap ? b->cap * 2 : 65536;
    while (ncap < b->len + extra + 1) ncap *= 2;
    char *nd = (char *)realloc(b->data, ncap);
    if (!nd) return;
    b->data = nd;
    b->cap = ncap;
}

static void jbuf_raw(JsonBuf *b, const char *s, size_t n) {
    jbuf_reserve(b, n);
    if (!b->data) return;
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void jbuf_lit(JsonBuf *b, const char *s) {
    jbuf_raw(b, s, strlen(s));
}

static void jbuf_fmt(JsonBuf *b, const char *fmt, ...) {
    char tmp[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t sz = (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1;
        jbuf_raw(b, tmp, sz);
    }
}

static void jbuf_str(JsonBuf *b, const char *s) {
    jbuf_lit(b, "\"");
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            unsigned char c = *p;
            if (c == '"') jbuf_lit(b, "\\\"");
            else if (c == '\\') jbuf_lit(b, "\\\\");
            else if (c == '\n' || c == '\r' || c == '\t') jbuf_lit(b, " ");
            else if (c < 0x20) continue;
            else jbuf_raw(b, (const char *)p, 1);
        }
    }
    jbuf_lit(b, "\"");
}

static void jbuf_opt_d1(JsonBuf *b, bool has, double v) {
    if (!has || !isfinite(v)) jbuf_lit(b, "null");
    else jbuf_fmt(b, "%.1f", v);
}

static void jbuf_opt_int(JsonBuf *b, bool has, long long v) {
    if (!has) jbuf_lit(b, "null");
    else jbuf_fmt(b, "%lld", v);
}

/* ---- Helpers ---- */
static double mono_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static double wall_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static ssize_t pread_all(int fd, char *buf, size_t cap) {
    if (fd < 0 || cap < 2) return -1;
    ssize_t n = pread(fd, buf, cap - 1, 0);
    if (n < 0) return -1;
    buf[n] = '\0';
    return n;
}

static ssize_t read_file_str(const char *path, char *buf, size_t cap) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        if (cap > 0) buf[0] = '\0';
        return -1;
    }
    ssize_t n = read(fd, buf, cap - 1);
    close(fd);
    if (n < 0) {
        if (cap > 0) buf[0] = '\0';
        return -1;
    }
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ' || buf[n - 1] == '\t'))
        n--;
    buf[n] = '\0';
    return n;
}

static bool read_file_ll(const char *path, long long *out) {
    char buf[64];
    if (read_file_str(path, buf, sizeof(buf)) <= 0) return false;
    char *end = NULL;
    long long v = strtoll(buf, &end, 10);
    if (end == buf) return false;
    *out = v;
    return true;
}

static bool pread_ll(int fd, long long *out) {
    char buf[64];
    ssize_t n = pread_all(fd, buf, sizeof(buf));
    if (n <= 0) return false;
    char *end = NULL;
    long long v = strtoll(buf, &end, 10);
    if (end == buf) return false;
    *out = v;
    return true;
}

static void sanitize_inplace(char *s, size_t max_len) {
    if (!s) return;
    char *src = s;
    while (*src == ' ' || *src == '\t') src++;
    size_t i = 0;
    while (*src && i < max_len) {
        unsigned char c = (unsigned char)*src++;
        if (c == '\r' || c == '\n') c = ' ';
        else if (c < 0x20) continue;
        s[i++] = (char)c;
    }
    while (i > 0 && (s[i - 1] == ' ' || s[i - 1] == '\t')) i--;
    s[i] = '\0';
}

static bool str_contains_ci(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i]))
            i++;
        if (i == nlen) return true;
    }
    return false;
}

/* ---- CPU state ---- */
typedef struct {
    uint64_t f[10];
    bool valid;
} CpuTimes;

typedef struct {
    char model[72];
    int cores;
    int fd_stat;
    int fd_loadavg;
    int fd_uptime;
    CpuTimes prev_agg;
    CpuTimes prev_core[MAX_CORES];
    int prev_core_count;

    double usage_pct, user_pct, system_pct, iowait_pct, idle_pct;
    double per_core[MAX_CORES];
    int per_core_count;
    bool has_freq;
    int freq_avg_mhz, freq_max_mhz;
    double load[3];
    long long uptime_sec;
} CpuState;

static void cpu_parse_line(const char *line, CpuTimes *out) {
    memset(out, 0, sizeof(*out));
    const char *p = line;
    while (*p && *p != ' ' && *p != '\t') p++;
    int idx = 0;
    while (*p && idx < 10) {
        while (*p == ' ' || *p == '\t') p++;
        if (!isdigit((unsigned char)*p)) break;
        char *end = NULL;
        out->f[idx++] = strtoull(p, &end, 10);
        p = end;
    }
    out->valid = (idx >= 4);
}

static uint64_t cpu_total_ticks(const CpuTimes *t) {
    uint64_t s = 0;
    for (int i = 0; i < 10; i++) s += t->f[i];
    return s;
}

static void cpu_delta(const CpuTimes *prev, const CpuTimes *curr,
                      double *usage, double *user, double *sys, double *iowait, double *idle) {
    if (!prev->valid || !curr->valid) {
        *usage = 0; *user = 0; *sys = 0; *iowait = 0; *idle = 100.0;
        return;
    }
    uint64_t d[10];
    uint64_t tot = 0;
    for (int i = 0; i < 10; i++) {
        d[i] = curr->f[i] >= prev->f[i] ? (curr->f[i] - prev->f[i]) : 0;
        tot += d[i];
    }
    if (tot == 0) {
        *usage = 0; *user = 0; *sys = 0; *iowait = 0; *idle = 100.0;
        return;
    }
    uint64_t u = d[0] + d[1];
    uint64_t s = d[2] + d[5] + d[6] + d[7];
    uint64_t id = d[3];
    uint64_t iw = d[4];
    uint64_t busy = tot > (id + iw) ? (tot - id - iw) : 0;
    *usage = round((double)busy * 1000.0 / (double)tot) / 10.0;
    *user  = round((double)u * 1000.0 / (double)tot) / 10.0;
    *sys   = round((double)s * 1000.0 / (double)tot) / 10.0;
    *iowait = round((double)iw * 1000.0 / (double)tot) / 10.0;
    *idle  = round((double)(id + iw) * 1000.0 / (double)tot) / 10.0;
}

static void cpu_init(CpuState *c) {
    memset(c, 0, sizeof(*c));
    c->fd_stat = open("/proc/stat", O_RDONLY | O_CLOEXEC);
    c->fd_loadavg = open("/proc/loadavg", O_RDONLY | O_CLOEXEC);
    c->fd_uptime = open("/proc/uptime", O_RDONLY | O_CLOEXEC);

    FILE *f = fopen("/proc/cpuinfo", "r");
    if (f) {
        char line[256];
        while (fgets(line, sizeof(line), f)) {
            if (!strncmp(line, "processor", 9)) c->cores++;
            else if (!c->model[0] && (!strncmp(line, "model name", 10) || !strncmp(line, "Hardware", 8))) {
                char *col = strchr(line, ':');
                if (col) {
                    snprintf(c->model, sizeof(c->model), "%s", col + 1);
                    sanitize_inplace(c->model, 64);
                }
            }
        }
        fclose(f);
    }
    if (!c->model[0]) snprintf(c->model, sizeof(c->model), "CPU");
    if (c->cores <= 0) c->cores = (int)sysconf(_SC_NPROCESSORS_ONLN);
    if (c->cores <= 0) c->cores = 1;
}

static void cpu_read_freq(CpuState *c) {
    double sum = 0.0, mx = 0.0;
    int cnt = 0;
    char path[128];
    int limit = c->cores < MAX_CORES ? c->cores : MAX_CORES;
    for (int i = 0; i < limit; i++) {
        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq", i);
        long long khz = 0;
        if (read_file_ll(path, &khz) && khz > 0) {
            double mhz = (double)khz / 1000.0;
            sum += mhz;
            if (mhz > mx) mx = mhz;
            cnt++;
        }
    }
    if (cnt > 0) {
        c->has_freq = true;
        c->freq_avg_mhz = (int)llround(sum / cnt);
        c->freq_max_mhz = (int)llround(mx);
    } else {
        c->has_freq = false;
    }
}

static uint64_t cpu_sample(CpuState *c, bool want_cores, bool detail_cpu) {
    /* Only read 256 bytes when we just need aggregate "cpu " line! */
    char buf[16384];
    size_t read_sz = (want_cores || detail_cpu) ? sizeof(buf) : 256;
    ssize_t n = pread_all(c->fd_stat, buf, read_sz);
    CpuTimes agg = {0};
    int core_idx = 0;
    if (n > 0) {
        char *p = buf;
        while (*p) {
            char *nl = strchr(p, '\n');
            if (nl) *nl = '\0';
            if (!strncmp(p, "cpu ", 4)) {
                cpu_parse_line(p, &agg);
            } else if ((want_cores || detail_cpu) && !strncmp(p, "cpu", 3) && isdigit((unsigned char)p[3])) {
                if (core_idx < MAX_CORES) {
                    CpuTimes ct;
                    cpu_parse_line(p, &ct);
                    double u, us, sy, iw, id;
                    if (core_idx < c->prev_core_count) {
                        cpu_delta(&c->prev_core[core_idx], &ct, &u, &us, &sy, &iw, &id);
                    } else {
                        u = 0.0;
                    }
                    c->per_core[core_idx] = u;
                    c->prev_core[core_idx] = ct;
                    core_idx++;
                }
            } else if (strncmp(p, "cpu", 3) != 0) {
                break;
            }
            if (!nl) break;
            p = nl + 1;
        }
    }
    cpu_delta(&c->prev_agg, &agg, &c->usage_pct, &c->user_pct, &c->system_pct, &c->iowait_pct, &c->idle_pct);
    c->prev_agg = agg;
    if (want_cores || detail_cpu) {
        c->per_core_count = core_idx;
        c->prev_core_count = core_idx;
    } else {
        c->per_core_count = 0;
    }

    if (detail_cpu) {
        cpu_read_freq(c);
        char lb[128];
        if (pread_all(c->fd_loadavg, lb, sizeof(lb)) > 0) {
            sscanf(lb, "%lf %lf %lf", &c->load[0], &c->load[1], &c->load[2]);
        }
        if (pread_all(c->fd_uptime, lb, sizeof(lb)) > 0) {
            double up = 0;
            if (sscanf(lb, "%lf", &up) == 1) c->uptime_sec = (long long)up;
        }
    }
    return cpu_total_ticks(&agg);
}

/* ---- RAM state ---- */
typedef struct {
    int fd_meminfo;
    uint64_t total, used, avail, free_b, buffers, cached, active;
    uint64_t swap_total, swap_used;
    double used_pct, swap_pct;
    bool has_psi;
    double psi_avg10;
    const char *pressure;
} RamState;

static void ram_init(RamState *r) {
    memset(r, 0, sizeof(*r));
    r->fd_meminfo = open("/proc/meminfo", O_RDONLY | O_CLOEXEC);
    r->pressure = "normal";
}

static void ram_sample(RamState *r, bool detail_ram) {
    char buf[2560];
    ssize_t n = pread_all(r->fd_meminfo, buf, sizeof(buf));
    if (n <= 0) return;
    uint64_t mem_total = 0, mem_free = 0, mem_avail = 0, buffers = 0, cached = 0, srecl = 0;
    uint64_t active = 0, swap_total = 0, swap_free = 0;
    bool got_avail = false;

    char *p = buf;
    while (*p) {
        char *nl = strchr(p, '\n');
        if (nl) *nl = '\0';
        char *col = strchr(p, ':');
        if (col) {
            *col = '\0';
            const char *vstr = col + 1;
            while (*vstr == ' ' || *vstr == '\t') vstr++;
            uint64_t val = strtoull(vstr, NULL, 10) * 1024ULL;
            if (!strcmp(p, "MemTotal")) mem_total = val;
            else if (!strcmp(p, "MemFree")) mem_free = val;
            else if (!strcmp(p, "MemAvailable")) { mem_avail = val; got_avail = true; }
            else if (!strcmp(p, "Buffers")) buffers = val;
            else if (!strcmp(p, "Cached")) cached = val;
            else if (!strcmp(p, "Active")) active = val;
            else if (!strcmp(p, "SwapTotal")) swap_total = val;
            else if (!strcmp(p, "SwapFree")) swap_free = val;
            else if (!strcmp(p, "SReclaimable")) { srecl = val; break; }
        }
        if (!nl) break;
        p = nl + 1;
    }

    if (!got_avail) mem_avail = mem_free;
    r->total = mem_total;
    r->free_b = mem_free;
    r->avail = mem_avail;
    r->buffers = buffers;
    r->cached = cached + srecl;
    r->active = active;
    r->used = mem_total > mem_avail ? (mem_total - mem_avail) : 0;
    r->used_pct = mem_total > 0 ? round((double)r->used * 1000.0 / (double)mem_total) / 10.0 : 0.0;
    r->swap_total = swap_total;
    r->swap_used = swap_total > swap_free ? (swap_total - swap_free) : 0;
    r->swap_pct = swap_total > 0 ? round((double)r->swap_used * 1000.0 / (double)swap_total) / 10.0 : 0.0;

    r->has_psi = false;
    if (detail_ram) {
        char pbuf[256];
        if (read_file_str("/proc/pressure/memory", pbuf, sizeof(pbuf)) > 0) {
            char *pos = strstr(pbuf, "avg10=");
            if (pos) {
                r->psi_avg10 = strtod(pos + 6, NULL);
                r->has_psi = true;
            }
        }
    }
    if (r->used_pct >= 88.0 || (r->has_psi && r->psi_avg10 >= 15.0)) r->pressure = "critical";
    else if (r->used_pct >= 72.0 || (r->has_psi && r->psi_avg10 >= 3.0)) r->pressure = "warning";
    else r->pressure = "normal";
}

/* ---- Process top-N scanner (ONLY runs when detailTab is CPU or RAM) ---- */
typedef struct {
    int pid;
    uint64_t ticks;
} ProcPrev;

typedef struct {
    int pid;
    char name[36];
    double cpu_pct;
    uint64_t rss_bytes;
    double mem_pct;
} ProcTop;

typedef struct {
    ProcPrev prev[MAX_PROCS];
    int prev_count;
    uint64_t prev_total_ticks;
    long page_size;
    ProcTop top_cpu[TOP_N];
    int top_cpu_count;
    ProcTop top_ram[TOP_N];
    int top_ram_count;
} ProcScanner;

static int cmp_proc_prev(const void *a, const void *b) {
    const ProcPrev *pa = (const ProcPrev *)a;
    const ProcPrev *pb = (const ProcPrev *)b;
    return (pa->pid > pb->pid) - (pa->pid < pb->pid);
}

static bool find_prev_ticks(const ProcScanner *ps, int pid, uint64_t *out) {
    int lo = 0, hi = ps->prev_count - 1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        if (ps->prev[mid].pid == pid) { *out = ps->prev[mid].ticks; return true; }
        if (ps->prev[mid].pid < pid) lo = mid + 1;
        else hi = mid - 1;
    }
    return false;
}

static void proc_insert_cpu(ProcTop arr[TOP_N], int *cnt, const ProcTop *cand) {
    int pos = *cnt;
    if (pos == TOP_N && cand->cpu_pct <= arr[TOP_N - 1].cpu_pct) return;
    if (pos < TOP_N) (*cnt)++;
    else pos = TOP_N - 1;
    while (pos > 0 && cand->cpu_pct > arr[pos - 1].cpu_pct) {
        arr[pos] = arr[pos - 1];
        pos--;
    }
    arr[pos] = *cand;
}

static void proc_insert_ram(ProcTop arr[TOP_N], int *cnt, const ProcTop *cand) {
    int pos = *cnt;
    if (pos == TOP_N && cand->rss_bytes <= arr[TOP_N - 1].rss_bytes) return;
    if (pos < TOP_N) (*cnt)++;
    else pos = TOP_N - 1;
    while (pos > 0 && cand->rss_bytes > arr[pos - 1].rss_bytes) {
        arr[pos] = arr[pos - 1];
        pos--;
    }
    arr[pos] = *cand;
}

static void proc_scan(ProcScanner *ps, uint64_t total_cpu_ticks, uint64_t total_mem_bytes,
                      bool want_cpu, bool want_ram) {
    ps->top_cpu_count = 0;
    ps->top_ram_count = 0;
    if (!want_cpu && !want_ram) return;

    uint64_t delta_total = total_cpu_ticks > ps->prev_total_ticks
        ? (total_cpu_ticks - ps->prev_total_ticks) : 0;

    DIR *d = opendir("/proc");
    if (!d) return;
    int dfd = dirfd(d);

    ProcPrev curr[MAX_PROCS];
    int curr_count = 0;

    struct dirent *de;
    char path[64], buf[512];
    while ((de = readdir(d)) != NULL) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        int pid = atoi(de->d_name);
        if (pid <= 0) continue;

        snprintf(path, sizeof(path), "%.20s/stat", de->d_name);
        int fd = openat(dfd, path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n <= 0) continue;
        buf[n] = '\0';

        char *lp = strchr(buf, '(');
        char *rp = strrchr(buf, ')');
        if (!lp || !rp || rp <= lp) continue;

        char comm[36];
        size_t clen = (size_t)(rp - lp - 1);
        if (clen >= sizeof(comm)) clen = sizeof(comm) - 1;
        memcpy(comm, lp + 1, clen);
        comm[clen] = '\0';
        sanitize_inplace(comm, 32);

        /* Fields after ") ": field 1 is state, 12=utime, 13=stime, 22=rss (0-indexed: 11, 12, 21) */
        const char *p = rp + 2;
        uint64_t utime = 0, stime = 0;
        long long rss_pages = 0;
        int fi = 0;
        while (*p && fi <= 21) {
            while (*p == ' ') p++;
            if (!*p) break;
            if (fi == 11) utime = strtoull(p, NULL, 10);
            else if (fi == 12) stime = strtoull(p, NULL, 10);
            else if (fi == 21) rss_pages = strtoll(p, NULL, 10);
            while (*p && *p != ' ') p++;
            fi++;
        }

        if (want_cpu) {
            uint64_t pticks = utime + stime;
            if (curr_count < MAX_PROCS) {
                curr[curr_count].pid = pid;
                curr[curr_count].ticks = pticks;
                curr_count++;
            }
            uint64_t old_t = 0;
            if (delta_total > 0 && find_prev_ticks(ps, pid, &old_t) && pticks > old_t) {
                double pct = round((double)(pticks - old_t) * 1000.0 / (double)delta_total) / 10.0;
                if (pct > 0.0) {
                    ProcTop item = {0};
                    item.pid = pid;
                    snprintf(item.name, sizeof(item.name), "%s", comm);
                    item.cpu_pct = pct;
                    proc_insert_cpu(ps->top_cpu, &ps->top_cpu_count, &item);
                }
            }
        }
        if (want_ram && rss_pages > 0) {
            uint64_t rss = (uint64_t)rss_pages * (uint64_t)ps->page_size;
            ProcTop item = {0};
            item.pid = pid;
            snprintf(item.name, sizeof(item.name), "%s", comm);
            item.rss_bytes = rss;
            item.mem_pct = total_mem_bytes > 0
                ? round((double)rss * 1000.0 / (double)total_mem_bytes) / 10.0 : 0.0;
            proc_insert_ram(ps->top_ram, &ps->top_ram_count, &item);
        }
    }
    closedir(d);

    if (want_cpu) {
        qsort(curr, (size_t)curr_count, sizeof(ProcPrev), cmp_proc_prev);
        memcpy(ps->prev, curr, (size_t)curr_count * sizeof(ProcPrev));
        ps->prev_count = curr_count;
        ps->prev_total_ticks = total_cpu_ticks;
    }
}

/* ---- GPU (Lazy NVML + AMD/Intel sysfs) ---- */
typedef struct { unsigned int gpu, memory; } NvmlUtil;
typedef struct { unsigned long long total, free, used; } NvmlMem;

typedef struct {
    char id[32];
    char name[68];
    char vendor[16];
    double usage_pct;
    double mem_util_pct;
    uint64_t vram_used;
    uint64_t vram_total;
    double vram_pct;
    bool has_temp; double temp_c;
    bool has_power; double power_w;
    bool has_plim; double power_limit_w;
    bool has_fan_pct; double fan_pct;
    bool has_fan_rpm; int fan_rpm;
    bool has_clock; int clock_mhz;
} GpuEntry;

typedef struct {
    bool tried_nvml;
    bool nvml_ok;
    void *lib;
    int (*init_v2)(void);
    int (*shutdown)(void);
    int (*get_count)(unsigned int *);
    int (*get_handle)(unsigned int, void **);
    int (*get_name)(void *, char *, unsigned int);
    int (*get_util)(void *, NvmlUtil *);
    int (*get_mem)(void *, NvmlMem *);
    int (*get_temp)(void *, int, unsigned int *);
    int (*get_power)(void *, unsigned int *);
    int (*get_plim)(void *, unsigned int *);
    int (*get_fan)(void *, unsigned int *);
    int (*get_clock)(void *, int, unsigned int *);
    void *handles[MAX_GPUS];
    char names[MAX_GPUS][68];
    int nvml_count;

    /* Cached sysfs AMD/Intel GPU detection */
    bool probed_sysfs;
    bool has_amd;
    int fd_amd_busy;
    char amd_card[16];
    char amd_dev[96];
    char amd_hwmon[128];

    bool has_intel;
    char intel_card[16];
    char intel_act_path[128];
    char intel_max_path[128];

    GpuEntry gpus[MAX_GPUS];
    int count;
    double last_temp_time;
    bool cached_temp_valid;
    double cached_temp_c;
} GpuState;

static void gpu_init(GpuState *g) {
    memset(g, 0, sizeof(*g));
    g->fd_amd_busy = -1;
}

static void gpu_probe_sysfs(GpuState *g) {
    if (g->probed_sysfs) return;
    g->probed_sysfs = true;
    DIR *d = opendir("/sys/class/drm");
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strncmp(de->d_name, "card", 4) != 0 || strchr(de->d_name, '-')) continue;
        if (!isdigit((unsigned char)de->d_name[4])) continue;
        char vpath[128], vhex[32];
        snprintf(vpath, sizeof(vpath), "/sys/class/drm/%.16s/device/vendor", de->d_name);
        if (read_file_str(vpath, vhex, sizeof(vhex)) <= 0) continue;
        if (!strcasecmp(vhex, "0x1002") && !g->has_amd) {
            g->has_amd = true;
            snprintf(g->amd_card, sizeof(g->amd_card), "%.15s", de->d_name);
            snprintf(g->amd_dev, sizeof(g->amd_dev), "/sys/class/drm/%.15s/device", de->d_name);
            char bpath[160];
            snprintf(bpath, sizeof(bpath), "%s/gpu_busy_percent", g->amd_dev);
            g->fd_amd_busy = open(bpath, O_RDONLY | O_CLOEXEC);
            char hdir[160];
            snprintf(hdir, sizeof(hdir), "%s/hwmon", g->amd_dev);
            DIR *hd = opendir(hdir);
            if (hd) {
                struct dirent *hde;
                while ((hde = readdir(hd)) != NULL) {
                    if (!strncmp(hde->d_name, "hwmon", 5)) {
                        snprintf(g->amd_hwmon, sizeof(g->amd_hwmon), "%.95s/hwmon/%.20s", g->amd_dev, hde->d_name);
                        break;
                    }
                }
                closedir(hd);
            }
        } else if (!strcasecmp(vhex, "0x8086") && !g->has_intel) {
            char act[128], mx[128];
            snprintf(act, sizeof(act), "/sys/class/drm/%.15s/gt_act_freq_mhz", de->d_name);
            snprintf(mx, sizeof(mx), "/sys/class/drm/%.15s/gt_max_freq_mhz", de->d_name);
            long long tmp;
            if (read_file_ll(act, &tmp) || read_file_ll(mx, &tmp)) {
                g->has_intel = true;
                snprintf(g->intel_card, sizeof(g->intel_card), "%.15s", de->d_name);
                snprintf(g->intel_act_path, sizeof(g->intel_act_path), "%s", act);
                snprintf(g->intel_max_path, sizeof(g->intel_max_path), "%s", mx);
            }
        }
    }
    closedir(d);
}

static bool gpu_ensure_nvml(GpuState *g) {
    if (g->tried_nvml) return g->nvml_ok;
    g->tried_nvml = true;
    /* Only attempt dlopen if an NVIDIA device exists in /proc/driver/nvidia or /dev/nvidiactl */
    if (access("/dev/nvidiactl", F_OK) != 0) return false;

    const char *libs[2] = { "libnvidia-ml.so.1", "libnvidia-ml.so" };
    for (int i = 0; i < 2; i++) {
        void *lib = dlopen(libs[i], RTLD_LAZY | RTLD_LOCAL);
        if (!lib) continue;
        g->init_v2 = (int (*)(void))dlsym(lib, "nvmlInit_v2");
        g->shutdown = (int (*)(void))dlsym(lib, "nvmlShutdown");
        g->get_count = (int (*)(unsigned int *))dlsym(lib, "nvmlDeviceGetCount_v2");
        g->get_handle = (int (*)(unsigned int, void **))dlsym(lib, "nvmlDeviceGetHandleByIndex_v2");
        g->get_name = (int (*)(void *, char *, unsigned int))dlsym(lib, "nvmlDeviceGetName");
        g->get_util = (int (*)(void *, NvmlUtil *))dlsym(lib, "nvmlDeviceGetUtilizationRates");
        g->get_mem = (int (*)(void *, NvmlMem *))dlsym(lib, "nvmlDeviceGetMemoryInfo");
        g->get_temp = (int (*)(void *, int, unsigned int *))dlsym(lib, "nvmlDeviceGetTemperature");
        g->get_power = (int (*)(void *, unsigned int *))dlsym(lib, "nvmlDeviceGetPowerUsage");
        g->get_plim = (int (*)(void *, unsigned int *))dlsym(lib, "nvmlDeviceGetEnforcedPowerLimit");
        g->get_fan = (int (*)(void *, unsigned int *))dlsym(lib, "nvmlDeviceGetFanSpeed");
        g->get_clock = (int (*)(void *, int, unsigned int *))dlsym(lib, "nvmlDeviceGetClockInfo");
        if (!g->init_v2 || !g->get_count || !g->get_handle || g->init_v2() != 0) {
            dlclose(lib);
            continue;
        }
        unsigned int cnt = 0;
        if (g->get_count(&cnt) != 0 || cnt == 0) {
            if (g->shutdown) g->shutdown();
            dlclose(lib);
            continue;
        }
        if (cnt > MAX_GPUS) cnt = MAX_GPUS;
        int ok_cnt = 0;
        for (unsigned int idx = 0; idx < cnt; idx++) {
            void *h = NULL;
            if (g->get_handle(idx, &h) != 0) continue;
            g->handles[ok_cnt] = h;
            char nbuf[96] = {0};
            if (g->get_name && g->get_name(h, nbuf, sizeof(nbuf)) == 0) {
                snprintf(g->names[ok_cnt], sizeof(g->names[ok_cnt]), "%s", nbuf);
                sanitize_inplace(g->names[ok_cnt], 64);
            } else {
                snprintf(g->names[ok_cnt], sizeof(g->names[ok_cnt]), "NVIDIA GPU %u", idx);
            }
            ok_cnt++;
        }
        if (ok_cnt > 0) {
            g->lib = lib;
            g->nvml_count = ok_cnt;
            g->nvml_ok = true;
            return true;
        }
        if (g->shutdown) g->shutdown();
        dlclose(lib);
    }
    return false;
}

static void gpu_sample(GpuState *g, bool full_detail, bool want_temp, double now) {
    gpu_probe_sysfs(g);
    g->count = 0;

    if (gpu_ensure_nvml(g)) {
        /* In bar-only mode, ONLY query primary GPU util (0.09 ms!) + optional temp every 3s */
        int limit = full_detail ? g->nvml_count : 1;
        bool query_temp_now = full_detail || (want_temp && (!g->cached_temp_valid || (now - g->last_temp_time >= 3.0)));
        for (int i = 0; i < limit && g->count < MAX_GPUS; i++) {
            GpuEntry *e = &g->gpus[g->count++];
            memset(e, 0, sizeof(*e));
            snprintf(e->id, sizeof(e->id), "nvidia:%d", i);
            snprintf(e->name, sizeof(e->name), "%s", g->names[i]);
            snprintf(e->vendor, sizeof(e->vendor), "NVIDIA");

            void *h = g->handles[i];
            NvmlUtil u = {0};
            if (g->get_util && g->get_util(h, &u) == 0) {
                e->usage_pct = (double)u.gpu;
                e->mem_util_pct = (double)u.memory;
            }
            if (query_temp_now && g->get_temp) {
                unsigned int t = 0;
                if (g->get_temp(h, 0, &t) == 0) {
                    e->has_temp = true;
                    e->temp_c = (double)t;
                    if (i == 0) {
                        g->cached_temp_valid = true;
                        g->cached_temp_c = e->temp_c;
                        g->last_temp_time = now;
                    }
                }
            } else if (i == 0 && g->cached_temp_valid) {
                e->has_temp = true;
                e->temp_c = g->cached_temp_c;
            }
            if (full_detail) {
                NvmlMem m = {0};
                if (g->get_mem && g->get_mem(h, &m) == 0) {
                    e->vram_used = m.used;
                    e->vram_total = m.total;
                    if (m.total > 0) e->vram_pct = round((double)m.used * 1000.0 / (double)m.total) / 10.0;
                }
                unsigned int pwr = 0;
                if (g->get_power && g->get_power(h, &pwr) == 0) {
                    e->has_power = true;
                    e->power_w = round((double)pwr / 100.0) / 10.0;
                }
                unsigned int plim = 0;
                if (g->get_plim && g->get_plim(h, &plim) == 0) {
                    e->has_plim = true;
                    e->power_limit_w = round((double)plim / 100.0) / 10.0;
                }
                unsigned int fan = 0;
                if (g->get_fan && g->get_fan(h, &fan) == 0) {
                    e->has_fan_pct = true;
                    e->fan_pct = (double)fan;
                }
                unsigned int clk = 0;
                if (g->get_clock && g->get_clock(h, 0, &clk) == 0) {
                    e->has_clock = true;
                    e->clock_mhz = (int)clk;
                }
            }
        }
    }

    if (g->has_amd && g->count < MAX_GPUS) {
        GpuEntry *e = &g->gpus[g->count++];
        memset(e, 0, sizeof(*e));
        snprintf(e->id, sizeof(e->id), "amd:%s", g->amd_card);
        snprintf(e->name, sizeof(e->name), "AMD Radeon (%s)", g->amd_card);
        snprintf(e->vendor, sizeof(e->vendor), "AMD");
        long long busy = 0;
        if (pread_ll(g->fd_amd_busy, &busy)) e->usage_pct = (double)busy;
        if (full_detail) {
            char p[192];
            long long vu = 0, vt = 0;
            snprintf(p, sizeof(p), "%s/mem_info_vram_used", g->amd_dev);
            read_file_ll(p, &vu);
            snprintf(p, sizeof(p), "%s/mem_info_vram_total", g->amd_dev);
            read_file_ll(p, &vt);
            e->vram_used = vu > 0 ? (uint64_t)vu : 0;
            e->vram_total = vt > 0 ? (uint64_t)vt : 0;
            if (e->vram_total > 0) e->vram_pct = round((double)e->vram_used * 1000.0 / (double)e->vram_total) / 10.0;
            if (g->amd_hwmon[0]) {
                long long v = 0;
                snprintf(p, sizeof(p), "%s/temp1_input", g->amd_hwmon);
                if (read_file_ll(p, &v)) { e->has_temp = true; e->temp_c = round((double)v / 100.0) / 10.0; }
                snprintf(p, sizeof(p), "%s/power1_average", g->amd_hwmon);
                if (!read_file_ll(p, &v)) {
                    snprintf(p, sizeof(p), "%s/power1_input", g->amd_hwmon);
                    if (read_file_ll(p, &v)) { e->has_power = true; e->power_w = round((double)v / 100000.0) / 10.0; }
                } else {
                    e->has_power = true; e->power_w = round((double)v / 100000.0) / 10.0;
                }
                snprintf(p, sizeof(p), "%s/fan1_input", g->amd_hwmon);
                if (read_file_ll(p, &v)) { e->has_fan_rpm = true; e->fan_rpm = (int)v; }
            }
        }
    }

    if (g->has_intel && g->count < MAX_GPUS) {
        GpuEntry *e = &g->gpus[g->count++];
        memset(e, 0, sizeof(*e));
        snprintf(e->id, sizeof(e->id), "intel:%s", g->intel_card);
        snprintf(e->name, sizeof(e->name), "Intel Graphics (%s)", g->intel_card);
        snprintf(e->vendor, sizeof(e->vendor), "Intel");
        long long act = 0, mx = 0;
        bool ha = read_file_ll(g->intel_act_path, &act);
        bool hm = read_file_ll(g->intel_max_path, &mx);
        if (ha) { e->has_clock = true; e->clock_mhz = (int)act; }
        if (ha && hm && mx > 0) {
            double u = round((double)act * 1000.0 / (double)mx) / 10.0;
            e->usage_pct = u > 100.0 ? 100.0 : (u < 0.0 ? 0.0 : u);
        }
    }
}

static void gpu_release_nvml(GpuState *g) {
    if (!g->nvml_ok) return;
    if (g->shutdown) g->shutdown();
    if (g->lib) dlclose(g->lib);
    g->lib = NULL;
    g->nvml_ok = false;
    g->tried_nvml = false;
    g->nvml_count = 0;
    malloc_trim(0);
}

static void gpu_close(GpuState *g) {
    if (g->fd_amd_busy >= 0) close(g->fd_amd_busy);
    gpu_release_nvml(g);
}

/* ---- Disk state ---- */
typedef struct {
    char name[32];
    char model[48];
    uint64_t prev_r, prev_w;
    int sec_size;
    double read_rate, write_rate;
    bool valid;
} DiskEntry;

typedef struct {
    char mount[68];
    char device[68];
    char fs_type[28];
    dev_t st_dev;
    uint64_t total, used, free_b;
    double used_pct;
} MountEntry;

typedef struct {
    int count;
    MountEntry mounts[MAX_MOUNTS];
} MountPayload;

typedef struct {
    int fd_diskstats;
    DiskEntry drives[MAX_DISKS];
    int drive_count;
    double prev_io_time;
    double total_read_rate, total_write_rate;

    MountEntry mounts[MAX_MOUNTS];
    int mount_count;
    double last_mount_time;
    bool mount_ever_probed;

    /* Non-blocking forked mount probe so stalled mounts never block telemetry.
     * probe_pid stays > 0 until waitpid(..., WNOHANG) confirms the child exited
     * so an uninterruptible-I/O mount can never accumulate multiple children. */
    pid_t probe_pid;
    int probe_fd;
    double probe_start;
    bool probe_timed_out;
    MountPayload probe_buf;
    size_t probe_bytes;
} DiskState;

static bool is_physical_disk(const char *dev) {
    if (!strncmp(dev, "nvme", 4)) {
        const char *p = dev + 4;
        if (!isdigit((unsigned char)*p)) return false;
        while (isdigit((unsigned char)*p)) p++;
        if (*p != 'n') return false;
        p++;
        if (!isdigit((unsigned char)*p)) return false;
        while (isdigit((unsigned char)*p)) p++;
        return *p == '\0';
    }
    if (!strncmp(dev, "sd", 2) || !strncmp(dev, "vd", 2) || !strncmp(dev, "hd", 2)) {
        const char *p = dev + 2;
        if (!islower((unsigned char)*p)) return false;
        while (islower((unsigned char)*p)) p++;
        return *p == '\0';
    }
    if (!strncmp(dev, "xvd", 3)) {
        const char *p = dev + 3;
        if (!islower((unsigned char)*p)) return false;
        while (islower((unsigned char)*p)) p++;
        return *p == '\0';
    }
    if (!strncmp(dev, "mmcblk", 6)) {
        const char *p = dev + 6;
        if (!isdigit((unsigned char)*p)) return false;
        while (isdigit((unsigned char)*p)) p++;
        return *p == '\0';
    }
    return false;
}

static bool is_pseudo_fs(const char *fs) {
    static const char *const skip[] = {
        "autofs","binfmt_misc","bpf","cgroup","cgroup2","configfs","debugfs",
        "devpts","devtmpfs","efivarfs","fuse.gvfsd-fuse","fuse.portal","fusectl",
        "hugetlbfs","mqueue","nsfs","overlay","proc","pstore","ramfs",
        "rpc_pipefs","securityfs","selinuxfs","squashfs","sysfs","tmpfs","tracefs",
        "nfs","nfs4","cifs","smb3","smbfs","9p","afs","ceph","glusterfs",
        "lustre","davfs","ncpfs","ocfs2","gfs2",NULL
    };
    if (!strncmp(fs, "fuse.", 5)) return true;
    for (int i = 0; skip[i]; i++) if (!strcmp(fs, skip[i])) return true;
    return false;
}

static int cmp_mounts(const void *a, const void *b) {
    const MountEntry *ma = (const MountEntry *)a;
    const MountEntry *mb = (const MountEntry *)b;
    int ra = strcmp(ma->mount, "/") == 0 ? 0 : 1;
    int rb = strcmp(mb->mount, "/") == 0 ? 0 : 1;
    if (ra != rb) return ra - rb;
    if (ma->total != mb->total) return ma->total > mb->total ? -1 : 1;
    return strcmp(ma->mount, mb->mount);
}

static void disk_scan_mounts_into(MountPayload *out) {
    memset(out, 0, sizeof(*out));
    FILE *f = fopen("/proc/self/mounts", "r");
    if (!f) return;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        char src[128], mnt_raw[128], fstype[64];
        if (sscanf(line, "%127s %127s %63s", src, mnt_raw, fstype) != 3) continue;
        if (src[0] != '/' || is_pseudo_fs(fstype)) continue;

        /* Unescape \040 etc. */
        char mnt[128];
        size_t o = 0;
        for (size_t i = 0; mnt_raw[i] && o < sizeof(mnt) - 1; i++) {
            if (mnt_raw[i] == '\\' && isdigit((unsigned char)mnt_raw[i+1]) &&
                isdigit((unsigned char)mnt_raw[i+2]) && isdigit((unsigned char)mnt_raw[i+3])) {
                mnt[o++] = (char)((mnt_raw[i+1]-'0')*64 + (mnt_raw[i+2]-'0')*8 + (mnt_raw[i+3]-'0'));
                i += 3;
            } else {
                mnt[o++] = mnt_raw[i];
            }
        }
        mnt[o] = '\0';
        if (!strncmp(mnt, "/proc", 5) || !strncmp(mnt, "/sys", 4) || !strncmp(mnt, "/dev", 4) ||
            !strncmp(mnt, "/run/credentials", 16) || !strncmp(mnt, "/tmp/.mount_", 12))
            continue;

        struct stat st;
        if (stat(mnt, &st) != 0) continue;

        int dup = -1;
        for (int i = 0; i < out->count; i++) {
            if (out->mounts[i].st_dev == st.st_dev || !strcmp(out->mounts[i].device, src)) {
                dup = i;
                break;
            }
        }
        if (dup >= 0) {
            bool better = (!strcmp(mnt, "/")) ||
                          (strcmp(out->mounts[dup].mount, "/") != 0 && strlen(mnt) < strlen(out->mounts[dup].mount));
            if (!better) continue;
        }
        struct statvfs sv;
        if (statvfs(mnt, &sv) != 0 || sv.f_blocks == 0) continue;
        uint64_t total = (uint64_t)sv.f_blocks * (uint64_t)sv.f_frsize;
        uint64_t free_avail = (uint64_t)sv.f_bavail * (uint64_t)sv.f_frsize;
        uint64_t free_all = (uint64_t)sv.f_bfree * (uint64_t)sv.f_frsize;
        uint64_t used = total > free_all ? (total - free_all) : 0;

        int idx = dup >= 0 ? dup : out->count;
        if (idx >= MAX_MOUNTS) continue;
        if (dup < 0) out->count++;
        MountEntry *m = &out->mounts[idx];
        snprintf(m->mount, sizeof(m->mount), "%.63s", mnt);
        snprintf(m->device, sizeof(m->device), "%.63s", src);
        snprintf(m->fs_type, sizeof(m->fs_type), "%.23s", fstype);
        m->st_dev = st.st_dev;
        m->total = total;
        m->used = used;
        m->free_b = free_avail;
        m->used_pct = total > 0 ? round((double)used * 1000.0 / (double)total) / 10.0 : 0.0;
    }
    fclose(f);
    if (out->count > 1) qsort(out->mounts, (size_t)out->count, sizeof(MountEntry), cmp_mounts);
    if (out->count > 8) out->count = 8;
}

static void disk_init(DiskState *ds) {
    memset(ds, 0, sizeof(*ds));
    ds->fd_diskstats = open("/proc/diskstats", O_RDONLY | O_CLOEXEC);
    ds->probe_pid = -1;
    ds->probe_fd = -1;
}

static void disk_probe_try_reap(DiskState *ds, double now) {
    if (ds->probe_pid <= 0) return;
    int status = 0;
    pid_t r = waitpid(ds->probe_pid, &status, WNOHANG);
    if (r == ds->probe_pid || (r < 0 && errno == ECHILD)) {
        ds->probe_pid = -1;
        ds->probe_timed_out = false;
        ds->probe_bytes = 0;
        ds->last_mount_time = now;
    }
}

static void disk_probe_finish(DiskState *ds, bool timed_out, double now) {
    if (ds->probe_fd >= 0) {
        close(ds->probe_fd);
        ds->probe_fd = -1;
    }
    ds->probe_bytes = 0;
    ds->last_mount_time = now;
    if (ds->probe_pid > 0) {
        if (timed_out) {
            kill(ds->probe_pid, SIGKILL);
            ds->probe_timed_out = true;
        }
        /* Keep probe_pid > 0 until waitpid confirms the child actually exited */
        disk_probe_try_reap(ds, now);
    }
}

static void disk_probe_poll(DiskState *ds, double now, int wait_ms) {
    if (ds->probe_pid <= 0) return;

    /* If a prior probe timed out or completed its read, wait until confirmed dead
     * before allowing any new probe to fork. */
    if (ds->probe_fd < 0 || ds->probe_timed_out) {
        disk_probe_try_reap(ds, now);
        return;
    }

    if (wait_ms > 0) {
        struct pollfd pfd = { .fd = ds->probe_fd, .events = POLLIN };
        (void)poll(&pfd, 1, wait_ms);
    }

    char *dst = (char *)&ds->probe_buf;
    bool got_eof = false;
    for (;;) {
        size_t rem = sizeof(MountPayload) - ds->probe_bytes;
        if (rem == 0) break;
        ssize_t r = read(ds->probe_fd, dst + ds->probe_bytes, rem);
        if (r > 0) {
            ds->probe_bytes += (size_t)r;
            if (ds->probe_bytes == sizeof(MountPayload)) break;
        } else if (r == 0) {
            got_eof = true;
            break;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            disk_probe_finish(ds, true, now);
            return;
        }
    }

    if (ds->probe_bytes == sizeof(MountPayload)) {
        int cnt = ds->probe_buf.count;
        if (cnt >= 0 && cnt <= MAX_MOUNTS) {
            ds->mount_count = cnt;
            if (cnt > 0) memcpy(ds->mounts, ds->probe_buf.mounts, (size_t)cnt * sizeof(MountEntry));
        }
        disk_probe_finish(ds, false, now);
        return;
    }

    if (got_eof) {
        disk_probe_finish(ds, false, now);
        return;
    }

    if ((now - ds->probe_start) > 2.0) {
        disk_probe_finish(ds, true, now);
    }
}

static void disk_probe_start(DiskState *ds, double now) {
    /* Never start a new probe while an existing child has not yet exited */
    if (ds->probe_pid > 0) return;
    int fds[2];
    if (pipe2(fds, O_CLOEXEC | O_NONBLOCK) != 0) return;

    pid_t pid = fork();
    if (pid < 0) {
        close(fds[0]);
        close(fds[1]);
        return;
    }
    if (pid == 0) {
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        close(fds[0]);
        MountPayload payload;
        disk_scan_mounts_into(&payload);
        /* Set blocking for single atomic write of MountPayload */
        int fl = fcntl(fds[1], F_GETFL, 0);
        if (fl >= 0) fcntl(fds[1], F_SETFL, fl & ~O_NONBLOCK);
        const char *src = (const char *)&payload;
        size_t off = 0;
        while (off < sizeof(payload)) {
            ssize_t w = write(fds[1], src + off, sizeof(payload) - off);
            if (w <= 0) break;
            off += (size_t)w;
        }
        close(fds[1]);
        _exit(0);
    }
    close(fds[1]);
    ds->probe_pid = pid;
    ds->probe_fd = fds[0];
    ds->probe_start = now;
    ds->probe_timed_out = false;
    ds->probe_bytes = 0;
    ds->mount_ever_probed = true;
}

static void disk_close(DiskState *ds) {
    if (ds->fd_diskstats >= 0) { close(ds->fd_diskstats); ds->fd_diskstats = -1; }
    if (ds->probe_pid > 0) disk_probe_finish(ds, true, 0.0);
}

static void disk_sample(DiskState *ds, bool want_io, bool detail_disk, double now) {
    if (want_io || detail_disk) {
        char buf[16384];
        ssize_t n = pread_all(ds->fd_diskstats, buf, sizeof(buf));
        double dt = ds->prev_io_time > 0.0 ? (now - ds->prev_io_time) : 0.0;
        ds->total_read_rate = 0.0;
        ds->total_write_rate = 0.0;
        if (n > 0) {
            char *p = buf;
            while (*p) {
                char *nl = strchr(p, '\n');
                if (nl) *nl = '\0';
                unsigned int maj, min;
                char dev[32];
                unsigned long long r_ios, r_mrg, r_sec, r_ms, w_ios, w_mrg, w_sec;
                if (sscanf(p, "%u %u %31s %llu %llu %llu %llu %llu %llu %llu",
                           &maj, &min, dev, &r_ios, &r_mrg, &r_sec, &r_ms, &w_ios, &w_mrg, &w_sec) == 10 &&
                    is_physical_disk(dev)) {
                    int idx = -1;
                    for (int i = 0; i < ds->drive_count; i++) {
                        if (!strcmp(ds->drives[i].name, dev)) { idx = i; break; }
                    }
                    if (idx < 0 && ds->drive_count < MAX_DISKS) {
                        idx = ds->drive_count++;
                        memset(&ds->drives[idx], 0, sizeof(DiskEntry));
                        snprintf(ds->drives[idx].name, sizeof(ds->drives[idx].name), "%s", dev);
                        char sp[96];
                        long long ssz = 512;
                        snprintf(sp, sizeof(sp), "/sys/block/%s/queue/hw_sector_size", dev);
                        read_file_ll(sp, &ssz);
                        ds->drives[idx].sec_size = ssz > 0 ? (int)ssz : 512;
                        snprintf(sp, sizeof(sp), "/sys/block/%s/device/model", dev);
                        if (read_file_str(sp, ds->drives[idx].model, sizeof(ds->drives[idx].model)) <= 0)
                            snprintf(ds->drives[idx].model, sizeof(ds->drives[idx].model), "%s", dev);
                        else
                            sanitize_inplace(ds->drives[idx].model, 40);
                    }
                    if (idx >= 0) {
                        DiskEntry *d = &ds->drives[idx];
                        double rr = 0.0, wr = 0.0;
                        if (d->valid && dt > 0.0) {
                            if (r_sec >= d->prev_r) rr = (double)(r_sec - d->prev_r) * d->sec_size / dt;
                            if (w_sec >= d->prev_w) wr = (double)(w_sec - d->prev_w) * d->sec_size / dt;
                        }
                        d->prev_r = r_sec;
                        d->prev_w = w_sec;
                        d->valid = true;
                        d->read_rate = round(rr * 10.0) / 10.0;
                        d->write_rate = round(wr * 10.0) / 10.0;
                        ds->total_read_rate += d->read_rate;
                        ds->total_write_rate += d->write_rate;
                    }
                }
                if (!nl) break;
                p = nl + 1;
            }
        }
        ds->prev_io_time = now;
    }

    /* Drain any in-flight mount probe first, then start a new async probe when due */
    disk_probe_poll(ds, now, 0);
    double refresh_gap = detail_disk ? 3.0 : 10.0;
    if (ds->probe_pid <= 0 && (!ds->mount_ever_probed || (now - ds->last_mount_time >= refresh_gap))) {
        disk_probe_start(ds, now);
        /* Give fast local mounts up to 5ms to reply on the very first probe */
        if (ds->mount_count == 0) disk_probe_poll(ds, mono_sec(), 5);
    }
}

/* ---- Network state (cached kept-open rx/tx FDs for active NICs!) ---- */
typedef struct {
    char name[36];
    bool physical;
    bool up;
    bool included;
    bool is_wifi;
    char ipv4[20];
    bool has_speed; int speed_mbps;
    bool has_signal; int signal_dbm;
    int fd_rx;
    int fd_tx;
    uint64_t prev_rx, prev_tx;
    bool has_prev;
    uint64_t rx_bytes, tx_bytes;
    double rx_rate, tx_rate;
} NicEntry;

typedef struct {
    NicEntry nics[MAX_NICS];
    int count;
    double last_topo_time;
    double prev_rate_time;
    int ioctl_sock;
    bool mode_all;

    char active_iface[128];
    double sum_down, sum_up;
    uint64_t sum_rx, sum_tx;
    char primary_ip[20];
    bool has_primary_speed; int primary_speed;
    bool has_primary_signal; int primary_signal;
} NetState;

static void net_init(NetState *ns) {
    memset(ns, 0, sizeof(*ns));
    ns->ioctl_sock = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    for (int i = 0; i < MAX_NICS; i++) {
        ns->nics[i].fd_rx = -1;
        ns->nics[i].fd_tx = -1;
    }
}

static void net_close_fds(NetState *ns) {
    for (int i = 0; i < ns->count; i++) {
        if (ns->nics[i].fd_rx >= 0) { close(ns->nics[i].fd_rx); ns->nics[i].fd_rx = -1; }
        if (ns->nics[i].fd_tx >= 0) { close(ns->nics[i].fd_tx); ns->nics[i].fd_tx = -1; }
    }
    if (ns->ioctl_sock >= 0) { close(ns->ioctl_sock); ns->ioctl_sock = -1; }
}

static void net_get_ipv4(int sock, const char *iface, char out[20]) {
    out[0] = '\0';
    if (sock < 0) return;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    snprintf(ifr.ifr_name, IFNAMSIZ, "%s", iface);
    if (ioctl(sock, SIOCGIFADDR, &ifr) == 0) {
        struct sockaddr_in *sa = (struct sockaddr_in *)&ifr.ifr_addr;
        inet_ntop(AF_INET, &sa->sin_addr, out, 20);
    }
}

static int cmp_nics(const void *a, const void *b) {
    return strcmp(((const NicEntry *)a)->name, ((const NicEntry *)b)->name);
}

static void net_read_wifi_signals(NetState *ns) {
    FILE *f = fopen("/proc/net/wireless", "r");
    if (!f) return;
    char line[256];
    int lno = 0;
    while (fgets(line, sizeof(line), f)) {
        if (++lno <= 2) continue;
        char *col = strchr(line, ':');
        if (!col) continue;
        *col = '\0';
        char *name = line;
        while (*name == ' ' || *name == '\t') name++;
        int status = 0;
        double link = 0, level = 0;
        if (sscanf(col + 1, "%d %lf %lf", &status, &link, &level) == 3) {
            for (int i = 0; i < ns->count; i++) {
                if (!strcmp(ns->nics[i].name, name)) {
                    ns->nics[i].is_wifi = true;
                    ns->nics[i].has_signal = true;
                    ns->nics[i].signal_dbm = (int)llround(level);
                    break;
                }
            }
        }
    }
    fclose(f);
}

static void net_scan_topology(NetState *ns, bool mode_all, bool want_meta) {
    /* Preserve previous rx/tx counters by name */
    typedef struct { char name[36]; uint64_t rx, tx; bool valid; } PrevNic;
    PrevNic saved[MAX_NICS];
    int saved_cnt = ns->count;
    for (int i = 0; i < saved_cnt; i++) {
        snprintf(saved[i].name, sizeof(saved[i].name), "%s", ns->nics[i].name);
        saved[i].rx = ns->nics[i].prev_rx;
        saved[i].tx = ns->nics[i].prev_tx;
        saved[i].valid = ns->nics[i].has_prev;
        if (ns->nics[i].fd_rx >= 0) { close(ns->nics[i].fd_rx); ns->nics[i].fd_rx = -1; }
        if (ns->nics[i].fd_tx >= 0) { close(ns->nics[i].fd_tx); ns->nics[i].fd_tx = -1; }
    }
    ns->count = 0;
    ns->mode_all = mode_all;

    DIR *d = opendir("/sys/class/net");
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL && ns->count < MAX_NICS) {
        if (de->d_name[0] == '.' || !strcmp(de->d_name, "lo")) continue;
        char path[160], oper[32];
        struct stat st;
        snprintf(path, sizeof(path), "/sys/class/net/%.32s/device", de->d_name);
        bool physical = (lstat(path, &st) == 0 && S_ISLNK(st.st_mode));
        snprintf(path, sizeof(path), "/sys/class/net/%.32s/operstate", de->d_name);
        read_file_str(path, oper, sizeof(oper));
        bool up = (!strcmp(oper, "up")) || (!physical && !strcmp(oper, "unknown"));
        bool included = up && (mode_all ? true : physical);

        if (!included && !want_meta) continue;
        if (!up && !physical) continue;

        NicEntry *e = &ns->nics[ns->count++];
        memset(e, 0, sizeof(*e));
        e->fd_rx = -1;
        e->fd_tx = -1;
        snprintf(e->name, sizeof(e->name), "%.32s", de->d_name);
        e->physical = physical;
        e->up = up;
        e->included = included;

        snprintf(path, sizeof(path), "/sys/class/net/%s/statistics/rx_bytes", e->name);
        e->fd_rx = open(path, O_RDONLY | O_CLOEXEC);
        snprintf(path, sizeof(path), "/sys/class/net/%s/statistics/tx_bytes", e->name);
        e->fd_tx = open(path, O_RDONLY | O_CLOEXEC);

        if (want_meta) {
            snprintf(path, sizeof(path), "/sys/class/net/%s/wireless", e->name);
            e->is_wifi = (access(path, F_OK) == 0);
            snprintf(path, sizeof(path), "/sys/class/net/%s/speed", e->name);
            long long spd = 0;
            if (read_file_ll(path, &spd) && spd > 0) {
                e->has_speed = true;
                e->speed_mbps = (int)spd;
            }
            if (up) net_get_ipv4(ns->ioctl_sock, e->name, e->ipv4);
        }

        for (int j = 0; j < saved_cnt; j++) {
            if (!strcmp(saved[j].name, e->name)) {
                e->prev_rx = saved[j].rx;
                e->prev_tx = saved[j].tx;
                e->has_prev = saved[j].valid;
                break;
            }
        }
    }
    closedir(d);
    if (ns->count > 1) qsort(ns->nics, (size_t)ns->count, sizeof(NicEntry), cmp_nics);
    if (want_meta) net_read_wifi_signals(ns);
}

static void net_sample(NetState *ns, bool mode_all, bool detail_net, double now) {
    if (ns->last_topo_time == 0.0 || detail_net || ns->mode_all != mode_all || (now - ns->last_topo_time >= 10.0)) {
        net_scan_topology(ns, mode_all, detail_net);
        ns->last_topo_time = now;
    }

    double dt = ns->prev_rate_time > 0.0 ? (now - ns->prev_rate_time) : 0.0;
    ns->active_iface[0] = '\0';
    ns->sum_down = 0.0;
    ns->sum_up = 0.0;
    ns->sum_rx = 0;
    ns->sum_tx = 0;
    ns->primary_ip[0] = '\0';
    ns->has_primary_speed = false;
    ns->has_primary_signal = false;

    bool need_rescan = false;
    for (int i = 0; i < ns->count; i++) {
        NicEntry *e = &ns->nics[i];
        long long rx = 0, tx = 0;
        if (!pread_ll(e->fd_rx, &rx) || !pread_ll(e->fd_tx, &tx)) {
            need_rescan = true;
            continue;
        }
        e->rx_bytes = (uint64_t)(rx > 0 ? rx : 0);
        e->tx_bytes = (uint64_t)(tx > 0 ? tx : 0);
        double rr = 0.0, tr = 0.0;
        if (e->has_prev && dt > 0.0) {
            if (e->rx_bytes >= e->prev_rx) rr = (double)(e->rx_bytes - e->prev_rx) / dt;
            if (e->tx_bytes >= e->prev_tx) tr = (double)(e->tx_bytes - e->prev_tx) / dt;
        }
        e->prev_rx = e->rx_bytes;
        e->prev_tx = e->tx_bytes;
        e->has_prev = true;
        e->rx_rate = round(rr * 10.0) / 10.0;
        e->tx_rate = round(tr * 10.0) / 10.0;

        if (e->included) {
            if (ns->active_iface[0]) {
                size_t l = strlen(ns->active_iface);
                if (l + 2 + strlen(e->name) < sizeof(ns->active_iface)) {
                    ns->active_iface[l] = '+';
                    strcpy(ns->active_iface + l + 1, e->name);
                }
            } else {
                snprintf(ns->active_iface, sizeof(ns->active_iface), "%s", e->name);
            }
            ns->sum_down += e->rx_rate;
            ns->sum_up += e->tx_rate;
            ns->sum_rx += e->rx_bytes;
            ns->sum_tx += e->tx_bytes;
            if (!ns->primary_ip[0] && e->ipv4[0]) snprintf(ns->primary_ip, sizeof(ns->primary_ip), "%s", e->ipv4);
            if (!ns->has_primary_speed && e->has_speed) { ns->has_primary_speed = true; ns->primary_speed = e->speed_mbps; }
            if (!ns->has_primary_signal && e->has_signal) { ns->has_primary_signal = true; ns->primary_signal = e->signal_dbm; }
        }
    }
    ns->prev_rate_time = now;
    if (need_rescan) ns->last_topo_time = 0.0;
}

/* ---- Sensors (Fast cached CPU temp FD for bar; full hwmon ONLY for Sensors tab!) ---- */
typedef struct {
    char id[40];
    char chip[36];
    char label[48];
    double value;
    bool has_max; double max_v;
    bool has_crit; double crit_v;
    int prio;
} TempItem;

typedef struct {
    char id[40];
    char chip[36];
    char label[48];
    int value;
    char unit[8];
} FanItem;

typedef struct {
    char id[40];
    char chip[36];
    char label[48];
    double value;
} ScalarItem;

typedef struct {
    int fd_cpu_temp;
    double last_fast_temp_time;
    bool has_cpu_temp;
    double cpu_temp_c;

    TempItem temps[MAX_TEMPS];
    int temp_count;
    FanItem fans[MAX_FANS];
    int fan_count;
    ScalarItem powers[MAX_POWERS];
    int power_count;
    ScalarItem volts[MAX_VOLTS];
    int volt_count;
} SensorState;

static int parse_hwmon_num(const char *name, const char *prefix, const char *suffix) {
    size_t plen = strlen(prefix), slen = strlen(suffix), nlen = strlen(name);
    if (nlen <= plen + slen) return -1;
    if (strncmp(name, prefix, plen) != 0) return -1;
    if (strcmp(name + nlen - slen, suffix) != 0) return -1;
    for (size_t i = plen; i < nlen - slen; i++) {
        if (!isdigit((unsigned char)name[i])) return -1;
    }
    return atoi(name + plen);
}

static void sensor_discover_cpu_temp(SensorState *ss) {
    ss->fd_cpu_temp = -1;
    char best_path[192] = {0};
    int best_prio = 99;

    DIR *d = opendir("/sys/class/hwmon");
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strncmp(de->d_name, "hwmon", 5) != 0) continue;
        char hdir[96], chip[40];
        snprintf(hdir, sizeof(hdir), "/sys/class/hwmon/%.24s", de->d_name);
        char npath[128];
        snprintf(npath, sizeof(npath), "%s/name", hdir);
        if (read_file_str(npath, chip, sizeof(chip)) <= 0) continue;

        bool is_cpu_chip = (!strcasecmp(chip, "coretemp") || !strcasecmp(chip, "k10temp") ||
                            !strcasecmp(chip, "zenpower") || !strcasecmp(chip, "cpu_thermal") ||
                            !strcasecmp(chip, "thinkpad"));
        bool is_acpi = (!strcasecmp(chip, "acpitz"));
        if (!is_cpu_chip && !is_acpi) continue;

        DIR *hd = opendir(hdir);
        if (!hd) continue;
        struct dirent *hde;
        while ((hde = readdir(hd)) != NULL) {
            int idx = parse_hwmon_num(hde->d_name, "temp", "_input");
            if (idx < 0) continue;
            char lpath[160], lbl[64];
            snprintf(lpath, sizeof(lpath), "%s/temp%d_label", hdir, idx);
            read_file_str(lpath, lbl, sizeof(lbl));
            int prio = 50;
            if (is_cpu_chip && (str_contains_ci(lbl, "package") || str_contains_ci(lbl, "tctl") ||
                                str_contains_ci(lbl, "tdie") || str_contains_ci(lbl, "cpu"))) {
                prio = 0;
            } else if (is_cpu_chip) {
                prio = 10;
            } else if (is_acpi) {
                prio = 20;
            }
            if (prio < best_prio) {
                best_prio = prio;
                snprintf(best_path, sizeof(best_path), "%s/temp%d_input", hdir, idx);
            }
        }
        closedir(hd);
    }
    closedir(d);

    if (best_path[0]) {
        ss->fd_cpu_temp = open(best_path, O_RDONLY | O_CLOEXEC);
    }
}

static void sensor_init(SensorState *ss) {
    memset(ss, 0, sizeof(*ss));
    sensor_discover_cpu_temp(ss);
}

static void sensor_sample_fast(SensorState *ss, double now) {
    if (ss->fd_cpu_temp < 0) return;
    if (ss->last_fast_temp_time > 0.0 && (now - ss->last_fast_temp_time) < 2.0) return;
    long long raw = 0;
    if (pread_ll(ss->fd_cpu_temp, &raw)) {
        double c = round((double)raw / 100.0) / 10.0;
        if (c >= -50.0 && c <= 200.0) {
            ss->has_cpu_temp = true;
            ss->cpu_temp_c = c;
            ss->last_fast_temp_time = now;
        }
    }
}

static int cmp_temps(const void *a, const void *b) {
    const TempItem *ta = (const TempItem *)a;
    const TempItem *tb = (const TempItem *)b;
    if (ta->prio != tb->prio) return ta->prio - tb->prio;
    return strcmp(ta->label, tb->label);
}

static void sensor_sample_full(SensorState *ss, const GpuState *gs) {
    ss->temp_count = 0;
    ss->fan_count = 0;
    ss->power_count = 0;
    ss->volt_count = 0;

    typedef struct { char dir[96]; char base[24]; char chip[36]; int num; } HwDir;
    HwDir dirs[32];
    int dcnt = 0;
    DIR *d = opendir("/sys/class/hwmon");
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL && dcnt < 32) {
            if (strncmp(de->d_name, "hwmon", 5) != 0) continue;
            HwDir *hd = &dirs[dcnt++];
            snprintf(hd->base, sizeof(hd->base), "%.23s", de->d_name);
            snprintf(hd->dir, sizeof(hd->dir), "/sys/class/hwmon/%.23s", de->d_name);
            hd->num = atoi(de->d_name + 5);
            char np[128];
            snprintf(np, sizeof(np), "%s/name", hd->dir);
            if (read_file_str(np, hd->chip, sizeof(hd->chip)) <= 0)
                snprintf(hd->chip, sizeof(hd->chip), "%.23s", de->d_name);
            sanitize_inplace(hd->chip, 32);
        }
        closedir(d);
    }

    /* Count duplicate chip names to disambiguate multiple NVMe drives */
    for (int i = 0; i < dcnt; i++) {
        int total_same = 0;
        for (int j = 0; j < dcnt; j++) if (!strcmp(dirs[i].chip, dirs[j].chip)) total_same++;
        int my_idx = 0;
        for (int j = 0; j <= i; j++) if (!strcmp(dirs[i].chip, dirs[j].chip)) my_idx++;

        char tag[44];
        if (total_same > 1) {
            char mpath[128], mod[32];
            snprintf(mpath, sizeof(mpath), "%s/device/model", dirs[i].dir);
            if (read_file_str(mpath, mod, sizeof(mod)) > 0) {
                sanitize_inplace(mod, 24);
                snprintf(tag, sizeof(tag), "%.24s #%d", mod, my_idx);
            } else {
                snprintf(tag, sizeof(tag), "%.28s#%d", dirs[i].chip, my_idx);
            }
        } else {
            snprintf(tag, sizeof(tag), "%s", dirs[i].chip);
        }

        DIR *hd = opendir(dirs[i].dir);
        if (!hd) continue;
        struct dirent *hde;
        uint64_t pwr_mask = 0;
        while ((hde = readdir(hd)) != NULL) {
            int idx;
            char fpath[256], lpath[160], lbl[64];
            if ((idx = parse_hwmon_num(hde->d_name, "temp", "_input")) >= 0 && ss->temp_count < MAX_TEMPS) {
                snprintf(fpath, sizeof(fpath), "%s/%.64s", dirs[i].dir, hde->d_name);
                long long raw = 0;
                if (!read_file_ll(fpath, &raw)) continue;
                double vc = round((double)raw / 100.0) / 10.0;
                if (vc < -50.0 || vc > 200.0) continue;
                TempItem *t = &ss->temps[ss->temp_count++];
                memset(t, 0, sizeof(*t));
                snprintf(t->id, sizeof(t->id), "%.20s:temp%d", dirs[i].base, idx);
                snprintf(t->chip, sizeof(t->chip), "%s", dirs[i].chip);
                snprintf(lpath, sizeof(lpath), "%s/temp%d_label", dirs[i].dir, idx);
                if (read_file_str(lpath, lbl, sizeof(lbl)) > 0) {
                    sanitize_inplace(lbl, 36);
                    if (total_same > 1) snprintf(t->label, sizeof(t->label), "%.20s · %.20s", tag, lbl);
                    else snprintf(t->label, sizeof(t->label), "%.44s", lbl);
                } else {
                    snprintf(t->label, sizeof(t->label), "%.32s #%d", tag, idx);
                }
                t->value = vc;
                long long mv = 0, cv = 0;
                snprintf(lpath, sizeof(lpath), "%s/temp%d_max", dirs[i].dir, idx);
                if (read_file_ll(lpath, &mv) && mv > 0 && mv < 200000) { t->has_max = true; t->max_v = round((double)mv / 100.0) / 10.0; }
                snprintf(lpath, sizeof(lpath), "%s/temp%d_crit", dirs[i].dir, idx);
                if (read_file_ll(lpath, &cv) && cv > 0 && cv < 200000) { t->has_crit = true; t->crit_v = round((double)cv / 100.0) / 10.0; }

                if (str_contains_ci(t->label, "package") || str_contains_ci(t->label, "tctl") || str_contains_ci(t->label, "tdie"))
                    t->prio = 0;
                else if (!strcasecmp(t->chip, "amdgpu") || !strcasecmp(t->chip, "nvidia"))
                    t->prio = 1;
                else if (str_contains_ci(t->label, "composite"))
                    t->prio = 2;
                else if (!strcasecmp(t->chip, "coretemp") || !strcasecmp(t->chip, "k10temp") || !strcasecmp(t->chip, "zenpower"))
                    t->prio = 4;
                else
                    t->prio = 3;
            } else if ((idx = parse_hwmon_num(hde->d_name, "fan", "_input")) >= 0 && ss->fan_count < MAX_FANS) {
                snprintf(fpath, sizeof(fpath), "%s/%.64s", dirs[i].dir, hde->d_name);
                long long rpm = 0;
                if (!read_file_ll(fpath, &rpm) || rpm < 0 || rpm > 30000) continue;
                FanItem *f = &ss->fans[ss->fan_count++];
                snprintf(f->id, sizeof(f->id), "%.20s:fan%d", dirs[i].base, idx);
                snprintf(f->chip, sizeof(f->chip), "%s", dirs[i].chip);
                snprintf(lpath, sizeof(lpath), "%s/fan%d_label", dirs[i].dir, idx);
                if (read_file_str(lpath, lbl, sizeof(lbl)) > 0) { sanitize_inplace(lbl, 44); snprintf(f->label, sizeof(f->label), "%.44s", lbl); }
                else snprintf(f->label, sizeof(f->label), "%.30s Fan %d", tag, idx);
                f->value = (int)rpm;
                snprintf(f->unit, sizeof(f->unit), "RPM");
            } else if (((idx = parse_hwmon_num(hde->d_name, "power", "_average")) >= 0 ||
                        (idx = parse_hwmon_num(hde->d_name, "power", "_input")) >= 0) &&
                       idx < 64 && !(pwr_mask & (1ULL << idx)) && ss->power_count < MAX_POWERS) {
                snprintf(fpath, sizeof(fpath), "%s/%.64s", dirs[i].dir, hde->d_name);
                long long uw = 0;
                if (!read_file_ll(fpath, &uw) || uw < 0) continue;
                pwr_mask |= (1ULL << idx);
                ScalarItem *pw = &ss->powers[ss->power_count++];
                snprintf(pw->id, sizeof(pw->id), "%.20s:power%d", dirs[i].base, idx);
                snprintf(pw->chip, sizeof(pw->chip), "%s", dirs[i].chip);
                snprintf(lpath, sizeof(lpath), "%s/power%d_label", dirs[i].dir, idx);
                if (read_file_str(lpath, lbl, sizeof(lbl)) > 0) { sanitize_inplace(lbl, 44); snprintf(pw->label, sizeof(pw->label), "%.44s", lbl); }
                else snprintf(pw->label, sizeof(pw->label), "%.28s Power %d", tag, idx);
                pw->value = round((double)uw / 10000.0) / 100.0;
            } else if ((idx = parse_hwmon_num(hde->d_name, "in", "_input")) >= 0 && ss->volt_count < MAX_VOLTS) {
                snprintf(fpath, sizeof(fpath), "%s/%.64s", dirs[i].dir, hde->d_name);
                long long mv = 0;
                if (!read_file_ll(fpath, &mv) || mv < 0 || mv > 50000) continue;
                ScalarItem *v = &ss->volts[ss->volt_count++];
                snprintf(v->id, sizeof(v->id), "%.20s:in%d", dirs[i].base, idx);
                snprintf(v->chip, sizeof(v->chip), "%s", dirs[i].chip);
                snprintf(lpath, sizeof(lpath), "%s/in%d_label", dirs[i].dir, idx);
                if (read_file_str(lpath, lbl, sizeof(lbl)) > 0) { sanitize_inplace(lbl, 44); snprintf(v->label, sizeof(v->label), "%.44s", lbl); }
                else snprintf(v->label, sizeof(v->label), "%.30s in%d", tag, idx);
                v->value = round((double)mv) / 1000.0;
            }
        }
        closedir(hd);
    }

    /* Merge NVIDIA GPU temp, fan, power into Sensors lists */
    for (int i = 0; i < gs->count; i++) {
        const GpuEntry *g = &gs->gpus[i];
        if (strcmp(g->vendor, "NVIDIA") != 0) continue;
        if (g->has_temp && ss->temp_count < MAX_TEMPS) {
            TempItem *t = &ss->temps[ss->temp_count++];
            memset(t, 0, sizeof(*t));
            snprintf(t->id, sizeof(t->id), "%.24s:temp", g->id);
            snprintf(t->chip, sizeof(t->chip), "nvidia");
            snprintf(t->label, sizeof(t->label), "%.38s Temp", g->name);
            t->value = g->temp_c;
            t->has_max = true; t->max_v = 83.0;
            t->has_crit = true; t->crit_v = 93.0;
            t->prio = 1;
        }
        if (g->has_power && ss->power_count < MAX_POWERS) {
            ScalarItem *pw = &ss->powers[ss->power_count++];
            snprintf(pw->id, sizeof(pw->id), "%.24s:power", g->id);
            snprintf(pw->chip, sizeof(pw->chip), "nvidia");
            snprintf(pw->label, sizeof(pw->label), "%.37s Power", g->name);
            pw->value = g->power_w;
        }
        if (g->has_fan_pct && ss->fan_count < MAX_FANS) {
            FanItem *f = &ss->fans[ss->fan_count++];
            snprintf(f->id, sizeof(f->id), "%.24s:fan", g->id);
            snprintf(f->chip, sizeof(f->chip), "nvidia");
            snprintf(f->label, sizeof(f->label), "%.39s Fan", g->name);
            f->value = (int)llround(g->fan_pct);
            snprintf(f->unit, sizeof(f->unit), "%%");
        }
    }

    if (ss->temp_count > 1) qsort(ss->temps, (size_t)ss->temp_count, sizeof(TempItem), cmp_temps);
    if (ss->temp_count > 0 && ss->temps[0].prio == 0) {
        ss->has_cpu_temp = true;
        ss->cpu_temp_c = ss->temps[0].value;
    }
}

/* ---- Collector control config ---- */
typedef struct {
    int interval_ms;
    unsigned int mod_mask;
    DetailTab detail_tab;
    bool network_all;
    bool want_cores;
    bool want_disk_io;
    bool want_gpu_temp;
    bool paused;
} ControlCfg;

static DetailTab parse_tab(const char *s) {
    if (!s || !*s) return TAB_NONE;
    if (!strcmp(s, "cpu")) return TAB_CPU;
    if (!strcmp(s, "gpu")) return TAB_GPU;
    if (!strcmp(s, "ram")) return TAB_RAM;
    if (!strcmp(s, "disk")) return TAB_DISK;
    if (!strcmp(s, "net")) return TAB_NET;
    if (!strcmp(s, "sensors")) return TAB_SENSORS;
    if (!strcmp(s, "settings")) return TAB_SETTINGS;
    return TAB_NONE;
}

static bool json_find_bool(const char *json, const char *key, bool *out) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    if (!strncmp(p, "true", 4)) { *out = true; return true; }
    if (!strncmp(p, "false", 5)) { *out = false; return true; }
    return false;
}

static bool json_find_int(const char *json, const char *key, int *out) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    if (!isdigit((unsigned char)*p) && *p != '-') return false;
    *out = atoi(p);
    return true;
}

static bool json_find_str(const char *json, const char *key, char *out, size_t cap) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == ':') p++;
    if (*p != '"') return false;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i < cap - 1) out[i++] = *p++;
    out[i] = '\0';
    return true;
}

static bool apply_control_line(const char *line, ControlCfg *cfg) {
    bool force = false;
    int iv = 0;
    if (json_find_int(line, "intervalMs", &iv)) {
        if (iv < 500) iv = 500;
        if (iv > 10000) iv = 10000;
        cfg->interval_ms = iv;
    }
    bool det = false;
    char tab[32] = {0};
    if (json_find_str(line, "detailTab", tab, sizeof(tab))) {
        DetailTab nt = parse_tab(tab);
        if (nt != cfg->detail_tab && nt != TAB_NONE && nt != TAB_SETTINGS) force = true;
        cfg->detail_tab = nt;
    } else if (json_find_bool(line, "detail", &det)) {
        DetailTab nt = det ? TAB_ALL : TAB_NONE;
        if (nt == TAB_ALL && cfg->detail_tab == TAB_NONE) force = true;
        cfg->detail_tab = nt;
    }

    char nm[32] = {0};
    if (json_find_str(line, "networkMode", nm, sizeof(nm))) {
        bool na = !strcmp(nm, "all");
        if (na != cfg->network_all) force = true;
        cfg->network_all = na;
    }
    bool b = false;
    if (json_find_bool(line, "wantCores", &b)) {
        if (b && !cfg->want_cores) force = true;
        cfg->want_cores = b;
    }
    if (json_find_bool(line, "wantDiskIo", &b)) {
        if (b && !cfg->want_disk_io) force = true;
        cfg->want_disk_io = b;
    }
    if (json_find_bool(line, "wantGpuTemp", &b)) {
        if (b && !cfg->want_gpu_temp) force = true;
        cfg->want_gpu_temp = b;
    }
    if (json_find_bool(line, "paused", &b)) {
        if (!b && cfg->paused) force = true;
        cfg->paused = b;
    }
    if (json_find_bool(line, "refresh", &b) && b) {
        force = true;
    }

    const char *mp = strstr(line, "\"modules\"");
    if (mp) {
        const char *lb = strchr(mp, '[');
        const char *rb = lb ? strchr(lb, ']') : NULL;
        if (lb && rb && rb > lb) {
            unsigned int mask = 0;
            size_t mlen = (size_t)(rb - lb);
            char tmp[256];
            if (mlen >= sizeof(tmp)) mlen = sizeof(tmp) - 1;
            memcpy(tmp, lb, mlen);
            tmp[mlen] = '\0';
            if (strstr(tmp, "\"cpu\"")) mask |= MOD_CPU;
            if (strstr(tmp, "\"gpu\"")) mask |= MOD_GPU;
            if (strstr(tmp, "\"ram\"")) mask |= MOD_RAM;
            if (strstr(tmp, "\"disk\"")) mask |= MOD_DISK;
            if (strstr(tmp, "\"net\"")) mask |= MOD_NET;
            if (strstr(tmp, "\"sensors\"")) mask |= MOD_SENSORS;
            if (mask != 0) cfg->mod_mask = mask;
        }
    }
    return force;
}

/* ---- Snapshot emission ---- */
static void emit_snapshot(JsonBuf *jb, CpuState *cs, RamState *rs, GpuState *gs,
                          DiskState *ds, NetState *ns, SensorState *ss,
                          ProcScanner *ps, const ControlCfg *cfg) {
    double now = mono_sec();
    bool det_all = (cfg->detail_tab == TAB_ALL);
    bool det_cpu = det_all || (cfg->detail_tab == TAB_CPU);
    bool det_gpu = det_all || (cfg->detail_tab == TAB_GPU);
    bool det_ram = det_all || (cfg->detail_tab == TAB_RAM);
    bool det_disk = det_all || (cfg->detail_tab == TAB_DISK);
    bool det_net = det_all || (cfg->detail_tab == TAB_NET);
    bool det_sens = det_all || (cfg->detail_tab == TAB_SENSORS);

    bool do_cpu = (cfg->mod_mask & MOD_CPU) || det_cpu || det_ram;
    bool do_ram = (cfg->mod_mask & MOD_RAM) || det_ram;
    bool do_gpu = (cfg->mod_mask & MOD_GPU) || det_gpu || det_sens ||
                  ((cfg->mod_mask & MOD_SENSORS) && cfg->want_gpu_temp);
    bool do_disk = (cfg->mod_mask & MOD_DISK) || det_disk;
    bool do_net = (cfg->mod_mask & MOD_NET) || det_net;
    bool do_sens_fast = (cfg->mod_mask & MOD_SENSORS) || det_cpu;

    uint64_t total_ticks = 0;
    if (do_cpu) total_ticks = cpu_sample(cs, cfg->want_cores, det_cpu);
    if (do_ram) ram_sample(rs, det_ram);
    if (do_gpu) gpu_sample(gs, det_gpu || det_sens, cfg->want_gpu_temp || det_sens, now);
    else if (gs->nvml_ok) gpu_release_nvml(gs);
    if (do_disk) disk_sample(ds, cfg->want_disk_io, det_disk, now);
    else if (ds->probe_pid > 0) disk_probe_poll(ds, now, 0);
    if (do_net) net_sample(ns, cfg->network_all, det_net, now);

    if (det_sens) {
        sensor_sample_full(ss, gs);
    } else if (do_sens_fast) {
        sensor_sample_fast(ss, now);
    }

    if (det_cpu || det_ram) {
        proc_scan(ps, total_ticks, rs->total, det_cpu, det_ram);
    } else {
        ps->top_cpu_count = 0;
        ps->top_ram_count = 0;
    }

    /* Compute sensors summary */
    bool has_gpu_temp = (gs->count > 0 && gs->gpus[0].has_temp);
    double gpu_temp_c = has_gpu_temp ? gs->gpus[0].temp_c : 0.0;
    bool has_primary_temp = ss->has_cpu_temp || has_gpu_temp;
    double primary_temp_c = ss->has_cpu_temp ? ss->cpu_temp_c : gpu_temp_c;
    bool has_max_temp = has_primary_temp;
    double max_temp_c = primary_temp_c;
    if (has_gpu_temp && (!has_max_temp || gpu_temp_c > max_temp_c)) {
        has_max_temp = true; max_temp_c = gpu_temp_c;
    }
    if (det_sens) {
        for (int i = 0; i < ss->temp_count; i++) {
            if (!has_max_temp || ss->temps[i].value > max_temp_c) {
                has_max_temp = true; max_temp_c = ss->temps[i].value;
            }
            if (!has_primary_temp) { has_primary_temp = true; primary_temp_c = ss->temps[i].value; }
        }
    }
    bool has_fan_rpm = false;
    int primary_fan_rpm = 0;
    if (det_sens) {
        for (int i = 0; i < ss->fan_count; i++) {
            if (!strcmp(ss->fans[i].unit, "RPM") && ss->fans[i].value > 0) {
                has_fan_rpm = true; primary_fan_rpm = ss->fans[i].value; break;
            }
        }
    }
    bool has_total_pwr = false;
    double total_pwr_w = 0.0;
    if (det_sens && ss->power_count > 0) {
        has_total_pwr = true;
        for (int i = 0; i < ss->power_count; i++) total_pwr_w += ss->powers[i].value;
        total_pwr_w = round(total_pwr_w * 10.0) / 10.0;
    }

    /* Serialize compact JSON */
    jbuf_reset(jb);
    jbuf_fmt(jb, "{\"ts\":%.3f,", wall_sec());

    /* CPU */
    jbuf_lit(jb, "\"cpu\":{\"model\":");
    jbuf_str(jb, cs->model);
    jbuf_fmt(jb, ",\"cores\":%d,\"usagePct\":%.1f,\"userPct\":%.1f,\"systemPct\":%.1f,\"iowaitPct\":%.1f,\"idlePct\":%.1f,\"perCore\":[",
             cs->cores, cs->usage_pct, cs->user_pct, cs->system_pct, cs->iowait_pct, cs->idle_pct);
    for (int i = 0; i < cs->per_core_count; i++) {
        if (i > 0) jbuf_lit(jb, ",");
        jbuf_fmt(jb, "%.1f", cs->per_core[i]);
    }
    jbuf_lit(jb, "],\"freqAvgMhz\":");
    jbuf_opt_int(jb, cs->has_freq, cs->freq_avg_mhz);
    jbuf_lit(jb, ",\"freqMaxMhz\":");
    jbuf_opt_int(jb, cs->has_freq, cs->freq_max_mhz);
    jbuf_fmt(jb, ",\"loadAvg\":[%.2f,%.2f,%.2f],\"tempC\":", cs->load[0], cs->load[1], cs->load[2]);
    jbuf_opt_d1(jb, ss->has_cpu_temp, ss->cpu_temp_c);
    jbuf_fmt(jb, ",\"uptimeSec\":%lld,\"topProcesses\":[", cs->uptime_sec);
    for (int i = 0; i < ps->top_cpu_count; i++) {
        if (i > 0) jbuf_lit(jb, ",");
        jbuf_fmt(jb, "{\"pid\":%d,\"name\":", ps->top_cpu[i].pid);
        jbuf_str(jb, ps->top_cpu[i].name);
        jbuf_fmt(jb, ",\"cpuPct\":%.1f}", ps->top_cpu[i].cpu_pct);
    }
    jbuf_lit(jb, "]},");

    /* GPU */
    const GpuEntry *pg = gs->count > 0 ? &gs->gpus[0] : NULL;
    jbuf_fmt(jb, "\"gpu\":{\"available\":%s,\"count\":%d,\"name\":", pg ? "true" : "false", gs->count);
    jbuf_str(jb, pg ? pg->name : "");
    jbuf_lit(jb, ",\"vendor\":");
    jbuf_str(jb, pg ? pg->vendor : "");
    jbuf_fmt(jb, ",\"usagePct\":%.1f,\"vramUsedBytes\":%llu,\"vramTotalBytes\":%llu,\"vramPct\":%.1f,\"tempC\":",
             pg ? pg->usage_pct : 0.0,
             (unsigned long long)(pg ? pg->vram_used : 0),
             (unsigned long long)(pg ? pg->vram_total : 0),
             pg ? pg->vram_pct : 0.0);
    jbuf_opt_d1(jb, pg && pg->has_temp, pg ? pg->temp_c : 0.0);
    jbuf_lit(jb, ",\"powerW\":");
    jbuf_opt_d1(jb, pg && pg->has_power, pg ? pg->power_w : 0.0);
    jbuf_lit(jb, ",\"powerLimitW\":");
    jbuf_opt_d1(jb, pg && pg->has_plim, pg ? pg->power_limit_w : 0.0);
    jbuf_lit(jb, ",\"fanPct\":");
    jbuf_opt_d1(jb, pg && pg->has_fan_pct, pg ? pg->fan_pct : 0.0);
    jbuf_lit(jb, ",\"clockMhz\":");
    jbuf_opt_int(jb, pg && pg->has_clock, pg ? pg->clock_mhz : 0);
    jbuf_lit(jb, ",\"gpus\":[");
    if (det_gpu) {
        for (int i = 0; i < gs->count; i++) {
            const GpuEntry *e = &gs->gpus[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"id\":"); jbuf_str(jb, e->id);
            jbuf_lit(jb, ",\"name\":"); jbuf_str(jb, e->name);
            jbuf_lit(jb, ",\"vendor\":"); jbuf_str(jb, e->vendor);
            jbuf_fmt(jb, ",\"usagePct\":%.1f,\"memUtilPct\":%.1f,\"vramUsedBytes\":%llu,\"vramTotalBytes\":%llu,\"vramPct\":%.1f,\"tempC\":",
                     e->usage_pct, e->mem_util_pct, (unsigned long long)e->vram_used, (unsigned long long)e->vram_total, e->vram_pct);
            jbuf_opt_d1(jb, e->has_temp, e->temp_c);
            jbuf_lit(jb, ",\"powerW\":"); jbuf_opt_d1(jb, e->has_power, e->power_w);
            jbuf_lit(jb, ",\"powerLimitW\":"); jbuf_opt_d1(jb, e->has_plim, e->power_limit_w);
            jbuf_lit(jb, ",\"fanPct\":"); jbuf_opt_d1(jb, e->has_fan_pct, e->fan_pct);
            if (e->has_fan_rpm) jbuf_fmt(jb, ",\"fanRpm\":%d", e->fan_rpm);
            jbuf_lit(jb, ",\"clockMhz\":"); jbuf_opt_int(jb, e->has_clock, e->clock_mhz);
            jbuf_lit(jb, "}");
        }
    }
    jbuf_lit(jb, "]},");

    /* RAM */
    jbuf_fmt(jb, "\"ram\":{\"totalBytes\":%llu,\"usedBytes\":%llu,\"availableBytes\":%llu,\"freeBytes\":%llu,\"buffersBytes\":%llu,\"cachedBytes\":%llu,\"activeBytes\":%llu,\"usedPct\":%.1f,\"swapTotalBytes\":%llu,\"swapUsedBytes\":%llu,\"swapPct\":%.1f,\"pressure\":",
             (unsigned long long)rs->total, (unsigned long long)rs->used,
             (unsigned long long)rs->avail, (unsigned long long)rs->free_b,
             (unsigned long long)rs->buffers, (unsigned long long)rs->cached,
             (unsigned long long)rs->active, rs->used_pct,
             (unsigned long long)rs->swap_total, (unsigned long long)rs->swap_used, rs->swap_pct);
    jbuf_str(jb, rs->pressure);
    jbuf_lit(jb, ",\"psiAvg10\":");
    jbuf_opt_d1(jb, rs->has_psi, rs->psi_avg10);
    jbuf_lit(jb, ",\"topProcesses\":[");
    for (int i = 0; i < ps->top_ram_count; i++) {
        if (i > 0) jbuf_lit(jb, ",");
        jbuf_fmt(jb, "{\"pid\":%d,\"name\":", ps->top_ram[i].pid);
        jbuf_str(jb, ps->top_ram[i].name);
        jbuf_fmt(jb, ",\"rssBytes\":%llu,\"memPct\":%.1f}",
                 (unsigned long long)ps->top_ram[i].rss_bytes, ps->top_ram[i].mem_pct);
    }
    jbuf_lit(jb, "]},");

    /* Disk */
    const MountEntry *rm = ds->mount_count > 0 ? &ds->mounts[0] : NULL;
    jbuf_fmt(jb, "\"disk\":{\"readRate\":%.1f,\"writeRate\":%.1f,\"usedPct\":%.1f,\"usedBytes\":%llu,\"freeBytes\":%llu,\"totalBytes\":%llu,\"rootMount\":",
             ds->total_read_rate, ds->total_write_rate,
             rm ? rm->used_pct : 0.0,
             (unsigned long long)(rm ? rm->used : 0),
             (unsigned long long)(rm ? rm->free_b : 0),
             (unsigned long long)(rm ? rm->total : 0));
    jbuf_str(jb, rm ? rm->mount : "/");
    jbuf_lit(jb, ",\"volumes\":[");
    if (det_disk) {
        for (int i = 0; i < ds->mount_count; i++) {
            const MountEntry *m = &ds->mounts[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"mount\":"); jbuf_str(jb, m->mount);
            jbuf_lit(jb, ",\"device\":"); jbuf_str(jb, m->device);
            jbuf_lit(jb, ",\"fsType\":"); jbuf_str(jb, m->fs_type);
            jbuf_fmt(jb, ",\"totalBytes\":%llu,\"usedBytes\":%llu,\"freeBytes\":%llu,\"usedPct\":%.1f}",
                     (unsigned long long)m->total, (unsigned long long)m->used,
                     (unsigned long long)m->free_b, m->used_pct);
        }
    }
    jbuf_lit(jb, "],\"drives\":[");
    if (det_disk) {
        for (int i = 0; i < ds->drive_count; i++) {
            const DiskEntry *d = &ds->drives[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"name\":"); jbuf_str(jb, d->name);
            jbuf_lit(jb, ",\"model\":"); jbuf_str(jb, d->model);
            jbuf_fmt(jb, ",\"readRate\":%.1f,\"writeRate\":%.1f}", d->read_rate, d->write_rate);
        }
    }
    jbuf_lit(jb, "]},");

    /* Network */
    jbuf_lit(jb, "\"net\":{\"iface\":"); jbuf_str(jb, ns->active_iface);
    jbuf_lit(jb, ",\"mode\":"); jbuf_str(jb, cfg->network_all ? "all" : "physical");
    jbuf_fmt(jb, ",\"downloadRate\":%.1f,\"uploadRate\":%.1f,\"totalRxBytes\":%llu,\"totalTxBytes\":%llu,\"ipv4\":",
             ns->sum_down, ns->sum_up,
             (unsigned long long)ns->sum_rx, (unsigned long long)ns->sum_tx);
    jbuf_str(jb, ns->primary_ip);
    jbuf_lit(jb, ",\"speedMbps\":"); jbuf_opt_int(jb, ns->has_primary_speed, ns->primary_speed);
    jbuf_lit(jb, ",\"signalDbm\":"); jbuf_opt_int(jb, ns->has_primary_signal, ns->primary_signal);
    jbuf_lit(jb, ",\"interfaces\":[");
    if (det_net) {
        for (int i = 0; i < ns->count; i++) {
            const NicEntry *e = &ns->nics[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"name\":"); jbuf_str(jb, e->name);
            jbuf_fmt(jb, ",\"physical\":%s,\"up\":%s,\"included\":%s,\"ipv4\":",
                     e->physical ? "true" : "false",
                     e->up ? "true" : "false",
                     e->included ? "true" : "false");
            jbuf_str(jb, e->ipv4);
            jbuf_lit(jb, ",\"speedMbps\":"); jbuf_opt_int(jb, e->has_speed, e->speed_mbps);
            jbuf_fmt(jb, ",\"isWifi\":%s,\"signalDbm\":", e->is_wifi ? "true" : "false");
            jbuf_opt_int(jb, e->has_signal, e->signal_dbm);
            jbuf_fmt(jb, ",\"downloadRate\":%.1f,\"uploadRate\":%.1f,\"totalRxBytes\":%llu,\"totalTxBytes\":%llu}",
                     e->rx_rate, e->tx_rate,
                     (unsigned long long)e->rx_bytes, (unsigned long long)e->tx_bytes);
        }
    }
    jbuf_lit(jb, "]},");

    /* Sensors */
    jbuf_lit(jb, "\"sensors\":{\"cpuTempC\":"); jbuf_opt_d1(jb, ss->has_cpu_temp, ss->cpu_temp_c);
    jbuf_lit(jb, ",\"gpuTempC\":"); jbuf_opt_d1(jb, has_gpu_temp, gpu_temp_c);
    jbuf_lit(jb, ",\"primaryTempC\":"); jbuf_opt_d1(jb, has_primary_temp, primary_temp_c);
    jbuf_lit(jb, ",\"maxTempC\":"); jbuf_opt_d1(jb, has_max_temp, max_temp_c);
    jbuf_lit(jb, ",\"primaryFanRpm\":"); jbuf_opt_int(jb, has_fan_rpm, primary_fan_rpm);
    jbuf_lit(jb, ",\"totalPowerW\":"); jbuf_opt_d1(jb, has_total_pwr, total_pwr_w);
    jbuf_fmt(jb, ",\"tempCount\":%d,\"fanCount\":%d,\"temps\":[",
             det_sens ? ss->temp_count : (has_primary_temp ? 1 : 0),
             det_sens ? ss->fan_count : 0);
    if (det_sens) {
        for (int i = 0; i < ss->temp_count; i++) {
            const TempItem *t = &ss->temps[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"id\":"); jbuf_str(jb, t->id);
            jbuf_lit(jb, ",\"chip\":"); jbuf_str(jb, t->chip);
            jbuf_lit(jb, ",\"label\":"); jbuf_str(jb, t->label);
            jbuf_fmt(jb, ",\"value\":%.1f,\"max\":", t->value);
            jbuf_opt_d1(jb, t->has_max, t->max_v);
            jbuf_lit(jb, ",\"crit\":");
            jbuf_opt_d1(jb, t->has_crit, t->crit_v);
            jbuf_lit(jb, ",\"kind\":\"temp\"}");
        }
    }
    jbuf_lit(jb, "],\"fans\":[");
    if (det_sens) {
        for (int i = 0; i < ss->fan_count; i++) {
            const FanItem *f = &ss->fans[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"id\":"); jbuf_str(jb, f->id);
            jbuf_lit(jb, ",\"chip\":"); jbuf_str(jb, f->chip);
            jbuf_lit(jb, ",\"label\":"); jbuf_str(jb, f->label);
            jbuf_fmt(jb, ",\"value\":%d,\"unit\":", f->value); jbuf_str(jb, f->unit);
            jbuf_lit(jb, ",\"kind\":\"fan\"}");
        }
    }
    jbuf_lit(jb, "],\"powers\":[");
    if (det_sens) {
        for (int i = 0; i < ss->power_count; i++) {
            const ScalarItem *pw = &ss->powers[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"id\":"); jbuf_str(jb, pw->id);
            jbuf_lit(jb, ",\"chip\":"); jbuf_str(jb, pw->chip);
            jbuf_lit(jb, ",\"label\":"); jbuf_str(jb, pw->label);
            jbuf_fmt(jb, ",\"value\":%.2f,\"kind\":\"power\"}", pw->value);
        }
    }
    jbuf_lit(jb, "],\"voltages\":[");
    if (det_sens) {
        for (int i = 0; i < ss->volt_count; i++) {
            const ScalarItem *v = &ss->volts[i];
            if (i > 0) jbuf_lit(jb, ",");
            jbuf_lit(jb, "{\"id\":"); jbuf_str(jb, v->id);
            jbuf_lit(jb, ",\"chip\":"); jbuf_str(jb, v->chip);
            jbuf_lit(jb, ",\"label\":"); jbuf_str(jb, v->label);
            jbuf_fmt(jb, ",\"value\":%.3f,\"kind\":\"voltage\"}", v->value);
        }
    }
    jbuf_lit(jb, "]}}\n");
}

static volatile sig_atomic_t g_running = 1;
static void on_signal(int sig) { (void)sig; g_running = 0; }

int main(int argc, char **argv) {
    bool once = false;
    ControlCfg cfg = {
        .interval_ms = 1000,
        .mod_mask = MOD_ALL,
        .detail_tab = TAB_NONE,
        .network_all = false,
        .want_cores = false,
        .want_disk_io = false,
        .want_gpu_temp = false,
        .paused = false
    };

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--once")) once = true;
        else if (!strcmp(argv[i], "--interval-ms") && i + 1 < argc) {
            int v = atoi(argv[++i]);
            cfg.interval_ms = v < 500 ? 500 : (v > 10000 ? 10000 : v);
        } else if (!strcmp(argv[i], "--network-mode") && i + 1 < argc) {
            cfg.network_all = !strcmp(argv[++i], "all");
        } else if (!strcmp(argv[i], "--modules") && i + 1 < argc) {
            const char *ms = argv[++i];
            unsigned int m = 0;
            if (strstr(ms, "cpu")) m |= MOD_CPU;
            if (strstr(ms, "gpu")) m |= MOD_GPU;
            if (strstr(ms, "ram")) m |= MOD_RAM;
            if (strstr(ms, "disk")) m |= MOD_DISK;
            if (strstr(ms, "net")) m |= MOD_NET;
            if (strstr(ms, "sensors")) m |= MOD_SENSORS;
            if (m != 0) cfg.mod_mask = m;
        }
    }

    prctl(PR_SET_PDEATHSIG, SIGTERM);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);
    signal(SIGPIPE, SIG_IGN);

    CpuState cs; cpu_init(&cs);
    RamState rs; ram_init(&rs);
    GpuState gs; gpu_init(&gs);
    DiskState ds; disk_init(&ds);
    NetState ns; net_init(&ns);
    SensorState ss; sensor_init(&ss);
    ProcScanner ps; memset(&ps, 0, sizeof(ps)); ps.page_size = sysconf(_SC_PAGESIZE);
    JsonBuf jb; jbuf_init(&jb, 65536);

    if (once) {
        cfg.detail_tab = TAB_ALL;
        cfg.want_cores = true;
        cfg.want_disk_io = true;
        cfg.want_gpu_temp = true;
        emit_snapshot(&jb, &cs, &rs, &gs, &ds, &ns, &ss, &ps, &cfg);
        struct timespec ts = { 0, 150000000 };
        nanosleep(&ts, NULL);
        /* Bounded wait (up to 800ms) for async mount probe so --once never hangs */
        if (ds.probe_pid > 0) disk_probe_poll(&ds, mono_sec(), 800);
        emit_snapshot(&jb, &cs, &rs, &gs, &ds, &ns, &ss, &ps, &cfg);
        fwrite(jb.data, 1, jb.len, stdout);
        fflush(stdout);
    } else {
        /* Prime baseline counters, emit first fast sample after 150ms */
        emit_snapshot(&jb, &cs, &rs, &gs, &ds, &ns, &ss, &ps, &cfg);
        struct timespec ts = { 0, 150000000 };
        nanosleep(&ts, NULL);
        emit_snapshot(&jb, &cs, &rs, &gs, &ds, &ns, &ss, &ps, &cfg);
        if (fwrite(jb.data, 1, jb.len, stdout) != jb.len || fflush(stdout) != 0) g_running = 0;

        bool watch_stdin = !isatty(STDIN_FILENO);
        char inbuf[4096];
        size_t inlen = 0;

        while (g_running) {
            double deadline = mono_sec() + (double)cfg.interval_ms / 1000.0;
            bool force_now = false;

            while (g_running) {
                int timeout_ms;
                if (cfg.paused && watch_stdin) {
                    timeout_ms = -1; /* True zero-CPU sleep while bar is hidden/fullscreen/locked */
                } else {
                    double rem = deadline - mono_sec();
                    if (rem <= 0.0) break;
                    timeout_ms = (int)(rem * 1000.0);
                    if (timeout_ms < 1) timeout_ms = 1;
                }

                if (watch_stdin) {
                    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN };
                    int pr = poll(&pfd, 1, timeout_ms);
                    if (pr < 0) {
                        if (errno == EINTR) continue;
                        g_running = 0;
                        break;
                    }
                    if (pr == 0) break;
                    if (pfd.revents & (POLLIN | POLLHUP | POLLERR)) {
                        ssize_t r = read(STDIN_FILENO, inbuf + inlen, sizeof(inbuf) - 1 - inlen);
                        if (r <= 0) {
                            g_running = 0; /* Parent closed stdin -> clean exit */
                            break;
                        }
                        inlen += (size_t)r;
                        inbuf[inlen] = '\0';
                        char *start = inbuf;
                        char *nl;
                        while ((nl = strchr(start, '\n')) != NULL) {
                            *nl = '\0';
                            if (apply_control_line(start, &cfg)) force_now = true;
                            start = nl + 1;
                        }
                        size_t rem_len = strlen(start);
                        if (rem_len > 0 && start != inbuf) memmove(inbuf, start, rem_len);
                        inlen = rem_len;
                        inbuf[inlen] = '\0';
                        if (inlen >= sizeof(inbuf) - 2) inlen = 0;
                        if (force_now && !cfg.paused) break;
                    }
                } else {
                    struct timespec st = { timeout_ms / 1000, (timeout_ms % 1000) * 1000000L };
                    nanosleep(&st, NULL);
                    break;
                }
            }

            if (!g_running) break;
            if (cfg.paused) continue;
            emit_snapshot(&jb, &cs, &rs, &gs, &ds, &ns, &ss, &ps, &cfg);
            if (fwrite(jb.data, 1, jb.len, stdout) != jb.len || fflush(stdout) != 0) break;
        }
    }

    free(jb.data);
    if (cs.fd_stat >= 0) close(cs.fd_stat);
    if (cs.fd_loadavg >= 0) close(cs.fd_loadavg);
    if (cs.fd_uptime >= 0) close(cs.fd_uptime);
    if (rs.fd_meminfo >= 0) close(rs.fd_meminfo);
    disk_close(&ds);
    if (ss.fd_cpu_temp >= 0) close(ss.fd_cpu_temp);
    net_close_fds(&ns);
    gpu_close(&gs);
    return 0;
}
