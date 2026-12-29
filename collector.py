#!/usr/bin/env python3
"""Lightweight Linux system telemetry collector for Stats for Omarchy.

Reads kernel procfs/sysfs directly (plus optional in-process NVML via ctypes for
NVIDIA GPUs) so polling stays fast and avoids spawning per-tick subprocesses.

Modes:
  - Default (streaming): prints one JSON object per line to stdout and listens
    for optional JSON control commands on stdin:
      {"intervalMs": 1000, "detail": false, "networkMode": "physical", "modules": [...]}
    Exits cleanly on stdin EOF or parent death (PR_SET_PDEATHSIG).
  - --once: captures a short 150ms delta window and prints one full detail JSON
    snapshot to stdout, then exits.
"""

from __future__ import annotations

import argparse
import ctypes
import fcntl
import glob
import json
import os
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
from typing import Any, Dict, List, Optional, Set, Tuple

PR_SET_PDEATHSIG = 1
SIOCGIFADDR = 0x8915

PHYSICAL_DISK_RE = re.compile(
    r"^(?:nvme\d+n\d+|sd[a-z]+|vd[a-z]+|hd[a-z]+|xvd[a-z]+|mmcblk\d+)$"
)
PSEUDO_FS_TYPES = {
    "autofs",
    "binfmt_misc",
    "bpf",
    "cgroup",
    "cgroup2",
    "configfs",
    "debugfs",
    "devpts",
    "devtmpfs",
    "efivarfs",
    "fuse.gvfsd-fuse",
    "fuse.portal",
    "fusectl",
    "hugetlbfs",
    "mqueue",
    "nsfs",
    "overlay",
    "proc",
    "pstore",
    "ramfs",
    "rpc_pipefs",
    "securityfs",
    "selinuxfs",
    "squashfs",
    "sysfs",
    "tmpfs",
    "tracefs",
    "nfs",
    "nfs4",
    "cifs",
    "smb3",
    "smbfs",
    "9p",
    "afs",
    "ceph",
    "glusterfs",
    "lustre",
    "davfs",
    "ncpfs",
    "ocfs2",
    "gfs2",
}


def set_pdeathsig() -> None:
    """Ask the Linux kernel to send SIGTERM if our parent process exits."""
    if not sys.platform.startswith("linux"):
        return
    try:
        libc = ctypes.CDLL(None)
        libc.prctl(PR_SET_PDEATHSIG, signal.SIGTERM, 0, 0, 0)
    except Exception:
        pass


