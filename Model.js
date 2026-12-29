// Pure-JS state, configuration, history buffers, formatting, and tooltip safety
// helpers for Stats for Omarchy. Kept free of QML globals so everything can be unit
// tested under Node.js.

var ALL_MODULES = ["cpu", "gpu", "ram", "disk", "net", "sensors"]

var MODULE_STYLES = {
  cpu: ["mini", "line", "bar", "cores"],
  gpu: ["mini", "line", "bar"],
  ram: ["mini", "line", "bar"],
  disk: ["mini", "speed", "bar"],
  net: ["speed", "chart", "compact"],
  sensors: ["mini", "stack"]
}

var MODULE_ICONS = {
  cpu: "",
  gpu: "󰢮",
  ram: "",
  disk: "󰋊",
  net: "󰓢",
  sensors: "󰔏",
  settings: "󰒓",
  fan: "󰈐",
  power: "󰉁",
  refresh: "󰑐"
}

var HISTORY_LEN = 60

function defaultConfig() {
  return {
    modules: ["cpu", "ram", "gpu", "disk", "net", "sensors"],
    intervalMs: 1000,
    tempUnit: "C",
    networkBits: false,
    networkMode: "physical",
    colorAlerts: true,
    showLabels: true,
    styles: {
      cpu: "line",
      gpu: "mini",
      ram: "bar",
      disk: "mini",
      net: "speed",
      sensors: "mini"
    }
  }
}

function isValidModule(id) {
  return ALL_MODULES.indexOf(id) !== -1
}

function normalizeModules(list) {
  if (!Array.isArray(list)) return null
  var out = []
  var seen = {}
  for (var i = 0; i < list.length; i++) {
    var id = String(list[i] || "").trim().toLowerCase()
    if (isValidModule(id) && !seen[id]) {
      seen[id] = true
      out.push(id)
    }
  }
  return out.length > 0 ? out : null
}

function normalizeStyle(modId, value, fallback) {
  var allowed = MODULE_STYLES[modId] || ["mini"]
  var v = String(value || "").trim().toLowerCase()
  return allowed.indexOf(v) !== -1 ? v : fallback
}

function clampIntervalMs(value, fallback) {
  var n = Number(value)
  if (!isFinite(n)) return fallback
  n = Math.round(n / 100) * 100
  return Math.max(500, Math.min(10000, n))
}

function cloneConfig(cfg) {
  var base = defaultConfig()
  var src = cfg || {}
  var styles = {}
  for (var i = 0; i < ALL_MODULES.length; i++) {
    var m = ALL_MODULES[i]
    styles[m] = normalizeStyle(m, src.styles && src.styles[m], base.styles[m])
  }
  return {
    modules: normalizeModules(src.modules) || base.modules.slice(),
    intervalMs: clampIntervalMs(src.intervalMs, base.intervalMs),
    tempUnit: src.tempUnit === "F" ? "F" : "C",
    networkBits: src.networkBits === true,
    networkMode: src.networkMode === "all" ? "all" : "physical",
    colorAlerts: src.colorAlerts !== false,
    showLabels: src.showLabels !== false,
    styles: styles
  }
}

// Merge persisted file config with optional inline shell.json settings.
// Inline shell.json keys take precedence when explicitly provided.
function mergeConfig(fileConfig, shellSettings) {
  var cfg = cloneConfig(fileConfig)
  var s = shellSettings || {}

  if (Array.isArray(s.modules) && s.modules.length > 0) {
    var mods = normalizeModules(s.modules)
    if (mods) cfg.modules = mods
  }
  if (s.intervalMs !== undefined && s.intervalMs !== null) {
    cfg.intervalMs = clampIntervalMs(s.intervalMs, cfg.intervalMs)
  }
  if (s.tempUnit === "C" || s.tempUnit === "F") {
    cfg.tempUnit = s.tempUnit
  }
  if (typeof s.networkBits === "boolean") {
    cfg.networkBits = s.networkBits
  }
  if (s.networkMode === "physical" || s.networkMode === "all") {
    cfg.networkMode = s.networkMode
  }
  if (typeof s.colorAlerts === "boolean") {
    cfg.colorAlerts = s.colorAlerts
  }
  if (typeof s.showLabels === "boolean") {
    cfg.showLabels = s.showLabels
  }
  if (s.styles && typeof s.styles === "object") {
    for (var i = 0; i < ALL_MODULES.length; i++) {
      var m = ALL_MODULES[i]
      if (s.styles[m] !== undefined) {
        cfg.styles[m] = normalizeStyle(m, s.styles[m], cfg.styles[m])
      }
    }
  }
  return cfg
}

