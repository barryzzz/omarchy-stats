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

  readonly property var ram: (snapshot && snapshot.ram) || ({})
  readonly property var topProcesses: Array.isArray(ram.topProcesses) ? ram.topProcesses : []
  readonly property real totalBytes: Math.max(1, ram.totalBytes || 1)

  function tr(key, fallback) {
    return strings ? strings.t(key) : fallback
  }

  function pressureColor() {
    if (ram.pressure === "critical") return Commons.Color.urgent
    if (ram.pressure === "warning") return Commons.Color.warning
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
        text: root.tr("mod.ram", "Memory")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: Model.formatBytes(root.ram.usedBytes || 0) + " / " + Model.formatBytes(root.ram.totalBytes || 0)
          + " · " + root.tr("ram.pressure." + (root.ram.pressure || "normal"), root.ram.pressure || "normal")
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
      text: Model.formatPercent(root.ram.usedPct || 0, 1)
      color: root.pressureColor()
      font.family: root.fontFamily
      font.pixelSize: Style.font.heading
      font.bold: true
    }
  }

  // History chart
  LineChart {
    width: parent.width
    height: Style.space(72)
    compact: false
    maxValue: 100
    lineColor: root.pressureColor()
    gridColor: root.foreground
    frameColor: root.foreground
    fontFamily: root.fontFamily
    peakLabel: "100%"
    values: (root.history && root.history.ram) || []
  }

  // Segmented bar (Used / Cached / Buffers / Free)
  Rectangle {
    width: parent.width
    height: Style.space(6)
    radius: Style.cornerRadius > 0 ? height / 2 : 0
    color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)
    clip: true

    Row {
      anchors.fill: parent
      Rectangle {
        width: Math.round(parent.width * Math.min(1, (root.ram.usedBytes || 0) / root.totalBytes))
        height: parent.height
        color: root.pressureColor()
      }
      Rectangle {
        width: Math.round(parent.width * Math.min(1, (root.ram.cachedBytes || 0) / root.totalBytes))
        height: parent.height
        color: Qt.rgba(Commons.Color.warning.r, Commons.Color.warning.g, Commons.Color.warning.b, 0.7)
      }
      Rectangle {
        width: Math.round(parent.width * Math.min(1, (root.ram.buffersBytes || 0) / root.totalBytes))
        height: parent.height
        color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.35)
      }
    }
  }

  // Breakdown grid
  Grid {
    width: parent.width
    columns: 2
    columnSpacing: Style.space(14)
    rowSpacing: Style.space(4)

    MetricRow {
      width: (parent.width - parent.columnSpacing) / 2
      label: root.tr("ram.used", "Used")
      value: Model.formatBytes(root.ram.usedBytes || 0)
      foreground: root.foreground
      valueColor: root.pressureColor()
      fontFamily: root.fontFamily
    }
    MetricRow {
      width: (parent.width - parent.columnSpacing) / 2
      label: root.tr("ram.available", "Available")
      value: Model.formatBytes(root.ram.availableBytes || 0)
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
    MetricRow {
      width: (parent.width - parent.columnSpacing) / 2
      label: root.tr("ram.cached", "Cached")
      value: Model.formatBytes(root.ram.cachedBytes || 0)
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
    MetricRow {
      width: (parent.width - parent.columnSpacing) / 2
      label: root.tr("ram.buffers", "Buffers")
      value: Model.formatBytes(root.ram.buffersBytes || 0)
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
  }

  // Swap meter
  ProgressBarRow {
    visible: (root.ram.swapTotalBytes || 0) > 0
    label: root.tr("ram.swap", "Swap")
    value: Model.formatBytes(root.ram.swapUsedBytes || 0) + " / " + Model.formatBytes(root.ram.swapTotalBytes || 0)
    fraction: (root.ram.swapPct || 0) / 100
    foreground: root.foreground
    fillColor: Commons.Color.warning
    fontFamily: root.fontFamily
  }

  // Top RAM processes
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
        value: Model.formatBytes(modelData.rssBytes || 0)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }
}