def read_text(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def read_float(path: str) -> Optional[float]:
    txt = read_text(path)
    if not txt:
        return None
    try:
        return float(txt)
    except ValueError:
        return None


def read_int(path: str) -> Optional[int]:
    txt = read_text(path)
    if not txt:
        return None
    try:
        return int(txt)
    except ValueError:
        return None


def sanitize_str(value: Any, max_len: int = 80) -> str:
    s = str(value or "").replace("\x00", "").replace("\r", " ").replace("\n", " ").strip()
    if len(s) > max_len:
        return s[: max_len - 1] + "…"
    return s


# ---------------------------------------------------------------------------
# In-process NVIDIA NVML wrapper (ctypes, zero per-tick subprocess spawns)
# ---------------------------------------------------------------------------


class _NvmlUtilization(ctypes.Structure):
    _fields_ = [("gpu", ctypes.c_uint), ("memory", ctypes.c_uint)]


class _NvmlMemory(ctypes.Structure):
    _fields_ = [
        ("total", ctypes.c_ulonglong),
        ("free", ctypes.c_ulonglong),
        ("used", ctypes.c_ulonglong),
    ]


class NvmlReader:
    def __init__(self) -> None:
        self._lib = None
        self._handles: List[Tuple[ctypes.c_void_p, str]] = []
        self._initialized = False
        self._tried = False

    def _ensure_init(self) -> bool:
        if self._tried:
            return self._initialized
        self._tried = True
        for soname in ("libnvidia-ml.so.1", "libnvidia-ml.so"):
            try:
                lib = ctypes.CDLL(soname)
                if lib.nvmlInit_v2() != 0:
                    continue
                cnt = ctypes.c_uint(0)
                if lib.nvmlDeviceGetCount_v2(ctypes.byref(cnt)) != 0 or cnt.value == 0:
                    lib.nvmlShutdown()
                    continue
                handles: List[Tuple[ctypes.c_void_p, str]] = []
                for idx in range(cnt.value):
                    h = ctypes.c_void_p()
                    if lib.nvmlDeviceGetHandleByIndex_v2(idx, ctypes.byref(h)) != 0:
                        continue
                    buf = ctypes.create_string_buffer(96)
                    if lib.nvmlDeviceGetName(h, buf, 96) == 0:
                        name = sanitize_str(buf.value.decode("utf-8", errors="replace"), 64)
                    else:
                        name = f"NVIDIA GPU {idx}"
                    handles.append((h, name))
                if handles:
                    self._lib = lib
                    self._handles = handles
                    self._initialized = True
                    return True
                lib.nvmlShutdown()
            except Exception:
                continue
        return False

    def read_gpus(self, full_detail: bool = True, want_temp: bool = True) -> List[Dict[str, Any]]:
        if not self._ensure_init() or not self._lib:
            return []
        lib = self._lib
        out: List[Dict[str, Any]] = []
        limit = len(self._handles) if full_detail else 1
        for idx, (h, name) in enumerate(self._handles[:limit]):
            entry: Dict[str, Any] = {
                "id": f"nvidia:{idx}",
                "name": name,
                "vendor": "NVIDIA",
                "usagePct": 0.0,
                "memUtilPct": 0.0,
                "vramUsedBytes": 0,
                "vramTotalBytes": 0,
                "vramPct": 0.0,
                "tempC": None,
                "powerW": None,
                "powerLimitW": None,
                "fanPct": None,
                "clockMhz": None,
            }
            try:
                util = _NvmlUtilization()
                if lib.nvmlDeviceGetUtilizationRates(h, ctypes.byref(util)) == 0:
                    entry["usagePct"] = float(util.gpu)
                    entry["memUtilPct"] = float(util.memory)
            except Exception:
                pass
            if full_detail or want_temp:
                try:
                    temp = ctypes.c_uint(0)
                    if lib.nvmlDeviceGetTemperature(h, 0, ctypes.byref(temp)) == 0:
                        entry["tempC"] = float(temp.value)
                except Exception:
                    pass
            if full_detail:
                try:
                    mem = _NvmlMemory()
                    if lib.nvmlDeviceGetMemoryInfo(h, ctypes.byref(mem)) == 0:
                        entry["vramUsedBytes"] = int(mem.used)
                        entry["vramTotalBytes"] = int(mem.total)
                        if mem.total > 0:
                            entry["vramPct"] = round((mem.used / mem.total) * 100.0, 1)
                except Exception:
                    pass
                try:
                    pwr = ctypes.c_uint(0)
                    if lib.nvmlDeviceGetPowerUsage(h, ctypes.byref(pwr)) == 0:
                        entry["powerW"] = round(pwr.value / 1000.0, 1)
                except Exception:
                    pass
                try:
                    plim = ctypes.c_uint(0)
                    if lib.nvmlDeviceGetEnforcedPowerLimit(h, ctypes.byref(plim)) == 0:
                        entry["powerLimitW"] = round(plim.value / 1000.0, 1)
                except Exception:
                    pass
                try:
                    fan = ctypes.c_uint(0)
                    if lib.nvmlDeviceGetFanSpeed(h, ctypes.byref(fan)) == 0:
                        entry["fanPct"] = float(fan.value)
                except Exception:
                    pass
                try:
                    clk = ctypes.c_uint(0)
                    if lib.nvmlDeviceGetClockInfo(h, 0, ctypes.byref(clk)) == 0:
                        entry["clockMhz"] = int(clk.value)
                except Exception:
                    pass
            out.append(entry)
        return out

    def close(self) -> None:
        if self._initialized and self._lib:
            try:
                self._lib.nvmlShutdown()
            except Exception:
                pass
        self._initialized = False


# ---------------------------------------------------------------------------
# Linux sysfs / procfs parsers
# ---------------------------------------------------------------------------


def parse_proc_stat() -> Tuple[Optional[Tuple[int, ...]], List[Tuple[int, ...]]]:
    """Return (aggregate_tuple, [per_core_tuples]) from /proc/stat."""
    agg: Optional[Tuple[int, ...]] = None
    cores: List[Tuple[int, ...]] = []
    try:
        with open("/proc/stat", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if not line.startswith("cpu"):
                    break
                parts = line.split()
                if len(parts) < 5:
                    continue
                nums = tuple(int(x) for x in parts[1:11])
                if parts[0] == "cpu":
                    agg = nums
                elif parts[0][3:].isdigit():
                    cores.append(nums)
    except OSError:
        pass
    return agg, cores


def cpu_delta_breakdown(
    prev: Optional[Tuple[int, ...]], curr: Optional[Tuple[int, ...]]
) -> Dict[str, float]:
    if not prev or not curr:
        return {"usagePct": 0.0, "userPct": 0.0, "systemPct": 0.0, "iowaitPct": 0.0, "idlePct": 100.0}
    n = min(len(prev), len(curr))
    deltas = [max(0, curr[i] - prev[i]) for i in range(n)]
    total = sum(deltas)
    if total <= 0:
        return {"usagePct": 0.0, "userPct": 0.0, "systemPct": 0.0, "iowaitPct": 0.0, "idlePct": 100.0}
    user = deltas[0] + (deltas[1] if n > 1 else 0)
    system = (
        (deltas[2] if n > 2 else 0)
        + (deltas[5] if n > 5 else 0)
        + (deltas[6] if n > 6 else 0)
        + (deltas[7] if n > 7 else 0)
    )
    idle = deltas[3] if n > 3 else 0
    iowait = deltas[4] if n > 4 else 0
    busy = max(0, total - idle - iowait)
    return {
        "usagePct": round(busy / total * 100.0, 1),
        "userPct": round(user / total * 100.0, 1),
        "systemPct": round(system / total * 100.0, 1),
        "iowaitPct": round(iowait / total * 100.0, 1),
        "idlePct": round((idle + iowait) / total * 100.0, 1),
    }


def read_cpu_model_and_count() -> Tuple[str, int]:
    model = ""
    cores = 0
    try:
        with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("processor"):
                    cores += 1
                elif not model and (
                    line.startswith("model name") or line.startswith("Hardware")
                ):
                    _, _, val = line.partition(":")
                    model = sanitize_str(val, 64)
    except OSError:
        pass
    if cores <= 0:
        cores = os.cpu_count() or 1
    return (model or "CPU"), cores


def read_cpu_freq_mhz() -> Tuple[Optional[int], Optional[int]]:
    """Return (avg_mhz, max_mhz) across online CPUs."""
    freqs: List[float] = []
    paths = sorted(glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq"))
    for p in paths:
        v = read_int(p)
        if v is not None and v > 0:
            freqs.append(v / 1000.0)
    if not freqs:
        try:
            with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    if line.startswith("cpu MHz"):
                        _, _, val = line.partition(":")
                        try:
                            freqs.append(float(val.strip()))
                        except ValueError:
                            pass
        except OSError:
            pass
    if not freqs:
        return None, None
    return int(round(sum(freqs) / len(freqs))), int(round(max(freqs)))


def read_loadavg() -> List[float]:
    txt = read_text("/proc/loadavg")
    parts = txt.split()
    if len(parts) >= 3:
        try:
            return [round(float(parts[0]), 2), round(float(parts[1]), 2), round(float(parts[2]), 2)]
        except ValueError:
            pass
    return [0.0, 0.0, 0.0]


def read_uptime_sec() -> int:
    txt = read_text("/proc/uptime")
    if txt:
        try:
            return int(float(txt.split()[0]))
        except ValueError:
            pass
    return 0


def read_meminfo() -> Dict[str, Any]:
    kv: Dict[str, int] = {}
    try:
        with open("/proc/meminfo", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                key, _, rest = line.partition(":")
                if not rest:
                    continue
                parts = rest.split()
                if not parts:
                    continue
                try:
                    val = int(parts[0])
                except ValueError:
                    continue
                if len(parts) > 1 and parts[1].lower() == "kb":
                    val *= 1024
                kv[key] = val
    except OSError:
        pass

    total = kv.get("MemTotal", 0)
    free = kv.get("MemFree", 0)
    avail = kv.get("MemAvailable", free)
    buffers = kv.get("Buffers", 0)
    cached = kv.get("Cached", 0) + kv.get("SReclaimable", 0)
    active = kv.get("Active", 0)
    used = max(0, total - avail)
    used_pct = round((used / total) * 100.0, 1) if total > 0 else 0.0

    swap_total = kv.get("SwapTotal", 0)
    swap_free = kv.get("SwapFree", 0)
    swap_used = max(0, swap_total - swap_free)
    swap_pct = round((swap_used / swap_total) * 100.0, 1) if swap_total > 0 else 0.0

    # Linux PSI memory pressure if available
    psi_avg10: Optional[float] = None
    psi_txt = read_text("/proc/pressure/memory")
    for line in psi_txt.splitlines():
        if line.startswith("some "):
            m = re.search(r"avg10=([0-9.]+)", line)
            if m:
                try:
                    psi_avg10 = float(m.group(1))
                except ValueError:
                    pass
            break

    pressure = "normal"
    if used_pct >= 88.0 or (psi_avg10 is not None and psi_avg10 >= 15.0):
        pressure = "critical"
    elif used_pct >= 72.0 or (psi_avg10 is not None and psi_avg10 >= 3.0):
        pressure = "warning"

    return {
        "totalBytes": total,
        "usedBytes": used,
        "availableBytes": avail,
        "freeBytes": free,
        "buffersBytes": buffers,
        "cachedBytes": cached,
        "activeBytes": active,
        "usedPct": used_pct,
        "swapTotalBytes": swap_total,
        "swapUsedBytes": swap_used,
        "swapPct": swap_pct,
        "pressure": pressure,
        "psiAvg10": psi_avg10,
    }


def read_diskstats_raw() -> Dict[str, Tuple[int, int, int]]:
    """Return {dev: (sectors_read, sectors_written, sector_size)} for physical disks."""
    result: Dict[str, Tuple[int, int, int]] = {}
    try:
        with open("/proc/diskstats", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.split()
                if len(parts) < 10:
                    continue
                dev = parts[2]
                if not PHYSICAL_DISK_RE.match(dev):
                    continue
                sectors_read = int(parts[5])
                sectors_written = int(parts[9])
                sec_size = read_int(f"/sys/block/{dev}/queue/hw_sector_size") or 512
                result[dev] = (sectors_read, sectors_written, sec_size)
    except OSError:
        pass
    return result


def read_disk_mounts() -> List[Dict[str, Any]]:
    """Return deduplicated real filesystem mounts from /proc/self/mounts."""
    mounts_by_dev: Dict[int, Tuple[str, str, str]] = {}
    mounts_by_src: Dict[str, Tuple[int, str, str]] = {}
    try:
        with open("/proc/self/mounts", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.split()
                if len(parts) < 3:
                    continue
                src, mnt, fstype = parts[0], parts[1], parts[2]
                # Decode octal escapes like \040 for spaces
                mnt = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), mnt)
                if fstype in PSEUDO_FS_TYPES or fstype.startswith("fuse."):
                    continue
                if mnt.startswith(("/proc", "/sys", "/dev", "/run/credentials", "/tmp/.mount_")):
                    continue
                if not src.startswith("/"):
                    continue
                try:
                    st = os.stat(mnt)
                except OSError:
                    continue
                # Deduplicate btrfs/bind subvolumes sharing the same block source:
                # keep "/" if present, otherwise shortest mountpoint path.
                existing_src = mounts_by_src.get(src)
                if existing_src is not None:
                    old_dev, old_mnt, _ = existing_src
                    if mnt == "/" or (old_mnt != "/" and len(mnt) < len(old_mnt)):
                        mounts_by_dev.pop(old_dev, None)
                        mounts_by_src[src] = (st.st_dev, mnt, fstype)
                        mounts_by_dev[st.st_dev] = (src, mnt, fstype)
                    continue
                existing_dev = mounts_by_dev.get(st.st_dev)
                if existing_dev is not None:
                    _, old_mnt, _ = existing_dev
                    if mnt == "/" or (old_mnt != "/" and len(mnt) < len(old_mnt)):
                        mounts_by_dev[st.st_dev] = (src, mnt, fstype)
                        mounts_by_src[src] = (st.st_dev, mnt, fstype)
                    continue
                mounts_by_dev[st.st_dev] = (src, mnt, fstype)
                mounts_by_src[src] = (st.st_dev, mnt, fstype)
    except OSError:
        pass

    volumes: List[Dict[str, Any]] = []
    for src, mnt, fstype in mounts_by_dev.values():
        try:
            sv = os.statvfs(mnt)
        except OSError:
            continue
        total = sv.f_blocks * sv.f_frsize
        if total <= 0:
            continue
        free_avail = sv.f_bavail * sv.f_frsize
        free_all = sv.f_bfree * sv.f_frsize
        used = max(0, total - free_all)
        used_pct = round((used / total) * 100.0, 1)
        volumes.append(
            {
                "mount": sanitize_str(mnt, 64),
                "device": sanitize_str(src, 64),
                "fsType": sanitize_str(fstype, 24),
                "totalBytes": total,
                "usedBytes": used,
                "freeBytes": free_avail,
                "usedPct": used_pct,
            }
        )

    volumes.sort(key=lambda v: (0 if v["mount"] == "/" else 1, -v["totalBytes"], v["mount"]))
    return volumes[:8]


def get_iface_ipv4(iface: str) -> str:
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            packed = struct.pack("256s", iface.encode("utf-8")[:15])
            res = fcntl.ioctl(sock.fileno(), SIOCGIFADDR, packed)
            return socket.inet_ntoa(res[20:24])
        finally:
            sock.close()
    except OSError:
        return ""


def read_wifi_signals() -> Dict[str, int]:
    """Return {iface: signal_dbm} from /proc/net/wireless."""
    signals: Dict[str, int] = {}
    try:
        with open("/proc/net/wireless", "r", encoding="utf-8", errors="replace") as f:
            lines = f.readlines()[2:]
        for line in lines:
            if ":" not in line:
                continue
            name, rest = line.split(":", 1)
            parts = rest.split()
            if len(parts) >= 3:
                try:
                    signals[name.strip()] = int(float(parts[2].rstrip(".")))
                except ValueError:
                    pass
    except OSError:
        pass
    return signals


def read_net_interfaces_raw() -> List[Dict[str, Any]]:
    """Read /sys/class/net/* counters & metadata without subprocesses."""
    ifaces: List[Dict[str, Any]] = []
    wifi_signals = read_wifi_signals()
    try:
        names = sorted(os.listdir("/sys/class/net"))
    except OSError:
        return ifaces

    for name in names:
        if name == "lo":
            continue
        dev_path = f"/sys/class/net/{name}"
        physical = os.path.islink(f"{dev_path}/device")
        oper = read_text(f"{dev_path}/operstate")
        # TUN devices (like mihomo/wireguard) often report "unknown" while active
        up = oper == "up" or (not physical and oper == "unknown")
        rx = read_int(f"{dev_path}/statistics/rx_bytes") or 0
        tx = read_int(f"{dev_path}/statistics/tx_bytes") or 0
        speed = read_int(f"{dev_path}/speed")
        if speed is not None and speed <= 0:
            speed = None
        is_wifi = os.path.isdir(f"{dev_path}/wireless") or name in wifi_signals
        ifaces.append(
            {
                "name": sanitize_str(name, 32),
                "physical": physical,
                "up": up,
                "operstate": oper or "unknown",
                "rxBytes": rx,
                "txBytes": tx,
                "speedMbps": speed,
                "isWifi": is_wifi,
                "signalDbm": wifi_signals.get(name),
            }
        )
    return ifaces


def read_hwmon_sensors() -> Dict[str, Any]:
    """Walk /sys/class/hwmon/hwmon* directly for temps, fans, power, voltages."""
    temps: List[Dict[str, Any]] = []
    fans: List[Dict[str, Any]] = []
    powers: List[Dict[str, Any]] = []
    voltages: List[Dict[str, Any]] = []

    hwmon_dirs = sorted(glob.glob("/sys/class/hwmon/hwmon*"), key=lambda p: int(re.sub(r"\D", "", os.path.basename(p)) or 0))
    chip_counts: Dict[str, int] = {}
    chip_names: Dict[str, str] = {}
    for hdir in hwmon_dirs:
        c = sanitize_str(read_text(f"{hdir}/name") or os.path.basename(hdir), 32)
        chip_names[hdir] = c
        chip_counts[c] = chip_counts.get(c, 0) + 1
    chip_seen: Dict[str, int] = {}

    def num_key(pattern: str, name: str) -> int:
        m = re.match(pattern, name)
        return int(m.group(1)) if m else 999999

    for hdir in hwmon_dirs:
        chip = chip_names[hdir]
        chip_seen[chip] = chip_seen.get(chip, 0) + 1
        chip_tag = chip
        if chip_counts.get(chip, 0) > 1:
            dev_model = sanitize_str(read_text(f"{hdir}/device/model"), 24)
            chip_tag = f"{chip}#{chip_seen[chip]}" if not dev_model else f"{dev_model} #{chip_seen[chip]}"
        try:
            entries = os.listdir(hdir)
        except OSError:
            continue

        # Temperatures (sorted by numeric sensor index)
        temp_files = sorted(
            [fn for fn in entries if re.match(r"^temp\d+_input$", fn)],
            key=lambda fn: num_key(r"^temp(\d+)_input$", fn),
        )
        for fn in temp_files:
            m = re.match(r"^temp(\d+)_input$", fn)
            if not m:
                continue
            idx = m.group(1)
            raw = read_int(f"{hdir}/{fn}")
            if raw is None:
                continue
            val_c = round(raw / 1000.0, 1)
            if val_c < -50.0 or val_c > 200.0:
                continue
            raw_label = read_text(f"{hdir}/temp{idx}_label")
            if raw_label:
                label = sanitize_str(
                    f"{chip_tag} · {raw_label}" if chip_counts.get(chip, 0) > 1 else raw_label,
                    44,
                )
            else:
                label = sanitize_str(f"{chip_tag} #{idx}", 44)
            crit_raw = read_int(f"{hdir}/temp{idx}_crit")
            max_raw = read_int(f"{hdir}/temp{idx}_max")
            crit_c = round(crit_raw / 1000.0, 1) if crit_raw and 0 < crit_raw < 200000 else None
            max_c = round(max_raw / 1000.0, 1) if max_raw and 0 < max_raw < 200000 else None
            temps.append(
                {
                    "id": f"{os.path.basename(hdir)}:temp{idx}",
                    "chip": chip,
                    "label": label,
                    "value": val_c,
                    "max": max_c,
                    "crit": crit_c,
                    "kind": "temp",
                }
            )

        # Fans
        fan_files = sorted(
            [fn for fn in entries if re.match(r"^fan\d+_input$", fn)],
            key=lambda fn: num_key(r"^fan(\d+)_input$", fn),
        )
        for fn in fan_files:
            m = re.match(r"^fan(\d+)_input$", fn)
            if not m:
                continue
            idx = m.group(1)
            rpm = read_int(f"{hdir}/{fn}")
            if rpm is None or rpm < 0 or rpm > 30000:
                continue
            label = sanitize_str(read_text(f"{hdir}/fan{idx}_label") or f"{chip_tag} Fan {idx}", 44)
            fans.append(
                {
                    "id": f"{os.path.basename(hdir)}:fan{idx}",
                    "chip": chip,
                    "label": label,
                    "value": rpm,
                    "unit": "RPM",
                    "kind": "fan",
                }
            )

        # Power (prefer power*_average, fallback power*_input; units are microwatts)
        seen_pwr: Set[str] = set()
        for suffix in ("average", "input"):
            pwr_files = sorted(
                [fn for fn in entries if re.match(rf"^power\d+_{suffix}$", fn)],
                key=lambda fn: num_key(rf"^power(\d+)_{suffix}$", fn),
            )
            for fn in pwr_files:
                m = re.match(rf"^power(\d+)_{suffix}$", fn)
                if not m:
                    continue
                idx = m.group(1)
                if idx in seen_pwr:
                    continue
                uw = read_int(f"{hdir}/{fn}")
                if uw is None or uw < 0:
                    continue
                seen_pwr.add(idx)
                label = sanitize_str(read_text(f"{hdir}/power{idx}_label") or f"{chip_tag} Power {idx}", 44)
                powers.append(
                    {
                        "id": f"{os.path.basename(hdir)}:power{idx}",
                        "chip": chip,
                        "label": label,
                        "value": round(uw / 1_000_000.0, 2),
                        "kind": "power",
                    }
                )

        # Voltages (millivolts)
        in_files = sorted(
            [fn for fn in entries if re.match(r"^in\d+_input$", fn)],
            key=lambda fn: num_key(r"^in(\d+)_input$", fn),
        )
        for fn in in_files:
            m = re.match(r"^in(\d+)_input$", fn)
            if not m:
                continue
            idx = m.group(1)
            mv = read_int(f"{hdir}/{fn}")
            if mv is None or mv < 0 or mv > 50000:
                continue
            label = sanitize_str(read_text(f"{hdir}/in{idx}_label") or f"{chip_tag} in{idx}", 44)
            voltages.append(
                {
                    "id": f"{os.path.basename(hdir)}:in{idx}",
                    "chip": chip,
                    "label": label,
                    "value": round(mv / 1000.0, 3),
                    "kind": "voltage",
                }
            )

    def temp_priority(t: Dict[str, Any]) -> Tuple[int, str]:
        chip = t["chip"].lower()
        lbl = t["label"].lower()
        if "package" in lbl or "tctl" in lbl or "tdie" in lbl:
            return (0, lbl)
        if chip == "nvidia" or chip == "amdgpu":
            return (1, lbl)
        if "composite" in lbl:
            return (2, lbl)
        if chip in ("coretemp", "k10temp", "zenpower"):
            return (4, lbl)
        return (3, lbl)

    temps.sort(key=temp_priority)

    return {
        "temps": temps,
        "fans": fans,
        "powers": powers,
        "voltages": voltages,
    }


def read_sysfs_gpus() -> List[Dict[str, Any]]:
    """Read AMD (amdgpu) and Intel (i915/xe) GPUs from /sys/class/drm."""
    gpus: List[Dict[str, Any]] = []
    cards = sorted(glob.glob("/sys/class/drm/card[0-9]*"))
    for card in cards:
        base = os.path.basename(card)
        if "-" in base:
            continue
        dev = f"{card}/device"
        vendor_hex = read_text(f"{dev}/vendor").lower()
        if vendor_hex == "0x10de":
            # NVIDIA handled by NVML / nvidia-smi
            continue
        if vendor_hex == "0x1002":
            # AMD GPU
            busy = read_int(f"{dev}/gpu_busy_percent")
            vram_used = read_int(f"{dev}/mem_info_vram_used") or 0
            vram_total = read_int(f"{dev}/mem_info_vram_total") or 0
            temp_c: Optional[float] = None
            power_w: Optional[float] = None
            fan_rpm: Optional[int] = None
            for hdir in sorted(glob.glob(f"{dev}/hwmon/hwmon*")):
                t = read_int(f"{hdir}/temp1_input")
                if t is not None:
                    temp_c = round(t / 1000.0, 1)
                p = read_int(f"{hdir}/power1_average") or read_int(f"{hdir}/power1_input")
                if p is not None:
                    power_w = round(p / 1_000_000.0, 1)
                f_rpm = read_int(f"{hdir}/fan1_input")
                if f_rpm is not None:
                    fan_rpm = f_rpm
                break
            vram_pct = round((vram_used / vram_total) * 100.0, 1) if vram_total > 0 else 0.0
            gpus.append(
                {
                    "id": f"amd:{base}",
                    "name": f"AMD Radeon ({base})",
                    "vendor": "AMD",
                    "usagePct": float(busy or 0),
                    "memUtilPct": vram_pct,
                    "vramUsedBytes": vram_used,
                    "vramTotalBytes": vram_total,
                    "vramPct": vram_pct,
                    "tempC": temp_c,
                    "powerW": power_w,
                    "powerLimitW": None,
                    "fanPct": None,
                    "fanRpm": fan_rpm,
                    "clockMhz": None,
                }
            )
        elif vendor_hex == "0x8086":
            # Intel integrated / Arc GPU
            act = read_int(f"{card}/gt_act_freq_mhz") or read_int(f"{dev}/tile0/gt0/freq0/act_freq")
            mx = read_int(f"{card}/gt_max_freq_mhz") or read_int(f"{dev}/tile0/gt0/freq0/max_freq")
            if act is None and mx is None:
                continue
            usage = round((act / mx) * 100.0, 1) if (act is not None and mx and mx > 0) else 0.0
            gpus.append(
                {
                    "id": f"intel:{base}",
                    "name": f"Intel Graphics ({base})",
                    "vendor": "Intel",
                    "usagePct": min(100.0, max(0.0, usage)),
                    "memUtilPct": 0.0,
                    "vramUsedBytes": 0,
                    "vramTotalBytes": 0,
                    "vramPct": 0.0,
                    "tempC": None,
                    "powerW": None,
                    "powerLimitW": None,
                    "fanPct": None,
                    "clockMhz": act,
                }
            )
    return gpus


def read_nvidia_smi_fallback() -> List[Dict[str, Any]]:
    if not shutil.which("nvidia-smi"):
        return []
    try:
        out = subprocess.check_output(
            [
                "nvidia-smi",
                "--query-gpu=name,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu,power.draw,power.limit,fan.speed,clocks.gr",
                "--format=csv,noheader,nounits",
            ],
            stderr=subprocess.DEVNULL,
            timeout=1.5,
            text=True,
        )
    except Exception:
        return []

    def num(s: str) -> Optional[float]:
        s = s.strip()
        if not s or s.upper() in ("[N/A]", "N/A", "[NOT SUPPORTED]"):
            return None
        try:
            return float(s)
        except ValueError:
            return None

    gpus: List[Dict[str, Any]] = []
    for idx, line in enumerate(out.strip().splitlines()):
        cols = [c.strip() for c in line.split(",")]
        if len(cols) < 6:
            continue
        vram_used_mb = num(cols[3]) or 0.0
        vram_total_mb = num(cols[4]) or 0.0
        vram_used = int(vram_used_mb * 1024 * 1024)
        vram_total = int(vram_total_mb * 1024 * 1024)
        vram_pct = round((vram_used / vram_total) * 100.0, 1) if vram_total > 0 else 0.0
        gpus.append(
            {
                "id": f"nvidia:{idx}",
                "name": sanitize_str(cols[0], 64),
                "vendor": "NVIDIA",
                "usagePct": num(cols[1]) or 0.0,
                "memUtilPct": num(cols[2]) or 0.0,
                "vramUsedBytes": vram_used,
                "vramTotalBytes": vram_total,
                "vramPct": vram_pct,
                "tempC": num(cols[5]),
                "powerW": num(cols[6]) if len(cols) > 6 else None,
                "powerLimitW": num(cols[7]) if len(cols) > 7 else None,
                "fanPct": num(cols[8]) if len(cols) > 8 else None,
                "clockMhz": int(num(cols[9])) if len(cols) > 9 and num(cols[9]) is not None else None,
            }
        )
    return gpus


def pick_cpu_temp(hwmon_temps: List[Dict[str, Any]]) -> Optional[float]:
    """Pick the best CPU package temperature from hwmon readings."""
    # Priority 1: Package id 0 / Tctl / Tdie
    for t in hwmon_temps:
        chip = t["chip"].lower()
        lbl = t["label"].lower()
        if chip in ("coretemp", "k10temp", "zenpower", "cpu_thermal", "thinkpad"):
            if "package" in lbl or "tctl" in lbl or "tdie" in lbl or "cpu" in lbl:
                return float(t["value"])
    # Priority 2: any coretemp / k10temp reading
    for t in hwmon_temps:
        if t["chip"].lower() in ("coretemp", "k10temp", "zenpower"):
            return float(t["value"])
    # Priority 3: acpitz fallback
    for t in hwmon_temps:
        if t["chip"].lower() == "acpitz":
            return float(t["value"])
    return None


# ---------------------------------------------------------------------------
# Fast /proc process scanner (only active when detail panel is open)
# ---------------------------------------------------------------------------


class ProcessScanner:
    def __init__(self) -> None:
        self._prev_proc_ticks: Dict[int, int] = {}
        self._prev_total_ticks: int = 0
        self._page_size: int = os.sysconf("SC_PAGE_SIZE")
        self._cpu_count: int = os.cpu_count() or 1

    def sample(
        self, total_cpu_ticks: int, total_mem_bytes: int, top_n: int = 5
    ) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
        curr_ticks: Dict[int, int] = {}
        cpu_rows: List[Tuple[float, int, str]] = []
        mem_rows: List[Tuple[int, int, str]] = []

        delta_total = max(0, total_cpu_ticks - self._prev_total_ticks)

        try:
            entries = os.listdir("/proc")
        except OSError:
            return [], []

        for entry in entries:
            if not entry.isdigit():
                continue
            pid = int(entry)
            try:
                with open(f"/proc/{pid}/stat", "r", encoding="utf-8", errors="replace") as f:
                    stat_line = f.read()
            except OSError:
                continue
            rparen = stat_line.rfind(")")
            lparen = stat_line.find("(")
            if lparen < 0 or rparen < 0:
                continue
            comm = sanitize_str(stat_line[lparen + 1 : rparen], 32)
            fields = stat_line[rparen + 2 :].split()
            if len(fields) < 22:
                continue
            try:
                utime = int(fields[11])
                stime = int(fields[12])
                rss_pages = int(fields[21])
            except ValueError:
                continue

            pticks = utime + stime
            curr_ticks[pid] = pticks
            if delta_total > 0 and pid in self._prev_proc_ticks:
                dp = max(0, pticks - self._prev_proc_ticks[pid])
                if dp > 0:
                    # Percentage of total system CPU (0..100%), matching Stats/Activity Monitor
                    pct = (dp / delta_total) * 100.0
                    cpu_rows.append((pct, pid, comm))

            rss_bytes = rss_pages * self._page_size
            if rss_bytes > 0:
                mem_rows.append((rss_bytes, pid, comm))

        self._prev_proc_ticks = curr_ticks
        self._prev_total_ticks = total_cpu_ticks

        cpu_rows.sort(key=lambda x: x[0], reverse=True)
        mem_rows.sort(key=lambda x: x[0], reverse=True)

        top_cpu = [
            {"pid": pid, "name": comm, "cpuPct": round(pct, 1)}
            for pct, pid, comm in cpu_rows[:top_n]
        ]
        top_ram = [
            {
                "pid": pid,
                "name": comm,
                "rssBytes": rss,
                "memPct": round((rss / total_mem_bytes) * 100.0, 1) if total_mem_bytes > 0 else 0.0,
            }
            for rss, pid, comm in mem_rows[:top_n]
        ]
        return top_cpu, top_ram


# ---------------------------------------------------------------------------
# Stateful Collector
# ---------------------------------------------------------------------------


def discover_cpu_temp_path() -> Optional[str]:
    """Locate the single best CPU package temp file once so bar polling skips NVMe hwmon."""
    best_path: Optional[str] = None
    best_prio = 99
    for hdir in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        chip = read_text(f"{hdir}/name").lower()
        is_cpu = chip in ("coretemp", "k10temp", "zenpower", "cpu_thermal", "thinkpad")
        is_acpi = chip == "acpitz"
        if not is_cpu and not is_acpi:
            continue
        try:
            entries = os.listdir(hdir)
        except OSError:
            continue
        for fn in entries:
            m = re.match(r"^temp(\d+)_input$", fn)
            if not m:
                continue
            idx = m.group(1)
            lbl = read_text(f"{hdir}/temp{idx}_label").lower()
            prio = 50
            if is_cpu and ("package" in lbl or "tctl" in lbl or "tdie" in lbl or "cpu" in lbl):
                prio = 0
            elif is_cpu:
                prio = 10
            elif is_acpi:
                prio = 20
            if prio < best_prio:
                best_prio = prio
                best_path = f"{hdir}/{fn}"
    return best_path


class TelemetryCollector:
    def __init__(self) -> None:
        self.cpu_model, self.cpu_cores = read_cpu_model_and_count()
        self.nvml = NvmlReader()
        self.proc_scanner = ProcessScanner()
        self._cpu_temp_path = discover_cpu_temp_path()
        self._cached_cpu_temp: Optional[float] = None
        self._last_cpu_temp_scan: float = 0.0
        self._cached_gpu_temp: Optional[float] = None
        self._last_gpu_temp_scan: float = 0.0

        self._prev_cpu_agg: Optional[Tuple[int, ...]] = None
        self._prev_cpu_cores: List[Tuple[int, ...]] = []
        self._prev_disk: Dict[str, Tuple[int, int, int]] = {}
        self._prev_disk_time: float = 0.0
        self._prev_net: Dict[str, Tuple[int, int]] = {}
        self._prev_net_time: float = 0.0
        self._cached_mounts: List[Dict[str, Any]] = []
        self._last_mount_scan: float = 0.0
        self._mount_lock = threading.Lock()
        self._mount_thread: Optional[threading.Thread] = None
        self._cached_ips: Dict[str, str] = {}
        self._last_ip_scan: float = 0.0
        self._cached_active_nics: List[str] = []
        self._cached_nic_mode: str = ""
        self._last_nic_topo_scan: float = 0.0

    def close(self) -> None:
        self.nvml.close()

    def _refresh_mounts_async(self, now: float, wait_sec: float = 0.0) -> List[Dict[str, Any]]:
        """Run stat/statvfs on a daemon worker thread so a stalled mount never blocks telemetry."""
        t = self._mount_thread
        if t is None or not t.is_alive():
            def worker() -> None:
                vols = read_disk_mounts()
                with self._mount_lock:
                    self._cached_mounts = vols
                    self._last_mount_scan = time.monotonic()

            t = threading.Thread(target=worker, daemon=True)
            self._mount_thread = t
            self._last_mount_scan = now
            t.start()
        if wait_sec > 0.0 and t is not None:
            t.join(timeout=wait_sec)
        with self._mount_lock:
            return list(self._cached_mounts)
    def _read_fast_cpu_temp(self, now: float) -> Optional[float]:
        if not self._cpu_temp_path:
            return None
        if self._last_cpu_temp_scan > 0 and (now - self._last_cpu_temp_scan) < 2.0:
            return self._cached_cpu_temp
        raw = read_int(self._cpu_temp_path)
        if raw is not None:
            val = round(raw / 1000.0, 1)
            if -50.0 <= val <= 200.0:
                self._cached_cpu_temp = val
                self._last_cpu_temp_scan = now
        return self._cached_cpu_temp

    def sample(
        self,
        detail: bool = False,
        network_mode: str = "physical",
        want_cores: bool = False,
        detail_tab: str = "",
        enabled_modules: Optional[Set[str]] = None,
        want_disk_io: bool = False,
        want_gpu_temp: bool = False,
    ) -> Dict[str, Any]:
        now = time.monotonic()
        mods = enabled_modules if enabled_modules else {"cpu", "gpu", "ram", "disk", "net", "sensors"}

        det_all = detail and not detail_tab
        det_cpu = det_all or detail_tab == "cpu"
        det_gpu = det_all or detail_tab == "gpu"
        det_ram = det_all or detail_tab == "ram"
        det_disk = det_all or detail_tab == "disk"
        det_net = det_all or detail_tab == "net"
        det_sens = det_all or detail_tab == "sensors"

        # 1. CPU
        agg: Optional[Tuple[int, ...]] = None
        cpu_b = {"usagePct": 0.0, "userPct": 0.0, "systemPct": 0.0, "iowaitPct": 0.0, "idlePct": 100.0}
        per_core: List[float] = []
        if "cpu" in mods or det_cpu or det_ram:
            agg, cores = parse_proc_stat()
            cpu_b = cpu_delta_breakdown(self._prev_cpu_agg, agg)
            if (det_cpu or want_cores) and cores:
                if len(self._prev_cpu_cores) == len(cores):
                    for prev_c, curr_c in zip(self._prev_cpu_cores, cores):
                        per_core.append(cpu_delta_breakdown(prev_c, curr_c)["usagePct"])
                else:
                    per_core = [0.0] * len(cores)
            self._prev_cpu_agg = agg
            self._prev_cpu_cores = cores

        freq_avg, freq_max = read_cpu_freq_mhz() if det_cpu else (None, None)
        loadavg = read_loadavg() if det_cpu else [0.0, 0.0, 0.0]
        uptime_sec = read_uptime_sec() if det_cpu else 0

        # 2. RAM
        if "ram" in mods or det_ram:
            ram = read_meminfo()
        else:
            ram = {
                "totalBytes": 0, "usedBytes": 0, "availableBytes": 0, "freeBytes": 0,
                "buffersBytes": 0, "cachedBytes": 0, "activeBytes": 0, "usedPct": 0.0,
                "swapTotalBytes": 0, "swapUsedBytes": 0, "swapPct": 0.0,
                "pressure": "normal", "psiAvg10": None,
            }

        # 3. Sensors (fast 1-file CPU temp while closed; full hwmon ONLY on Sensors tab!)
        if det_sens:
            hwmon = read_hwmon_sensors()
            cpu_temp = pick_cpu_temp(hwmon["temps"])
            if cpu_temp is not None:
                self._cached_cpu_temp = cpu_temp
                self._last_cpu_temp_scan = now
        else:
            hwmon = {"temps": [], "fans": [], "powers": [], "voltages": []}
            cpu_temp = self._read_fast_cpu_temp(now) if ("sensors" in mods or det_cpu) else self._cached_cpu_temp

        # 4. GPU (util-only fast path while closed; full telemetry on GPU/Sensors tab)
        do_gpu = ("gpu" in mods) or det_gpu or det_sens or ("sensors" in mods and want_gpu_temp)
        gpus: List[Dict[str, Any]] = []
        if do_gpu:
            full_gpu = det_gpu or det_sens
            query_gtemp = full_gpu or (want_gpu_temp and (self._cached_gpu_temp is None or (now - self._last_gpu_temp_scan) >= 3.0))
            gpus = self.nvml.read_gpus(full_detail=full_gpu, want_temp=query_gtemp)
            if gpus and gpus[0].get("tempC") is not None:
                self._cached_gpu_temp = gpus[0]["tempC"]
                self._last_gpu_temp_scan = now
            elif gpus and self._cached_gpu_temp is not None:
                gpus[0]["tempC"] = self._cached_gpu_temp
            sysfs_gpus = read_sysfs_gpus()
            if not gpus and not sysfs_gpus:
                gpus = read_nvidia_smi_fallback()
            else:
                gpus.extend(sysfs_gpus)

        # Merge NVIDIA GPU temp/power/fan into Sensors list when Sensors detail is open
        all_temps = list(hwmon["temps"])
        all_fans = list(hwmon["fans"])
        all_powers = list(hwmon["powers"])
        if det_sens:
            for g in gpus:
                if g["vendor"] == "NVIDIA":
                    if g.get("tempC") is not None:
                        insert_at = 1 if (all_temps and ("package" in all_temps[0]["label"].lower() or "tctl" in all_temps[0]["label"].lower())) else 0
                        all_temps.insert(
                            insert_at,
                            {
                                "id": f"{g['id']}:temp",
                                "chip": "nvidia",
                                "label": f"{g['name']} Temp",
                                "value": g["tempC"],
                                "max": 83.0,
                                "crit": 93.0,
                                "kind": "temp",
                            },
                        )
                    if g.get("powerW") is not None:
                        all_powers.append(
                            {
                                "id": f"{g['id']}:power",
                                "chip": "nvidia",
                                "label": f"{g['name']} Power",
                                "value": g["powerW"],
                                "kind": "power",
                            }
                        )
                    if g.get("fanPct") is not None:
                        all_fans.append(
                            {
                                "id": f"{g['id']}:fan",
                                "chip": "nvidia",
                                "label": f"{g['name']} Fan",
                                "value": int(round(g["fanPct"])),
                                "unit": "%",
                                "kind": "fan",
                            }
                        )

        primary_gpu = gpus[0] if gpus else None
        gpu_data: Dict[str, Any] = {
            "available": primary_gpu is not None,
            "count": len(gpus),
            "name": primary_gpu["name"] if primary_gpu else "",
            "vendor": primary_gpu["vendor"] if primary_gpu else "",
            "usagePct": primary_gpu["usagePct"] if primary_gpu else 0.0,
            "vramUsedBytes": primary_gpu["vramUsedBytes"] if primary_gpu else 0,
            "vramTotalBytes": primary_gpu["vramTotalBytes"] if primary_gpu else 0,
            "vramPct": primary_gpu["vramPct"] if primary_gpu else 0.0,
            "tempC": primary_gpu["tempC"] if primary_gpu else None,
            "powerW": primary_gpu["powerW"] if primary_gpu else None,
            "powerLimitW": primary_gpu["powerLimitW"] if primary_gpu else None,
            "fanPct": primary_gpu["fanPct"] if primary_gpu else None,
            "clockMhz": primary_gpu["clockMhz"] if primary_gpu else None,
            "gpus": gpus if det_gpu else [],
        }

        # 5. Disk (I/O only when disk speed style or Disk tab; mounts every 10s while closed)
        total_read_rate = 0.0
        total_write_rate = 0.0
        drives: List[Dict[str, Any]] = []
        if ("disk" in mods and want_disk_io) or det_disk:
            disk_raw = read_diskstats_raw()
            dt_disk = now - self._prev_disk_time if self._prev_disk_time > 0 else 0.0
            for dev, (sr, sw, sec_size) in sorted(disk_raw.items()):
                r_rate = 0.0
                w_rate = 0.0
                if dt_disk > 0 and dev in self._prev_disk:
                    psr, psw, _ = self._prev_disk[dev]
                    r_rate = max(0.0, (sr - psr) * sec_size / dt_disk)
                    w_rate = max(0.0, (sw - psw) * sec_size / dt_disk)
                total_read_rate += r_rate
                total_write_rate += w_rate
                if det_disk:
                    model = sanitize_str(read_text(f"/sys/block/{dev}/device/model"), 40)
                    drives.append(
                        {
                            "name": dev,
                            "model": model or dev,
                            "readRate": round(r_rate, 1),
                            "writeRate": round(w_rate, 1),
                        }
                    )
            self._prev_disk = disk_raw
            self._prev_disk_time = now

        refresh_gap = 3.0 if det_disk else 10.0
        if ("disk" in mods or det_disk) and (not self._cached_mounts or (now - self._last_mount_scan >= refresh_gap)):
            wait_s = 0.01 if not self._cached_mounts else 0.0
            mounts_snapshot = self._refresh_mounts_async(now, wait_sec=wait_s)
        else:
            with self._mount_lock:
                mounts_snapshot = list(self._cached_mounts)

        root_vol = mounts_snapshot[0] if mounts_snapshot else None
        disk_data: Dict[str, Any] = {
            "readRate": round(total_read_rate, 1),
            "writeRate": round(total_write_rate, 1),
            "usedPct": root_vol["usedPct"] if root_vol else 0.0,
            "usedBytes": root_vol["usedBytes"] if root_vol else 0,
            "freeBytes": root_vol["freeBytes"] if root_vol else 0,
            "totalBytes": root_vol["totalBytes"] if root_vol else 0,
            "rootMount": root_vol["mount"] if root_vol else "/",
            "volumes": mounts_snapshot if det_disk else [],
            "drives": drives,
        }

        # 6. Network (fast path reads only active NIC rx/tx; full scan on Net tab or every 10s)
        active_names: List[str] = []
        sum_down = 0.0
        sum_up = 0.0
        sum_rx = 0
        sum_tx = 0
        primary_ip = ""
        primary_speed: Optional[int] = None
        primary_signal: Optional[int] = None
        iface_rows: List[Dict[str, Any]] = []

        if "net" in mods or det_net:
            dt_net = now - self._prev_net_time if self._prev_net_time > 0 else 0.0
            need_full_net = det_net or self._cached_nic_mode != network_mode or (now - self._last_nic_topo_scan >= 10.0) or not self._cached_active_nics
            next_prev_net: Dict[str, Tuple[int, int]] = dict(self._prev_net)

            if not need_full_net:
                for name in self._cached_active_nics:
                    rx = read_int(f"/sys/class/net/{name}/statistics/rx_bytes")
                    tx = read_int(f"/sys/class/net/{name}/statistics/tx_bytes")
                    if rx is None or tx is None:
                        need_full_net = True
                        break
                    next_prev_net[name] = (rx, tx)
                    if dt_net > 0 and name in self._prev_net:
                        prx, ptx = self._prev_net[name]
                        sum_down += max(0.0, (rx - prx) / dt_net)
                        sum_up += max(0.0, (tx - ptx) / dt_net)
                    sum_rx += rx
                    sum_tx += tx
                    active_names.append(name)

            if need_full_net:
                active_names = []
                sum_down = 0.0
                sum_up = 0.0
                sum_rx = 0
                sum_tx = 0
                net_raw = read_net_interfaces_raw()
                if det_net or not self._cached_ips or (now - self._last_ip_scan >= 10.0):
                    self._cached_ips = {
                        item["name"]: get_iface_ipv4(item["name"]) for item in net_raw if item["up"]
                    }
                    self._last_ip_scan = now
                next_prev_net = {}
                for item in net_raw:
                    name = item["name"]
                    rx = item["rxBytes"]
                    tx = item["txBytes"]
                    next_prev_net[name] = (rx, tx)
                    rx_rate = 0.0
                    tx_rate = 0.0
                    if dt_net > 0 and name in self._prev_net:
                        prx, ptx = self._prev_net[name]
                        rx_rate = max(0.0, (rx - prx) / dt_net)
                        tx_rate = max(0.0, (tx - ptx) / dt_net)

                    included = item["up"] and (item["physical"] if network_mode != "all" else True)
                    ipv4 = self._cached_ips.get(name, "")
                    if included:
                        active_names.append(name)
                        sum_down += rx_rate
                        sum_up += tx_rate
                        sum_rx += rx
                        sum_tx += tx
                        if not primary_ip and ipv4:
                            primary_ip = ipv4
                        if primary_speed is None and item["speedMbps"] is not None:
                            primary_speed = item["speedMbps"]
                        if primary_signal is None and item["signalDbm"] is not None:
                            primary_signal = item["signalDbm"]

                    if det_net and (item["up"] or item["physical"]):
                        iface_rows.append(
                            {
                                "name": name,
                                "physical": item["physical"],
                                "up": item["up"],
                                "included": included,
                                "ipv4": ipv4,
                                "speedMbps": item["speedMbps"],
                                "isWifi": item["isWifi"],
                                "signalDbm": item["signalDbm"],
                                "downloadRate": round(rx_rate, 1),
                                "uploadRate": round(tx_rate, 1),
                                "totalRxBytes": rx,
                                "totalTxBytes": tx,
                            }
                        )
                self._cached_active_nics = list(active_names)
                self._cached_nic_mode = network_mode
                self._last_nic_topo_scan = now

            self._prev_net = next_prev_net
            self._prev_net_time = now

        net_data: Dict[str, Any] = {
            "iface": "+".join(active_names),
            "mode": network_mode,
            "downloadRate": round(sum_down, 1),
            "uploadRate": round(sum_up, 1),
            "totalRxBytes": sum_rx,
            "totalTxBytes": sum_tx,
            "ipv4": primary_ip,
            "speedMbps": primary_speed,
            "signalDbm": primary_signal,
            "interfaces": iface_rows,
        }

        # 7. Sensors summary
        temp_values = [float(t["value"]) for t in all_temps]
        if not temp_values:
            if cpu_temp is not None:
                temp_values.append(cpu_temp)
            if gpu_data["tempC"] is not None:
                temp_values.append(float(gpu_data["tempC"]))
        max_temp = max(temp_values) if temp_values else None
        primary_temp = cpu_temp if cpu_temp is not None else (
            gpu_data["tempC"] if gpu_data["tempC"] is not None else max_temp
        )
        rpm_fans = [f for f in all_fans if f.get("unit") == "RPM" and f["value"] > 0]
        primary_fan_rpm = rpm_fans[0]["value"] if rpm_fans else None
        total_power_w = (
            round(sum(float(p["value"]) for p in all_powers), 1) if all_powers else None
        )

        sensors_data: Dict[str, Any] = {
            "cpuTempC": cpu_temp,
            "gpuTempC": gpu_data["tempC"],
            "primaryTempC": primary_temp,
            "maxTempC": max_temp,
            "primaryFanRpm": primary_fan_rpm,
            "totalPowerW": total_power_w,
            "tempCount": len(all_temps) if det_sens else (1 if primary_temp is not None else 0),
            "fanCount": len(all_fans),
            "temps": all_temps if det_sens else [],
            "fans": all_fans if det_sens else [],
            "powers": all_powers if det_sens else [],
            "voltages": hwmon["voltages"] if det_sens else [],
        }

        # 8. Top processes (only when CPU or RAM detail tab is open)
        top_cpu: List[Dict[str, Any]] = []
        top_ram: List[Dict[str, Any]] = []
        if (det_cpu or det_ram) and agg:
            total_ticks = sum(agg)
            top_cpu, top_ram = self.proc_scanner.sample(total_ticks, ram["totalBytes"], top_n=5)

        cpu_data: Dict[str, Any] = {
            "model": self.cpu_model,
            "cores": self.cpu_cores,
            "usagePct": cpu_b["usagePct"],
            "userPct": cpu_b["userPct"],
            "systemPct": cpu_b["systemPct"],
            "iowaitPct": cpu_b["iowaitPct"],
            "idlePct": cpu_b["idlePct"],
            "perCore": per_core,
            "freqAvgMhz": freq_avg,
            "freqMaxMhz": freq_max,
            "loadAvg": loadavg,
            "tempC": cpu_temp,
            "uptimeSec": uptime_sec,
            "topProcesses": top_cpu if det_cpu else [],
        }
        ram["topProcesses"] = top_ram if det_ram else []

        return {
            "ts": round(time.time(), 3),
            "cpu": cpu_data,
            "gpu": gpu_data,
            "ram": ram,
            "disk": disk_data,
            "net": net_data,
            "sensors": sensors_data,
        }


def run_streaming(
    initial_interval_ms: int,
    initial_network_mode: str,
    initial_modules: Optional[Set[str]] = None,
) -> None:
    set_pdeathsig()
    collector = TelemetryCollector()
    interval_sec = max(0.5, min(10.0, initial_interval_ms / 1000.0))
    detail = False
    detail_tab = ""
    network_mode = initial_network_mode
    enabled_modules: Set[str] = set(initial_modules) if initial_modules else {"cpu", "gpu", "ram", "disk", "net", "sensors"}
    want_cores = False
    want_disk_io = False
    want_gpu_temp = False
    paused = False
    running = True

    def handle_sig(_signum: int, _frame: Any) -> None:
        nonlocal running
        running = False

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    try:
        collector.sample(
            detail=False,
            network_mode=network_mode,
            want_cores=want_cores,
            enabled_modules=enabled_modules,
            want_disk_io=want_disk_io,
            want_gpu_temp=want_gpu_temp,
        )
        time.sleep(0.15)
        snap = collector.sample(
            detail=detail,
            network_mode=network_mode,
            want_cores=want_cores,
            detail_tab=detail_tab,
            enabled_modules=enabled_modules,
            want_disk_io=want_disk_io,
            want_gpu_temp=want_gpu_temp,
        )
        sys.stdout.write(json.dumps(snap, separators=(",", ":")) + "\n")
        sys.stdout.flush()

        stdin_fd = sys.stdin.fileno()
        watch_stdin = not sys.stdin.isatty()
        buf = ""

        while running:
            deadline = time.monotonic() + interval_sec
            force_now = False
            while running:
                if paused and watch_stdin:
                    timeout: Optional[float] = None
                else:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        break
                    timeout = rem
                if watch_stdin:
                    try:
                        rlist, _, _ = select.select([stdin_fd], [], [], timeout)
                    except (OSError, ValueError):
                        running = False
                        break
                    if rlist:
                        try:
                            chunk = os.read(stdin_fd, 4096)
                        except OSError:
                            running = False
                            break
                        if not chunk:
                            running = False
                            break
                        buf += chunk.decode("utf-8", errors="replace")
                        while "\n" in buf:
                            line, buf = buf.split("\n", 1)
                            line = line.strip()
                            if not line:
                                continue
                            try:
                                cmd = json.loads(line)
                            except json.JSONDecodeError:
                                continue
                            if not isinstance(cmd, dict):
                                continue
                            if "intervalMs" in cmd:
                                try:
                                    interval_sec = max(0.5, min(10.0, float(cmd["intervalMs"]) / 1000.0))
                                except (TypeError, ValueError):
                                    pass
                            if "detailTab" in cmd and isinstance(cmd["detailTab"], str):
                                nt = cmd["detailTab"].strip().lower()
                                if nt != detail_tab and nt not in ("", "settings"):
                                    force_now = True
                                detail_tab = nt
                                detail = nt not in ("", "settings")
                            elif "detail" in cmd:
                                new_detail = bool(cmd["detail"])
                                if new_detail and not detail:
                                    force_now = True
                                detail = new_detail
                                detail_tab = ""
                            if "modules" in cmd and isinstance(cmd["modules"], list):
                                parsed_mods = {str(m).strip().lower() for m in cmd["modules"]} & {"cpu", "gpu", "ram", "disk", "net", "sensors"}
                                if parsed_mods:
                                    enabled_modules = parsed_mods
                            if "networkMode" in cmd and cmd["networkMode"] in ("physical", "all"):
                                if cmd["networkMode"] != network_mode:
                                    network_mode = cmd["networkMode"]
                                    force_now = True
                            if "wantCores" in cmd:
                                new_cores = bool(cmd["wantCores"])
                                if new_cores and not want_cores:
                                    force_now = True
                                want_cores = new_cores
                            if "wantDiskIo" in cmd:
                                want_disk_io = bool(cmd["wantDiskIo"])
                            if "wantGpuTemp" in cmd:
                                want_gpu_temp = bool(cmd["wantGpuTemp"])
                            if "paused" in cmd:
                                new_paused = bool(cmd["paused"])
                                if not new_paused and paused:
                                    force_now = True
                                paused = new_paused
                            if cmd.get("refresh"):
                                force_now = True
                        if force_now and not paused:
                            break
                else:
                    time.sleep(min(timeout or 0.25, 0.25))

            if not running:
                break
            if paused:
                continue
            snap = collector.sample(
                detail=detail,
                network_mode=network_mode,
                want_cores=want_cores,
                detail_tab=detail_tab,
                enabled_modules=enabled_modules,
                want_disk_io=want_disk_io,
                want_gpu_temp=want_gpu_temp,
            )
            try:
                sys.stdout.write(json.dumps(snap, separators=(",", ":")) + "\n")
                sys.stdout.flush()
            except BrokenPipeError:
                break
    finally:
        collector.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Stats for Omarchy telemetry collector")
    parser.add_argument("--once", action="store_true", help="Emit a single detail snapshot and exit")
    parser.add_argument("--interval-ms", type=int, default=1000, help="Polling interval in ms")
    parser.add_argument("--network-mode", choices=("physical", "all"), default="physical")
    parser.add_argument("--modules", default="", help="Comma-separated enabled module ids")
    args = parser.parse_args()

    init_mods: Optional[Set[str]] = None
    if args.modules:
        parsed = {m.strip().lower() for m in args.modules.split(",") if m.strip()}
        valid = parsed & {"cpu", "gpu", "ram", "disk", "net", "sensors"}
        if valid:
            init_mods = valid

    if args.once:
        collector = TelemetryCollector()
        try:
            collector.sample(detail=True, network_mode=args.network_mode, want_cores=True, want_disk_io=True, want_gpu_temp=True)
            time.sleep(0.15)
            collector._refresh_mounts_async(time.monotonic(), wait_sec=0.8)
            snap = collector.sample(detail=True, network_mode=args.network_mode, want_cores=True, want_disk_io=True, want_gpu_temp=True)
            sys.stdout.write(json.dumps(snap, indent=2) + "\n")
            sys.stdout.flush()
        finally:
            collector.close()
        return 0

    run_streaming(args.interval_ms, args.network_mode, init_mods)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
