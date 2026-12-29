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

  readonly property var disk: (snapshot && snapshot.disk) || ({})
  readonly property var volumes: Array.isArray(disk.volumes) ? disk.volumes : []
  readonly property var drives: Array.isArray(disk.drives) ? disk.drives : []

  function tr(key, fallback) {
    return strings ? strings.t(key) : fallback
  }

  function alertColor(pct) {
    var lvl = Model.alertLevelForPct(pct)
    if (lvl === "critical") return Commons.Color.urgent
    if (lvl === "warning") return Commons.Color.warning
    return Commons.Color.accent
  }

  readonly property real chartPeak: {
    var peak = 1024 * 64
    var r = (history && history.diskRead) || []
    var w = (history && history.diskWrite) || []
    var i
    for (i = 0; i < r.length; i++) if (r[i] > peak) peak = r[i]
    for (i = 0; i < w.length; i++) if (w[i] > peak) peak = w[i]
    return peak
  }

  width: parent ? parent.width : Style.space(320)
  spacing: Style.space(10)

  // Hero header
  Item {
    width: parent.width
    implicitHeight: Math.max(heroLeft.implicitHeight, heroRight.implicitHeight)

    Column {
      id: heroLeft
      anchors.left: parent.left
      anchors.right: heroRight.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: root.tr("mod.disk", "Disk")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: Model.formatBytes(root.disk.freeBytes || 0) + " " + root.tr("disk.free", "free")
          + " / " + Model.formatBytes(root.disk.totalBytes || 0)
        color: root.foreground
        opacity: 0.68
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }

    Column {
      id: heroRight
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: 2

      Text {
        anchors.right: parent.right
        textFormat: Text.PlainText
        text: "R  " + Model.formatRate(root.disk.readRate || 0, false)
        color: Commons.Color.accent
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
      }

      Text {
        anchors.right: parent.right
        textFormat: Text.PlainText
        text: "W  " + Model.formatRate(root.disk.writeRate || 0, false)
        color: Commons.Color.warning
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
      }
    }
  }

  // Dual Read/Write throughput history chart
  LineChart {
    width: parent.width
    height: Style.space(72)
    compact: false
    autoScale: true
    minScale: 1024 * 64
    lineColor: Commons.Color.accent
    secondaryColor: Commons.Color.warning
    gridColor: root.foreground
    frameColor: root.foreground
    fontFamily: root.fontFamily
    peakLabel: Model.formatRateCompact(root.chartPeak, false)
    values: (root.history && root.history.diskRead) || []
    secondaryValues: (root.history && root.history.diskWrite) || []
  }

  // Mounted volumes
  PanelSeparator { visible: root.volumes.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.volumes.length > 0
    text: root.tr("disk.volumes", "Volumes")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.volumes.length > 0
    width: parent.width
    spacing: Style.space(8)

    Repeater {
      model: root.volumes

      delegate: ProgressBarRow {
        required property var modelData
        label: String(modelData.mount || "/")
        value: Model.formatPercent(modelData.usedPct || 0, 0)
        sublabel: Model.formatBytes(modelData.usedBytes || 0) + " / " + Model.formatBytes(modelData.totalBytes || 0)
          + " · " + Model.formatBytes(modelData.freeBytes || 0) + " " + root.tr("disk.free", "free")
          + (modelData.fsType ? " (" + modelData.fsType + ")" : "")
        fraction: (modelData.usedPct || 0) / 100
        foreground: root.foreground
        fillColor: root.alertColor(modelData.usedPct || 0)
        fontFamily: root.fontFamily
      }
    }
  }

  // Physical drives I/O
  PanelSeparator { visible: root.drives.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.drives.length > 0
    text: root.tr("disk.drives", "Physical drives")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.drives.length > 0
    width: parent.width
    spacing: Style.space(5)

    Repeater {
      model: root.drives

      delegate: MetricRow {
        required property var modelData
        label: String(modelData.model || modelData.name || "")
        sublabel: String(modelData.name || "")
        value: "R " + Model.formatRateCompact(modelData.readRate || 0, false)
          + "  W " + Model.formatRateCompact(modelData.writeRate || 0, false)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }
}
