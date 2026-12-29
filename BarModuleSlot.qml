import QtQuick
import qs.Commons
import qs.Commons as Commons
import "charts"
import "Model.js" as Model

// Individual clickable module slot inside the Omarchy status bar.
// Implements the full Bar.qml clickTarget contract (registerClickTarget,
// triggerPress, heldButtons, tooltipHovered) while lazily instantiating ONLY
// the active chart/style component and formatting tooltips strictly on hover.
Item {
  id: root

  property var bar: null
  property string modId: "cpu"
  property string widgetStyle: "mini"
  property var snapshot: ({})
  property var history: ({})
  property var config: Model.defaultConfig()
  property bool selected: false
  property bool showDownload: true

  // Bar.qml clickTarget contract
  property bool interactive: true
  property bool pressable: true
  property bool concealed: false
  property int heldButtons: Qt.NoButton
  property var registeredBar: null

  signal pressed(int button)

  readonly property bool vertical: bar ? bar.vertical : false
  readonly property int barSize: bar ? bar.barSize : Style.bar.sizeHorizontal
  readonly property string fontFamily: bar && bar.fontFamily ? bar.fontFamily : Style.font.family
  readonly property color baseForeground: bar ? bar.barForeground : Commons.Color.foreground
  readonly property bool tooltipHovered: visible && interactive && !concealed && mouseArea.containsMouse

  readonly property var cpuData: (snapshot && snapshot.cpu) || ({})
  readonly property var gpuData: (snapshot && snapshot.gpu) || ({})
  readonly property var ramData: (snapshot && snapshot.ram) || ({})
  readonly property var diskData: (snapshot && snapshot.disk) || ({})
  readonly property var netData: (snapshot && snapshot.net) || ({})
  readonly property var sensorsData: (snapshot && snapshot.sensors) || ({})

  readonly property string alertLevel: {
    if (!config || !config.colorAlerts) return "normal"
    if (modId === "cpu") return Model.alertLevelForPct(cpuData.usagePct)
    if (modId === "gpu") return Model.alertLevelForPct(gpuData.usagePct)
    if (modId === "ram") return Model.alertLevelForPct(ramData.usedPct)
    if (modId === "disk") return Model.alertLevelForPct(diskData.usedPct)
    if (modId === "sensors") return Model.alertLevelForTemp(sensorsData.primaryTempC)
    return "normal"
  }

  readonly property color accentTint: alertLevel === "critical"
    ? Commons.Color.urgent
    : (alertLevel === "warning" ? Commons.Color.warning : baseForeground)

  readonly property string iconGlyph: Model.MODULE_ICONS[modId] || ""

  readonly property string primaryValueText: {
    var tempUnit = config ? config.tempUnit : "C"
    var useBits = config ? config.networkBits === true : false
    if (modId === "cpu") return Model.formatPercent(cpuData.usagePct || 0)
    if (modId === "gpu") return gpuData.available ? Model.formatPercent(gpuData.usagePct || 0) : "--"
    if (modId === "ram") return Model.formatPercent(ramData.usedPct || 0)
    if (modId === "disk") return Model.formatPercent(diskData.usedPct || 0)
    if (modId === "net") {
      return showDownload
        ? "↓" + Model.formatRateCompact(netData.downloadRate || 0, useBits)
        : "↑" + Model.formatRateCompact(netData.uploadRate || 0, useBits)
    }
    if (modId === "sensors") return Model.formatTempCompact(sensorsData.primaryTempC, tempUnit)
    return "--"
  }

  readonly property string stackTopText: {
    if (!isStackedMode) return ""
    var tempUnit = config ? config.tempUnit : "C"
    var useBits = config ? config.networkBits === true : false
    if (modId === "net") return "↓ " + Model.formatRateCompact(netData.downloadRate || 0, useBits)
    if (modId === "disk") return "R " + Model.formatRateCompact(diskData.readRate || 0, false)
    if (modId === "sensors") {
      return "C " + Model.formatTempCompact(
        sensorsData.cpuTempC !== undefined && sensorsData.cpuTempC !== null ? sensorsData.cpuTempC : sensorsData.primaryTempC,
        tempUnit
      )
    }
    return primaryValueText
  }

  readonly property string stackBottomText: {
    if (!isStackedMode) return ""
    var tempUnit = config ? config.tempUnit : "C"
    var useBits = config ? config.networkBits === true : false
    if (modId === "net") return "↑ " + Model.formatRateCompact(netData.uploadRate || 0, useBits)
    if (modId === "disk") return "W " + Model.formatRateCompact(diskData.writeRate || 0, false)
    if (modId === "sensors") {
      if (sensorsData.gpuTempC !== undefined && sensorsData.gpuTempC !== null)
        return "G " + Model.formatTempCompact(sensorsData.gpuTempC, tempUnit)
      if (sensorsData.primaryFanRpm !== undefined && sensorsData.primaryFanRpm !== null)
        return Math.round(sensorsData.primaryFanRpm) + "rpm"
      if (sensorsData.totalPowerW !== undefined && sensorsData.totalPowerW !== null)
        return Model.formatPowerW(sensorsData.totalPowerW)
      return "MAX " + Model.formatTempCompact(sensorsData.maxTempC, tempUnit)
    }
    return ""
  }

  readonly property bool isStackedMode: !vertical && (
    (modId === "net" && widgetStyle === "speed")
    || (modId === "disk" && widgetStyle === "speed")
    || (modId === "sensors" && widgetStyle === "stack")
  )
  readonly property bool isLineMode: !vertical && (
    ((modId === "cpu" || modId === "gpu" || modId === "ram") && widgetStyle === "line")
    || (modId === "net" && widgetStyle === "chart")
  )
  readonly property bool isBarMode: !vertical && (
    ((modId === "cpu" || modId === "gpu" || modId === "ram" || modId === "disk") && widgetStyle === "bar")
    || (modId === "cpu" && widgetStyle === "cores")
  )
  readonly property bool isMiniTextMode: !vertical && !isStackedMode && !isLineMode && !isBarMode

  // Built on-demand only while hovered (zero idle string/regex churn per tick).
  function buildTooltipText() {
    var tempUnit = config ? config.tempUnit : "C"
    var useBits = config ? config.networkBits === true : false
    var raw = ""
    if (modId === "cpu") {
      raw = "CPU " + Model.formatPercent(cpuData.usagePct || 0, 1)
        + (cpuData.freqAvgMhz ? " · " + Model.formatFreqMhz(cpuData.freqAvgMhz) : "")
        + (cpuData.tempC !== null && cpuData.tempC !== undefined ? " · " + Model.formatTemp(cpuData.tempC, tempUnit) : "")
    } else if (modId === "gpu") {
      raw = (gpuData.name ? gpuData.name + " · " : "GPU ")
        + Model.formatPercent(gpuData.usagePct || 0, 0)
        + (gpuData.vramTotalBytes > 0 ? " · VRAM " + Model.formatBytes(gpuData.vramUsedBytes) + "/" + Model.formatBytes(gpuData.vramTotalBytes) : "")
        + (gpuData.tempC !== null && gpuData.tempC !== undefined ? " · " + Model.formatTemp(gpuData.tempC, tempUnit) : "")
    } else if (modId === "ram") {
      raw = "RAM " + Model.formatBytes(ramData.usedBytes || 0) + " / " + Model.formatBytes(ramData.totalBytes || 0)
        + " (" + Model.formatPercent(ramData.usedPct || 0, 1) + ")"
    } else if (modId === "disk") {
      raw = "Disk " + (diskData.rootMount || "/") + " " + Model.formatPercent(diskData.usedPct || 0, 0)
        + " · R " + Model.formatRate(diskData.readRate || 0, false)
        + " · W " + Model.formatRate(diskData.writeRate || 0, false)
    } else if (modId === "net") {
      raw = (netData.iface ? netData.iface + " · " : "Network · ")
        + "↓ " + Model.formatRate(netData.downloadRate || 0, useBits)
        + "  ↑ " + Model.formatRate(netData.uploadRate || 0, useBits)
    } else if (modId === "sensors") {
      raw = "Sensors · CPU " + Model.formatTemp(sensorsData.cpuTempC, tempUnit)
        + (sensorsData.gpuTempC !== null && sensorsData.gpuTempC !== undefined ? " · GPU " + Model.formatTemp(sensorsData.gpuTempC, tempUnit) : "")
        + (sensorsData.totalPowerW !== null && sensorsData.totalPowerW !== undefined ? " · " + Model.formatPowerW(sensorsData.totalPowerW) : "")
    }
    return Model.sanitizeTooltip(raw)
  }

  onSnapshotChanged: {
    if (mouseArea.containsMouse && root.bar) {
      root.bar.showTooltip(root, root.buildTooltipText())
    }
  }

  function triggerPress(buttonCode) {
    if (root.bar) root.bar.hideTooltip(root)
    root.pressed(buttonCode)
  }

  function syncClickRegistration() {
    if (registeredBar && registeredBar.unregisterClickTarget) registeredBar.unregisterClickTarget(root)
    registeredBar = root.bar
    if (registeredBar && registeredBar.registerClickTarget) registeredBar.registerClickTarget(root)
  }

  onBarChanged: syncClickRegistration()
  onVisibleChanged: if (!visible && root.bar) root.bar.hideTooltip(root)
  Component.onCompleted: syncClickRegistration()
  Component.onDestruction: {
    if (registeredBar && registeredBar.unregisterClickTarget) registeredBar.unregisterClickTarget(root)
  }

  property real pressScale: ((mouseArea.pressedButtons | root.heldButtons) & (Qt.LeftButton | Qt.RightButton | Qt.MiddleButton)) ? 0.92 : 1.0
  Behavior on pressScale {
    NumberAnimation {
      duration: Style.duration(160)
      easing.type: Easing.Bezier
      easing.bezierCurve: Style.easeOut
    }
  }

  readonly property real horizontalPad: Style.space(5)
  implicitWidth: vertical ? barSize : Math.max(Style.space(28), contentBox.implicitWidth + horizontalPad * 2)
  implicitHeight: vertical
    ? Math.max(Style.space(26), (verticalLoader.item ? verticalLoader.item.implicitHeight : Style.space(22)) + Style.space(4))
    : barSize

  Rectangle {
    anchors.fill: parent
    anchors.topMargin: root.vertical ? 1 : Style.space(2)
    anchors.bottomMargin: root.vertical ? 1 : Style.space(2)
    anchors.leftMargin: root.vertical ? Style.space(2) : 1
    anchors.rightMargin: root.vertical ? Style.space(2) : 1
    radius: Style.cornerRadius > 0 ? Math.min(Style.cornerRadius, Style.space(5)) : 0
    color: root.selected
      ? Qt.rgba(root.baseForeground.r, root.baseForeground.g, root.baseForeground.b, 0.16)
      : (mouseArea.containsMouse
        ? Qt.rgba(root.baseForeground.r, root.baseForeground.g, root.baseForeground.b, 0.09)
        : "transparent")
  }

  // Horizontal bar content — only the active style's Loader is instantiated
  Row {
    id: contentBox
    visible: !root.vertical
    anchors.centerIn: parent
    spacing: Style.space(4)
    scale: root.pressScale

    Text {
      visible: root.config && root.config.showLabels !== false && !root.isStackedMode
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.iconGlyph
      color: root.baseForeground
      opacity: 0.78
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      renderType: Text.NativeRendering
    }

    Text {
      visible: root.isMiniTextMode
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.primaryValueText
      color: root.accentTint
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      renderType: Text.NativeRendering
    }

    Loader {
      id: lineLoader
      active: root.isLineMode
      visible: active
      anchors.verticalCenter: parent.verticalCenter
      sourceComponent: Component {
        LineChart {
          compact: true
          width: root.modId === "net" ? Style.space(30) : Style.space(26)
          height: Math.max(12, Math.min(Style.space(14), root.barSize - 10))
          autoScale: root.modId === "net"
          minScale: 4096
          maxValue: 100
          lineColor: root.accentTint
          secondaryColor: Commons.Color.accent
          frameColor: root.baseForeground
          values: {
            if (!root.history) return []
            if (root.modId === "cpu") return root.history.cpu || []
            if (root.modId === "gpu") return root.history.gpu || []
            if (root.modId === "ram") return root.history.ram || []
            if (root.modId === "net") return root.history.netDown || []
            return []
          }
          secondaryValues: {
            if (!root.history) return []
            if (root.modId === "cpu") return root.history.cpuSystem || []
            if (root.modId === "net") return root.history.netUp || []
            return []
          }
        }
      }
    }

    Text {
      visible: root.isLineMode && root.modId !== "net"
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.primaryValueText
      color: root.accentTint
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      renderType: Text.NativeRendering
    }

    Loader {
      id: barLoader
      active: root.isBarMode
      visible: active
      anchors.verticalCenter: parent.verticalCenter
      sourceComponent: Component {
        BarMeter {
          compact: true
          height: Math.max(12, Math.min(Style.space(14), root.barSize - 10))
          fillColor: root.accentTint
          frameColor: root.baseForeground
          values: {
            if (root.modId === "cpu" && root.widgetStyle === "cores") {
              var pc = root.cpuData.perCore
              return (pc && pc.length > 0) ? pc : [root.cpuData.usagePct || 0]
            }
            if (root.modId === "cpu") return [root.cpuData.usagePct || 0]
            if (root.modId === "gpu") return [root.gpuData.usagePct || 0]
            if (root.modId === "ram") return [root.ramData.usedPct || 0]
            if (root.modId === "disk") return [root.diskData.usedPct || 0]
            return [0]
          }
        }
      }
    }

    Text {
      visible: root.isBarMode && !(root.modId === "cpu" && root.widgetStyle === "cores")
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.primaryValueText
      color: root.accentTint
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      renderType: Text.NativeRendering
    }

    Loader {
      id: stackLoader
      active: root.isStackedMode
      visible: active
      anchors.verticalCenter: parent.verticalCenter
      sourceComponent: Component {
        Column {
          spacing: -1

          Text {
            textFormat: Text.PlainText
            text: root.stackTopText
            color: root.accentTint
            font.family: root.fontFamily
            font.pixelSize: Math.max(8, Math.round(Style.font.caption * 0.85))
            lineHeight: 0.95
            renderType: Text.NativeRendering
          }

          Text {
            textFormat: Text.PlainText
            text: root.stackBottomText
            color: root.baseForeground
            opacity: 0.82
            font.family: root.fontFamily
            font.pixelSize: Math.max(8, Math.round(Style.font.caption * 0.85))
            lineHeight: 0.95
            renderType: Text.NativeRendering
          }
        }
      }
    }
  }

  // Vertical bar fallback (only instantiated on vertical bars)
  Loader {
    id: verticalLoader
    active: root.vertical
    visible: active
    anchors.centerIn: parent
    sourceComponent: Component {
      Column {
        spacing: 1
        scale: root.pressScale

        Text {
          anchors.horizontalCenter: parent.horizontalCenter
          textFormat: Text.PlainText
          text: root.iconGlyph
          color: root.baseForeground
          opacity: 0.8
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          renderType: Text.NativeRendering
        }

        Text {
          anchors.horizontalCenter: parent.horizontalCenter
          textFormat: Text.PlainText
          text: {
            if (root.modId === "net") {
              return Model.formatBytesCompact(Math.max(root.netData.downloadRate || 0, root.netData.uploadRate || 0))
            }
            return root.primaryValueText
          }
          color: root.accentTint
          font.family: root.fontFamily
          font.pixelSize: Math.max(8, Style.font.caption - 2)
          renderType: Text.NativeRendering
        }
      }
    }
  }

  MouseArea {
    id: mouseArea
    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
    enabled: root.interactive
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    onEntered: if (root.bar) root.bar.showTooltip(root, root.buildTooltipText())
    onExited: if (root.bar) root.bar.hideTooltip(root)
    onClicked: function(mouse) { root.triggerPress(mouse.button) }
  }
}
