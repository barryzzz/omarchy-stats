import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "../charts"
import "../Model.js" as Model

Column {
  id: root

  property var snapshot: ({})
  property var history: ({})
  property var config: Model.defaultConfig()
  property var strings: null
  property color foreground: Commons.Color.popups.text
  property string fontFamily: Style.font.family

  readonly property var cpu: (snapshot && snapshot.cpu) || ({})
  readonly property var perCore: Array.isArray(cpu.perCore) ? cpu.perCore : []
  readonly property var topProcesses: Array.isArray(cpu.topProcesses) ? cpu.topProcesses : []
  readonly property var loadAvg: Array.isArray(cpu.loadAvg) ? cpu.loadAvg : [0, 0, 0]
  readonly property string tempUnit: (config && config.tempUnit) || "C"

  function tr(key, fallback) {
    return strings ? strings.t(key) : fallback
  }

  function alertColor(pct) {
    var lvl = Model.alertLevelForPct(pct)
    if (lvl === "critical") return Commons.Color.urgent
    if (lvl === "warning") return Commons.Color.warning
    return Commons.Color.accent
  }

  width: parent ? parent.width : Style.space(320)
  spacing: Style.space(10)

  // Hero header
  Item {
    width: parent.width
    implicitHeight: Math.max(heroLeft.implicitHeight, heroPct.implicitHeight)

    Column {
      id: heroLeft
      anchors.left: parent.left
      anchors.right: heroPct.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: root.cpu.model || root.tr("mod.cpu", "CPU")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
        elide: Text.ElideRight
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: (root.cpu.cores || 0) + " " + root.tr("cpu.threads", "threads")
          + (root.cpu.freqAvgMhz ? " · " + Model.formatFreqMhz(root.cpu.freqAvgMhz) : "")
          + (root.cpu.tempC !== null && root.cpu.tempC !== undefined ? " · " + Model.formatTemp(root.cpu.tempC, root.tempUnit) : "")
        color: root.foreground
        opacity: 0.68
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }

    Text {
      id: heroPct
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: Model.formatPercent(root.cpu.usagePct || 0, 1)
      color: root.alertColor(root.cpu.usagePct || 0)
      font.family: root.fontFamily
      font.pixelSize: Style.font.heading
      font.bold: true
    }
  }

  // Live history area chart (Total + System overlay)
  LineChart {
    width: parent.width
    height: Style.space(74)
    compact: false
    maxValue: 100
    lineColor: root.alertColor(root.cpu.usagePct || 0)
    secondaryColor: Commons.Color.warning
    gridColor: root.foreground
    frameColor: root.foreground
    fontFamily: root.fontFamily
    peakLabel: "100%"
    values: (root.history && root.history.cpu) || []
    secondaryValues: (root.history && root.history.cpuSystem) || []
  }

  // Segmented User / System / IOWait bar
  Column {
    width: parent.width
    spacing: Style.space(5)

    Rectangle {
      width: parent.width
      height: Style.space(6)
      radius: Style.cornerRadius > 0 ? height / 2 : 0
      color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)
      clip: true

      Row {
        anchors.fill: parent
        Rectangle {
          width: Math.round(parent.width * Math.min(1, (root.cpu.userPct || 0) / 100))
          height: parent.height
          color: Commons.Color.accent
        }
        Rectangle {
          width: Math.round(parent.width * Math.min(1, (root.cpu.systemPct || 0) / 100))
          height: parent.height
          color: Commons.Color.warning
        }
        Rectangle {
          width: Math.round(parent.width * Math.min(1, (root.cpu.iowaitPct || 0) / 100))
          height: parent.height
          color: Commons.Color.urgent
        }
      }
    }

    Grid {
      width: parent.width
      columns: 2
      columnSpacing: Style.space(14)
      rowSpacing: Style.space(4)

      MetricRow {
        width: (parent.width - parent.columnSpacing) / 2
        label: root.tr("cpu.user", "User")
        value: Model.formatPercent(root.cpu.userPct || 0, 1)
        foreground: root.foreground
        valueColor: Commons.Color.accent
        fontFamily: root.fontFamily
      }
      MetricRow {
        width: (parent.width - parent.columnSpacing) / 2
        label: root.tr("cpu.system", "System")
        value: Model.formatPercent(root.cpu.systemPct || 0, 1)
        foreground: root.foreground
        valueColor: Commons.Color.warning
        fontFamily: root.fontFamily
      }
      MetricRow {
        width: (parent.width - parent.columnSpacing) / 2
        label: root.tr("cpu.iowait", "IO Wait")
        value: Model.formatPercent(root.cpu.iowaitPct || 0, 1)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
      MetricRow {
        width: (parent.width - parent.columnSpacing) / 2
        label: root.tr("cpu.idle", "Idle")
        value: Model.formatPercent(root.cpu.idlePct || 0, 1)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }

  // Per-core load equalizer
  PanelSeparator { visible: root.perCore.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.perCore.length > 0
    text: root.tr("cpu.cores", "Cores") + " (" + root.perCore.length + ")"
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Row {
    visible: root.perCore.length > 0
    width: parent.width
    height: Style.space(34)
    spacing: root.perCore.length > 16 ? 2 : 3

    Repeater {
      model: root.perCore

      delegate: Rectangle {
        required property real modelData
        required property int index
        readonly property int n: Math.max(1, root.perCore.length)
        readonly property real gap: root.perCore.length > 16 ? 2 : 3
        width: Math.max(3, (parent.width - gap * (n - 1)) / n)
        height: parent.height
        radius: Style.cornerRadius > 0 ? 2 : 0
        color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)
        clip: true

        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: Math.max(1, Math.round(parent.height * Math.max(0, Math.min(100, modelData)) / 100))
          color: root.alertColor(modelData)

          Behavior on height {
            NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic }
          }
        }
      }
    }
  }

  // Load average & Uptime
  PanelSeparator { foreground: root.foreground }

  Column {
    width: parent.width
    spacing: Style.space(4)

    MetricRow {
      label: root.tr("cpu.loadAvg", "Load average")
      value: (root.loadAvg[0] !== undefined ? Number(root.loadAvg[0]).toFixed(2) : "0.00")
        + "  " + (root.loadAvg[1] !== undefined ? Number(root.loadAvg[1]).toFixed(2) : "0.00")
        + "  " + (root.loadAvg[2] !== undefined ? Number(root.loadAvg[2]).toFixed(2) : "0.00")
      foreground: root.foreground
      fontFamily: root.fontFamily
    }

    MetricRow {
      label: root.tr("cpu.uptime", "Uptime")
      value: Model.formatUptime(root.cpu.uptimeSec || 0)
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
  }

  // Top CPU processes
  PanelSeparator { visible: root.topProcesses.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.topProcesses.length > 0
    text: root.tr("common.topProcesses", "Top processes")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.topProcesses.length > 0
    width: parent.width
    spacing: Style.space(4)

    Repeater {
      model: root.topProcesses

      delegate: MetricRow {
        required property var modelData
        label: String(modelData.name || "")
        value: Model.formatPercent(modelData.cpuPct || 0, 1)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }
}