function hasShellOverride(shellSettings, key) {
  if (!shellSettings || typeof shellSettings !== "object") return false
  var v = shellSettings[key]
  if (v === undefined || v === null) return false
  if (Array.isArray(v)) return v.length > 0
  return true
}

function nextStyle(modId, current) {
  var list = MODULE_STYLES[modId] || ["mini"]
  var idx = list.indexOf(current)
  return list[(idx + 1) % list.length]
}

function toggleModule(modules, modId) {
  var list = Array.isArray(modules) ? modules.slice() : []
  var idx = list.indexOf(modId)
  if (idx !== -1) {
    // Keep at least one module enabled so the bar widget never disappears.
    if (list.length <= 1) return list
    list.splice(idx, 1)
    return list
  }
  if (isValidModule(modId)) list.push(modId)
  return list
}

function moveModule(modules, modId, delta) {
  var list = Array.isArray(modules) ? modules.slice() : []
  var idx = list.indexOf(modId)
  if (idx === -1) return list
  var target = idx + delta
  if (target < 0 || target >= list.length) return list
  var tmp = list[target]
  list[target] = list[idx]
  list[idx] = tmp
  return list
}

function parseConfigJson(raw) {
  if (!raw || typeof raw !== "string") return defaultConfig()
  try {
    var parsed = JSON.parse(raw)
    return cloneConfig(parsed)
  } catch (e) {
    return defaultConfig()
  }
}

// ---------------------------------------------------------------------------
// History ring buffers
// ---------------------------------------------------------------------------

function createHistoryStore() {
  return {
    cpu: [],
    cpuSystem: [],
    gpu: [],
    gpuVram: [],
    ram: [],
    diskRead: [],
    diskWrite: [],
    netDown: [],
    netUp: [],
    temp: []
  }
}

function pushHistory(arr, value, maxLen) {
  var limit = maxLen || HISTORY_LEN
  var v = Number(value)
  if (!isFinite(v) || v < 0) v = 0
  var next = Array.isArray(arr) ? arr.slice(Math.max(0, arr.length - limit + 1)) : []
  next.push(v)
  return next
}

function updateHistoryStore(store, snap, maxLen, enabledModules) {
  var h = store || createHistoryStore()
  var s = snap || {}
  var all = !Array.isArray(enabledModules) || enabledModules.length === 0
  var hasCpu = all || enabledModules.indexOf("cpu") !== -1
  var hasGpu = all || enabledModules.indexOf("gpu") !== -1
  var hasRam = all || enabledModules.indexOf("ram") !== -1
  var hasDisk = all || enabledModules.indexOf("disk") !== -1
  var hasNet = all || enabledModules.indexOf("net") !== -1
  var hasSens = all || enabledModules.indexOf("sensors") !== -1
  var cpu = s.cpu || {}
  var gpu = s.gpu || {}
  var ram = s.ram || {}
  var disk = s.disk || {}
  var net = s.net || {}
  var sensors = s.sensors || {}
  return {
    cpu: hasCpu ? pushHistory(h.cpu, cpu.usagePct || 0, maxLen) : h.cpu,
    cpuSystem: hasCpu ? pushHistory(h.cpuSystem, cpu.systemPct || 0, maxLen) : h.cpuSystem,
    gpu: hasGpu ? pushHistory(h.gpu, gpu.usagePct || 0, maxLen) : h.gpu,
    gpuVram: hasGpu ? pushHistory(h.gpuVram, gpu.vramPct || 0, maxLen) : h.gpuVram,
    ram: hasRam ? pushHistory(h.ram, ram.usedPct || 0, maxLen) : h.ram,
    diskRead: hasDisk ? pushHistory(h.diskRead, disk.readRate || 0, maxLen) : h.diskRead,
    diskWrite: hasDisk ? pushHistory(h.diskWrite, disk.writeRate || 0, maxLen) : h.diskWrite,
    netDown: hasNet ? pushHistory(h.netDown, net.downloadRate || 0, maxLen) : h.netDown,
    netUp: hasNet ? pushHistory(h.netUp, net.uploadRate || 0, maxLen) : h.netUp,
    temp: hasSens ? pushHistory(h.temp, sensors.primaryTempC || 0, maxLen) : h.temp
  }
}

