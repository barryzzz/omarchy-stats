import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Stats for Omarchy — macOS exelban/stats-inspired system monitor bar widget.
// Renders enabled hardware modules side-by-side in the bar, powered by a native
// C telemetry collector (auto-compiled with collector.py fallback), GPU-batched
// charts, active-tab detail filtering, and zero-CPU idle pause.
BarWidget {
  id: root
  moduleName: "io.github.barryzzz.stats"

  // Preview helper for `omarchy agent look plugin --set demoMode=true`
  property bool demoMode: false

  // Persistent config (~/.config/omarchy/stats.json) merged with shell.json settings
  readonly property string homeDir: Quickshell.env("HOME") || ""
  readonly property string configPath: homeDir ? (homeDir + "/.config/omarchy/stats.json") : ""
  property var fileConfig: Model.defaultConfig()
  property bool configLoaded: false
  readonly property var effectiveConfig: Model.mergeConfig(fileConfig, root.settings)

  // Live telemetry state + 60-sample history ring buffers
  property var snapshot: demoMode ? Model.createDemoSample() : ({})
  property var history: demoMode ? Model.createDemoHistory() : Model.createHistoryStore()
  property bool hasSample: demoMode
  property bool saveRetriedAfterMkdir: false
  property double lastSampleTimeMs: 0

  // Active panel tab ("cpu"|"gpu"|"ram"|"disk"|"net"|"sensors"|"settings")
  property string activeTab: "cpu"
  // Permanent anchor for KeyboardPanel so toggling/reordering modules (which
  // rebuilds Repeater delegates) can never destroy the popup's anchorItem and
  // reset cardOrigin to the left edge of the screen.
  readonly property Item panelAnchor: modulesContainer
  property bool panelRequested: false
  property bool pendingOpen: false

  // Alternation flag for compact network mode
  property bool showDownload: true

  // Multi-monitor coordination: only the primary instance runs the collector
  // and pushes snapshots to peer instances on other monitors.
  readonly property bool isPrimary: {
    if (!bar || typeof bar.moduleWidgets !== "function") return true
    var peers = bar.moduleWidgets(moduleName)
    return !peers || peers.length === 0 || peers[0] === root
  }

  readonly property var visibleModules: {
    var list = (effectiveConfig && effectiveConfig.modules) ? effectiveConfig.modules : Model.defaultConfig().modules
    var out = []
    for (var i = 0; i < list.length; i++) {
      var m = list[i]
      if (m === "gpu" && root.hasSample && root.snapshot && root.snapshot.gpu && root.snapshot.gpu.available === false) {
        continue
      }
      out.push(m)
    }
    return out.length > 0 ? out : ["cpu"]
  }

  readonly property bool wantCoresInBar: {
    var styles = effectiveConfig && effectiveConfig.styles ? effectiveConfig.styles : ({})
    return visibleModules.indexOf("cpu") !== -1 && styles.cpu === "cores"
  }

  readonly property bool wantDiskIoInBar: {
    var styles = effectiveConfig && effectiveConfig.styles ? effectiveConfig.styles : ({})
    return visibleModules.indexOf("disk") !== -1 && styles.disk === "speed"
  }

  readonly property bool wantGpuTempInBar: {
    var styles = effectiveConfig && effectiveConfig.styles ? effectiveConfig.styles : ({})
    return visibleModules.indexOf("sensors") !== -1 && styles.sensors === "stack"
  }

  // Pause background polling whenever the bar is hidden, covered by a
  // fullscreen app, or the session is locked (and no popup panel is open).
  readonly property bool surfaceInactive: !opened && !!bar && (
    bar.barHidden === true || bar.sessionLocked === true || underFullscreen === true
  )

  // Panel lifecycle contract expected by Bar.qml findPanelWidget & summon/hide
  readonly property bool opened: panelLoader.item ? panelLoader.item.opened === true : false
  readonly property bool popoutSwitchClosing: panelLoader.item ? panelLoader.item.popoutSwitchClosing === true : false

  function open() {
    if (!activeTab || (activeTab !== "settings" && visibleModules.indexOf(activeTab) === -1)) {
      activeTab = visibleModules.length > 0 ? visibleModules[0] : "cpu"
    }
    if (!panelLoader.item) {
      panelRequested = true
      pendingOpen = true
      return
    }
    injectPanel()
    panelLoader.item.open()
  }

  function close() {
    pendingOpen = false
    if (panelLoader.item) panelLoader.item.close()
  }

  function toggle() {
    if (opened) close()
    else open()
  }

  function closeForPopoutSwitch() {
    pendingOpen = false
    if (panelLoader.item) panelLoader.item.closeForPopoutSwitch()
  }

  function openModule(modId) {
    if (opened && activeTab === modId) {
      close()
      return
    }
    activeTab = modId
    if (!panelLoader.item) {
      panelRequested = true
      pendingOpen = true
      return
    }
    injectPanel()
    if (!opened) panelLoader.item.open()
    notifyPrimaryControl(true)
  }

  function openSettings() {
    if (opened && activeTab === "settings") {
      close()
      return
    }
    activeTab = "settings"
    if (!panelLoader.item) {
      panelRequested = true
      pendingOpen = true
      return
    }
    injectPanel()
    if (!opened) panelLoader.item.open()
  }

  function injectPanel() {
    if (!panelLoader.item) return
    panelLoader.item.bar = root.bar
    panelLoader.item.anchorItem = root.panelAnchor
    panelLoader.item.hostWidget = root
  }

  function updateUserConfig(nextCfg) {
    var cleaned = Model.cloneConfig(nextCfg)
    fileConfig = cleaned
    saveConfig(cleaned)
    syncPeersConfig(cleaned)
    notifyPrimaryControl(false)
  }

  function cycleModuleStyle(modId) {
    var cfg = Model.cloneConfig(fileConfig)
    var current = cfg.styles[modId]
    cfg.styles[modId] = Model.nextStyle(modId, current)
    updateUserConfig(cfg)
  }

  function setModuleStyle(modId, styleName) {
    var cfg = Model.cloneConfig(fileConfig)
    cfg.styles[modId] = Model.normalizeStyle(modId, styleName, cfg.styles[modId])
    updateUserConfig(cfg)
  }

  function toggleModuleEnabled(modId) {
    var cfg = Model.cloneConfig(fileConfig)
    cfg.modules = Model.toggleModule(cfg.modules, modId)
    updateUserConfig(cfg)
  }

  function moveModuleOrder(modId, delta) {
    var cfg = Model.cloneConfig(fileConfig)
    cfg.modules = Model.moveModule(cfg.modules, modId, delta)
    updateUserConfig(cfg)
  }

  function setOption(key, value) {
    var cfg = Model.cloneConfig(fileConfig)
    cfg[key] = value
    updateUserConfig(cfg)
  }

  function resetConfigDefaults() {
    updateUserConfig(Model.defaultConfig())
  }

  function requestRefresh() {
    notifyPrimaryControl(true)
  }

  function saveConfig(cfg) {
    if (!configPath || demoMode) return
    saveRetriedAfterMkdir = false
    configFile.setText(JSON.stringify(cfg, null, 2) + "\n")
  }

  function syncPeersConfig(cfg) {
    if (!bar || typeof bar.moduleWidgets !== "function") return
    var peers = bar.moduleWidgets(moduleName)
    for (var i = 0; i < peers.length; i++) {
      if (peers[i] && peers[i] !== root && "fileConfig" in peers[i]) {
        peers[i].fileConfig = cfg
      }
    }
  }

  function applySnapshot(snap) {
    if (!snap || typeof snap !== "object") return
    snapshot = snap
    history = Model.updateHistoryStore(history, snap, Model.HISTORY_LEN, effectiveConfig.modules)
    hasSample = true
  }

  function handleCollectorLine(line) {
    var txt = String(line || "").trim()
    if (!txt) return
    var parsed
    try {
      parsed = JSON.parse(txt)
    } catch (e) {
      return
    }
    lastSampleTimeMs = Date.now()
    applySnapshot(parsed)
    if (bar && typeof bar.moduleWidgets === "function") {
      var peers = bar.moduleWidgets(moduleName)
      for (var i = 0; i < peers.length; i++) {
        if (peers[i] && peers[i] !== root && typeof peers[i].applySnapshot === "function") {
          peers[i].applySnapshot(parsed)
        }
      }
    }
  }

  function activeDetailTab() {
    if (opened) return activeTab || "cpu"
    if (bar && typeof bar.moduleWidgets === "function") {
      var peers = bar.moduleWidgets(moduleName)
      for (var i = 0; i < peers.length; i++) {
        if (peers[i] && peers[i].opened) return peers[i].activeTab || "cpu"
      }
    }
    return ""
  }

  function allSurfacesInactive() {
    if (!surfaceInactive) return false
    if (bar && typeof bar.moduleWidgets === "function") {
      var peers = bar.moduleWidgets(moduleName)
      for (var i = 0; i < peers.length; i++) {
        if (peers[i] && peers[i].surfaceInactive === false) return false
      }
    }
    return true
  }

  function notifyPrimaryControl(forceRefresh) {
    if (isPrimary) {
      sendCollectorControl(forceRefresh)
    } else if (bar && typeof bar.moduleWidgets === "function") {
      var peers = bar.moduleWidgets(moduleName)
      if (peers && peers.length > 0 && peers[0] && typeof peers[0].sendCollectorControl === "function") {
        peers[0].sendCollectorControl(forceRefresh)
      }
    }
  }

  function sendCollectorControl(forceRefresh) {
    if (!isPrimary || demoMode || !collectorProc.running) return
    var tab = activeDetailTab()
    var payload = {
      intervalMs: effectiveConfig.intervalMs,
      detailTab: tab,
      modules: effectiveConfig.modules,
      networkMode: effectiveConfig.networkMode,
      wantCores: wantCoresInBar,
      wantDiskIo: wantDiskIoInBar,
      wantGpuTemp: wantGpuTempInBar,
      paused: allSurfacesInactive(),
      refresh: forceRefresh === true
    }
    collectorProc.write(JSON.stringify(payload) + "\n")
  }

  readonly property string launcherPath: String(Qt.resolvedUrl("run-collector.sh")).replace("file://", "")

  implicitWidth: root.vertical ? root.barSize : Math.max(Style.space(48), modulesContainer.implicitWidth)
  implicitHeight: root.vertical ? Math.max(Style.space(32), modulesContainer.implicitHeight) : root.barSize

  onBarChanged: injectPanel()
  onOpenedChanged: notifyPrimaryControl(opened)
  onActiveTabChanged: if (opened) notifyPrimaryControl(activeTab !== "settings")
  onSurfaceInactiveChanged: {
    if (!surfaceInactive) lastSampleTimeMs = Date.now()
    notifyPrimaryControl(!surfaceInactive)
  }
  onDemoModeChanged: {
    if (demoMode) {
      snapshot = Model.createDemoSample()
      history = Model.createDemoHistory()
      hasSample = true
    }
  }
  onEffectiveConfigChanged: notifyPrimaryControl(false)

  // Persistent config file (~/.config/omarchy/stats.json)
  FileView {
    id: configFile
    path: root.configPath
    atomicWrites: true
    printErrors: false
    onLoaded: {
      root.fileConfig = Model.parseConfigJson(text())
      root.configLoaded = true
    }
    onLoadFailed: {
      root.configLoaded = true
    }
    onSaved: {
      root.saveRetriedAfterMkdir = false
    }
    onSaveFailed: {
      // Retry at most once per explicit save after creating the config folder;
      // avoids an unbounded helper spawn loop on read-only or invalid paths.
      if (!root.saveRetriedAfterMkdir && root.homeDir && !mkdirProc.running) {
        root.saveRetriedAfterMkdir = true
        mkdirProc.running = true
      }
    }
  }

  Process {
    id: mkdirProc
    command: ["mkdir", "-p", root.homeDir + "/.config/omarchy"]
    onExited: function(exitCode, exitStatus) {
      if (exitCode === 0 && root.configPath) {
        configFile.setText(JSON.stringify(root.fileConfig, null, 2) + "\n")
      }
    }
  }

  // Streaming telemetry collector (execs cached native C binary, fallback collector.py)
  Process {
    id: collectorProc
    running: root.isPrimary && !root.demoMode && (root.configLoaded || !root.configPath)
    stdinEnabled: true
    command: [
      "bash",
      root.launcherPath,
      "--interval-ms",
      String(root.effectiveConfig.intervalMs),
      "--network-mode",
      String(root.effectiveConfig.networkMode),
      "--modules",
      (root.effectiveConfig.modules || []).join(",")
    ]
    stdout: SplitParser {
      onRead: function(line) { root.handleCollectorLine(line) }
    }
    onRunningChanged: {
      if (running) {
        root.lastSampleTimeMs = Date.now()
        Qt.callLater(function() { root.sendCollectorControl(false) })
      } else if (root.isPrimary && !root.demoMode) {
        restartTimer.restart()
      }
    }
  }

  // Watchdog: restart a stalled collector even if it has not exited (e.g. hung driver/sysfs)
  Timer {
    id: watchdogTimer
    interval: 4000
    repeat: true
    running: root.isPrimary && !root.demoMode && collectorProc.running && !root.allSurfacesInactive()
    onTriggered: {
      var stallLimitMs = Math.max(8000, root.effectiveConfig.intervalMs * 4)
      if (root.lastSampleTimeMs > 0 && (Date.now() - root.lastSampleTimeMs) > stallLimitMs) {
        root.lastSampleTimeMs = Date.now()
        collectorProc.running = false
      }
    }
  }

  Timer {
    id: restartTimer
    interval: 3000
    repeat: false
    onTriggered: {
      if (root.isPrimary && !root.demoMode && !collectorProc.running) {
        collectorProc.running = true
      }
    }
  }

  Timer {
    id: alternateTimer
    interval: 2000
    repeat: true
    running: !root.surfaceInactive
      && root.visibleModules.indexOf("net") !== -1
      && root.effectiveConfig.styles.net === "compact"
    onTriggered: root.showDownload = !root.showDownload
  }

  // Lazy-loaded detail panel
  Loader {
    id: panelLoader
    active: root.panelRequested
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      if (root.pendingOpen) {
        root.pendingOpen = false
        Qt.callLater(function() {
          root.injectPanel()
          if (panelLoader.item) panelLoader.item.open()
        })
      }
    }
  }

  Item {
    id: modulesContainer
    anchors.centerIn: parent
    implicitWidth: root.vertical ? verticalFlow.implicitWidth : horizontalFlow.implicitWidth
    implicitHeight: root.vertical ? verticalFlow.implicitHeight : horizontalFlow.implicitHeight
    width: implicitWidth
    height: implicitHeight

    Row {
      id: horizontalFlow
      visible: !root.vertical
      spacing: Style.space(2)

      Repeater {
        model: root.vertical ? [] : root.visibleModules

        delegate: BarModuleSlot {
          id: hSlot
          required property string modelData
          bar: root.bar
          modId: modelData
          widgetStyle: (root.effectiveConfig && root.effectiveConfig.styles && root.effectiveConfig.styles[modelData]) || "mini"
          snapshot: root.snapshot
          history: root.history
          config: root.effectiveConfig
          selected: root.opened && root.activeTab === modelData
          showDownload: root.showDownload
          onPressed: function(buttonCode) {
            if (buttonCode === Qt.RightButton) {
              root.cycleModuleStyle(modelData)
            } else if (buttonCode === Qt.MiddleButton) {
              root.openSettings()
            } else if (buttonCode === Qt.LeftButton) {
              root.openModule(modelData)
            }
          }
        }
      }
    }

    Column {
      id: verticalFlow
      visible: root.vertical
      spacing: Style.space(2)

      Repeater {
        model: root.vertical ? root.visibleModules : []

        delegate: BarModuleSlot {
          id: vSlot
          required property string modelData
          bar: root.bar
          modId: modelData
          widgetStyle: (root.effectiveConfig && root.effectiveConfig.styles && root.effectiveConfig.styles[modelData]) || "mini"
          snapshot: root.snapshot
          history: root.history
          config: root.effectiveConfig
          selected: root.opened && root.activeTab === modelData
          showDownload: root.showDownload
          onPressed: function(buttonCode) {
            if (buttonCode === Qt.RightButton) {
              root.cycleModuleStyle(modelData)
            } else if (buttonCode === Qt.MiddleButton) {
              root.openSettings()
            } else if (buttonCode === Qt.LeftButton) {
              root.openModule(modelData)
            }
          }
        }
      }
    }
  }
}