// ---------------------------------------------------------------------------
// Formatting helpers
// ---------------------------------------------------------------------------

function formatBytes(n) {
  n = Number(n)
  if (!isFinite(n) || n < 0) n = 0
  if (n < 1024) return Math.round(n) + " B"
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + " KB"
  if (n < 1024 * 1024 * 1024) return (n / (1024 * 1024)).toFixed(1) + " MB"
  if (n < 1024 * 1024 * 1024 * 1024) return (n / (1024 * 1024 * 1024)).toFixed(2) + " GB"
  return (n / (1024 * 1024 * 1024 * 1024)).toFixed(2) + " TB"
}

function formatBytesCompact(n) {
  n = Number(n)
  if (!isFinite(n) || n < 0) n = 0
  if (n < 1024) return Math.round(n) + "B"
  if (n < 1024 * 1024) return (n / 1024).toFixed(n < 10 * 1024 ? 1 : 0) + "K"
  if (n < 1024 * 1024 * 1024) return (n / (1024 * 1024)).toFixed(n < 10 * 1024 * 1024 ? 1 : 0) + "M"
  if (n < 1024 * 1024 * 1024 * 1024) return (n / (1024 * 1024 * 1024)).toFixed(1) + "G"
  return (n / (1024 * 1024 * 1024 * 1024)).toFixed(1) + "T"
}

function formatRate(bytesPerSec, useBits) {
  var n = Number(bytesPerSec)
  if (!isFinite(n) || n < 0) n = 0
  if (useBits) {
    var bits = n * 8
    if (bits < 1000) return Math.round(bits) + " b/s"
    if (bits < 1000 * 1000) return (bits / 1000).toFixed(1) + " Kb/s"
    if (bits < 1000 * 1000 * 1000) return (bits / (1000 * 1000)).toFixed(1) + " Mb/s"
    return (bits / (1000 * 1000 * 1000)).toFixed(2) + " Gb/s"
  }
  return formatBytes(n) + "/s"
}

function formatRateCompact(bytesPerSec, useBits) {
  var n = Number(bytesPerSec)
  if (!isFinite(n) || n < 0) n = 0
  if (useBits) {
    var bits = n * 8
    if (bits < 1000) return Math.round(bits) + "b"
    if (bits < 1000 * 1000) return (bits / 1000).toFixed(bits < 10000 ? 1 : 0) + "Kb"
    if (bits < 1000 * 1000 * 1000) return (bits / (1000 * 1000)).toFixed(bits < 10000000 ? 1 : 0) + "Mb"
    return (bits / (1000 * 1000 * 1000)).toFixed(1) + "Gb"
  }
  return formatBytesCompact(n) + "/s"
}

function formatPercent(pct, decimals) {
  var n = Number(pct)
  if (!isFinite(n) || n < 0) n = 0
  if (n > 100) n = 100
  var d = decimals === undefined ? 0 : decimals
  return n.toFixed(d) + "%"
}

function formatTemp(celsius, unit) {
  if (celsius === null || celsius === undefined || !isFinite(Number(celsius))) return "--"
  var c = Number(celsius)
  if (unit === "F") {
    return Math.round(c * 9 / 5 + 32) + "°F"
  }
  return Math.round(c) + "°C"
}

function formatTempCompact(celsius, unit) {
  if (celsius === null || celsius === undefined || !isFinite(Number(celsius))) return "--"
  var c = Number(celsius)
  if (unit === "F") {
    return Math.round(c * 9 / 5 + 32) + "°"
  }
  return Math.round(c) + "°"
}

function formatFreqMhz(mhz) {
  if (mhz === null || mhz === undefined || !isFinite(Number(mhz))) return "--"
  var v = Number(mhz)
  if (v >= 1000) return (v / 1000).toFixed(2) + " GHz"
  return Math.round(v) + " MHz"
}

function formatPowerW(watts) {
  if (watts === null || watts === undefined || !isFinite(Number(watts))) return "--"
  var w = Number(watts)
  return (w >= 100 ? Math.round(w) : w.toFixed(1)) + " W"
}

function formatVoltage(volts) {
  if (volts === null || volts === undefined || !isFinite(Number(volts))) return "--"
  return Number(volts).toFixed(2) + " V"
}

function formatRpm(rpm) {
  if (rpm === null || rpm === undefined || !isFinite(Number(rpm))) return "--"
  return Math.round(Number(rpm)) + " RPM"
}

function formatUptime(seconds) {
  var s = Math.max(0, Math.floor(Number(seconds) || 0))
  var days = Math.floor(s / 86400)
  var hours = Math.floor((s % 86400) / 3600)
  var mins = Math.floor((s % 3600) / 60)
  if (days > 0) return days + "d " + hours + "h " + mins + "m"
  if (hours > 0) return hours + "h " + mins + "m"
  return mins + "m"
}

function alertLevelForPct(pct) {
  var n = Number(pct) || 0
  if (n >= 90) return "critical"
  if (n >= 75) return "warning"
  return "normal"
}

function alertLevelForTemp(celsius) {
  if (celsius === null || celsius === undefined || !isFinite(Number(celsius))) return "normal"
  var c = Number(celsius)
  if (c >= 85) return "critical"
  if (c >= 70) return "warning"
  return "normal"
}

// ---------------------------------------------------------------------------
// Plugin UI Safety: neutralize markup before passing dynamic text to shared
// Omarchy components (such as bar.showTooltip) whose Text format is AutoText.
// ---------------------------------------------------------------------------

function sanitizeText(raw, maxLen) {
  var s = String(raw === undefined || raw === null ? "" : raw)
  // Strip ASCII control characters except space/newline
  s = s.replace(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/g, "")
  if (maxLen && s.length > maxLen) s = s.slice(0, maxLen - 1) + "…"
  return s
}

function sanitizeTooltip(raw, maxLen) {
  var s = sanitizeText(raw, maxLen || 240)
  // Neutralize HTML/Qt RichText delimiters so untrusted device/process/NIC
  // names can never promote an AutoText tooltip sink into rich text.
  s = s.replace(/&/g, "＆").replace(/</g, "‹").replace(/>/g, "›")
  return s
}

// ---------------------------------------------------------------------------
// Demo data for `omarchy agent look plugin --set demoMode=true`
// ---------------------------------------------------------------------------

function createDemoSample() {
  return {
    ts: 1700000000,
    cpu: {
      model: "13th Gen Intel Core i5-13600KF",
      cores: 16,
      usagePct: 34.2,
      userPct: 26.8,
      systemPct: 6.9,
      iowaitPct: 0.5,
      idlePct: 65.8,
      perCore: [42, 31, 58, 22, 67, 45, 29, 18, 35, 24, 51, 19, 28, 33, 14, 21],
      freqAvgMhz: 4250,
      freqMaxMhz: 5100,
      loadAvg: [1.42, 1.18, 0.96],
      tempC: 48.0,
      uptimeSec: 18420,
      topProcesses: [
        { pid: 1421, name: "chromium", cpuPct: 14.2 },
        { pid: 2810, name: "quickshell", cpuPct: 4.8 },
        { pid: 932, name: "Hyprland", cpuPct: 3.1 },
        { pid: 4102, name: "node", cpuPct: 2.4 },
        { pid: 1802, name: "pipewire", cpuPct: 1.1 }
      ]
    },
    gpu: {
      available: true,
      count: 1,
      name: "NVIDIA GeForce RTX 4070 Ti SUPER",
      vendor: "NVIDIA",
      usagePct: 28.0,
      vramUsedBytes: 4294967296,
      vramTotalBytes: 17179869184,
      vramPct: 25.0,
      tempC: 44.0,
      powerW: 48.5,
      powerLimitW: 285.0,
      fanPct: 32.0,
      clockMhz: 2130,
      gpus: [
        {
          id: "nvidia:0",
          name: "NVIDIA GeForce RTX 4070 Ti SUPER",
          vendor: "NVIDIA",
          usagePct: 28.0,
          memUtilPct: 18.0,
          vramUsedBytes: 4294967296,
          vramTotalBytes: 17179869184,
          vramPct: 25.0,
          tempC: 44.0,
          powerW: 48.5,
          powerLimitW: 285.0,
          fanPct: 32.0,
          clockMhz: 2130
        }
      ]
    },
    ram: {
      totalBytes: 34359738368,
      usedBytes: 18253611008,
      availableBytes: 16106127360,
      freeBytes: 6442450944,
      buffersBytes: 1073741824,
      cachedBytes: 8589934592,
      activeBytes: 15032385536,
      usedPct: 53.1,
      swapTotalBytes: 8589934592,
      swapUsedBytes: 268435456,
      swapPct: 3.1,
      pressure: "normal",
      psiAvg10: 0.0,
      topProcesses: [
        { pid: 1421, name: "chromium", rssBytes: 3221225472, memPct: 9.4 },
        { pid: 4102, name: "node", rssBytes: 1610612736, memPct: 4.7 },
        { pid: 2810, name: "quickshell", rssBytes: 419430400, memPct: 1.2 },
        { pid: 932, name: "Hyprland", rssBytes: 314572800, memPct: 0.9 },
        { pid: 3321, name: "ghostty", rssBytes: 209715200, memPct: 0.6 }
      ]
    },
    disk: {
      readRate: 14680064,
      writeRate: 4404019,
      usedPct: 59.0,
      usedBytes: 549547933696,
      freeBytes: 388532436992,
      totalBytes: 940171067392,
      rootMount: "/",
      volumes: [
        { mount: "/", device: "/dev/mapper/omarchy_root", fsType: "btrfs", totalBytes: 940171067392, usedBytes: 549547933696, freeBytes: 388532436992, usedPct: 59.0 }
      ],
      drives: [
        { name: "nvme0n1", model: "ZHITAI TiPlus7100 2TB", readRate: 14680064, writeRate: 4404019 }
      ]
    },
    net: {
      iface: "enp5s0",
      mode: "physical",
      downloadRate: 2516582,
      uploadRate: 389120,
      totalRxBytes: 14820392960,
      totalTxBytes: 2348810240,
      ipv4: "192.168.1.42",
      speedMbps: 2500,
      signalDbm: null,
      interfaces: [
        { name: "enp5s0", physical: true, up: true, included: true, ipv4: "192.168.1.42", speedMbps: 2500, isWifi: false, signalDbm: null, downloadRate: 2516582, uploadRate: 389120, totalRxBytes: 14820392960, totalTxBytes: 2348810240 }
      ]
    },
    sensors: {
      cpuTempC: 48.0,
      gpuTempC: 44.0,
      primaryTempC: 48.0,
      maxTempC: 52.0,
      primaryFanRpm: 1120,
      totalPowerW: 86.2,
      tempCount: 5,
      fanCount: 2,
      temps: [
        { id: "hwmon5:temp1", chip: "coretemp", label: "Package id 0", value: 48.0, max: 80.0, crit: 100.0, kind: "temp" },
        { id: "nvidia:0:temp", chip: "nvidia", label: "RTX 4070 Ti SUPER Temp", value: 44.0, max: 83.0, crit: 93.0, kind: "temp" },
        { id: "hwmon1:temp1", chip: "nvme", label: "NVMe Composite", value: 41.0, max: 89.0, crit: 94.0, kind: "temp" }
      ],
      fans: [
        { id: "hwmon3:fan1", chip: "asus", label: "CPU Fan", value: 1120, unit: "RPM", kind: "fan" },
        { id: "nvidia:0:fan", chip: "nvidia", label: "RTX 4070 Ti SUPER Fan", value: 32, unit: "%", kind: "fan" }
      ],
      powers: [
        { id: "nvidia:0:power", chip: "nvidia", label: "RTX 4070 Ti SUPER Power", value: 48.5, kind: "power" }
      ],
      voltages: []
    }
  }
}

function createDemoHistory() {
  return {
    cpu: [18, 22, 24, 21, 29, 36, 44, 38, 31, 27, 33, 41, 48, 39, 34, 30, 35, 42, 37, 34],
    cpuSystem: [4, 5, 5, 4, 6, 7, 9, 8, 6, 5, 7, 8, 10, 7, 7, 6, 7, 8, 7, 7],
    gpu: [12, 14, 15, 19, 24, 28, 32, 30, 25, 22, 26, 29, 34, 31, 27, 25, 28, 30, 29, 28],
    gpuVram: [22, 22, 23, 23, 24, 24, 24, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25],
    ram: [49, 49, 50, 50, 51, 51, 52, 52, 52, 52, 53, 53, 53, 53, 53, 53, 53, 53, 53, 53],
    diskRead: [2e6, 5e6, 8e6, 12e6, 4e6, 1e6, 16e6, 22e6, 14e6, 9e6, 6e6, 11e6, 18e6, 15e6, 14e6],
    diskWrite: [1e6, 2e6, 1.5e6, 3e6, 6e6, 2e6, 4e6, 5e6, 3e6, 2e6, 4e6, 5e6, 4e6, 3.5e6, 4.4e6],
    netDown: [4e5, 8e5, 1.2e6, 2.8e6, 3.4e6, 2.1e6, 1.5e6, 1.9e6, 2.4e6, 3.1e6, 2.7e6, 2.2e6, 2.5e6],
    netUp: [1e5, 1.8e5, 2.2e5, 4.1e5, 3.2e5, 2.8e5, 1.9e5, 2.5e5, 3.6e5, 4.2e5, 3.8e5, 3.5e5, 3.9e5],
    temp: [42, 43, 44, 44, 45, 46, 48, 49, 47, 46, 47, 48, 50, 49, 48, 47, 48, 49, 48, 48]
  }
}

if (typeof module !== "undefined") {
  module.exports = {
    ALL_MODULES: ALL_MODULES,
    MODULE_STYLES: MODULE_STYLES,
    MODULE_ICONS: MODULE_ICONS,
    HISTORY_LEN: HISTORY_LEN,
    defaultConfig: defaultConfig,
    isValidModule: isValidModule,
    normalizeModules: normalizeModules,
    normalizeStyle: normalizeStyle,
    clampIntervalMs: clampIntervalMs,
    cloneConfig: cloneConfig,
    mergeConfig: mergeConfig,
    hasShellOverride: hasShellOverride,
    nextStyle: nextStyle,
    toggleModule: toggleModule,
    moveModule: moveModule,
    parseConfigJson: parseConfigJson,
    createHistoryStore: createHistoryStore,
    pushHistory: pushHistory,
    updateHistoryStore: updateHistoryStore,
    formatBytes: formatBytes,
    formatBytesCompact: formatBytesCompact,
    formatRate: formatRate,
    formatRateCompact: formatRateCompact,
    formatPercent: formatPercent,
    formatTemp: formatTemp,
    formatTempCompact: formatTempCompact,
    formatFreqMhz: formatFreqMhz,
    formatPowerW: formatPowerW,
    formatVoltage: formatVoltage,
    formatRpm: formatRpm,
    formatUptime: formatUptime,
    alertLevelForPct: alertLevelForPct,
    alertLevelForTemp: alertLevelForTemp,
    sanitizeText: sanitizeText,
    sanitizeTooltip: sanitizeTooltip,
    createDemoSample: createDemoSample,
    createDemoHistory: createDemoHistory
  }
}
