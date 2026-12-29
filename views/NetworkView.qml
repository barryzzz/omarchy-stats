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

  signal toggleNetworkMode(string mode)

  readonly property var net: (snapshot && snapshot.net) || ({})
  readonly property var interfaces: Array.isArray(net.interfaces) ? net.interfaces : []
  readonly property bool useBits: config ? config.networkBits === true : false
  readonly property string netMode: (config && config.networkMode) || "physical"

  function tr(key, fallback) {
    return strings ? strings.t(key) : fallback
  }

  readonly property real chartPeak: {
    var peak = 1024 * 16
    var d = (history && history.netDown) || []
    var u = (history && history.netUp) || []
    var i
    for (i = 0; i < d.length; i++) if (d[i] > peak) peak = d[i]
    for (i = 0; i < u.length; i++) if (u[i] > peak) peak = u[i]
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
        text: root.net.iface || root.tr("mod.net", "Network")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
        elide: Text.ElideRight
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: {
          var parts = []
          if (root.net.ipv4) parts.push(root.net.ipv4)
          if (root.net.speedMbps) parts.push(root.net.speedMbps >= 1000 ? (root.net.speedMbps / 1000).toFixed(root.net.speedMbps % 1000 === 0 ? 0 : 1) + " Gbps" : root.net.speedMbps + " Mbps")
          if (root.net.signalDbm !== null && root.net.signalDbm !== undefined) parts.push(root.net.signalDbm + " dBm")
          return parts.length > 0 ? parts.join(" · ") : root.tr("net.noLink", "Waiting for active link")
        }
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
        text: "↓ " + Model.formatRate(root.net.downloadRate || 0, root.useBits)
        color: Commons.Color.accent
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
      }

      Text {
        anchors.right: parent.right
        textFormat: Text.PlainText
        text: "↑ " + Model.formatRate(root.net.uploadRate || 0, root.useBits)
        color: Commons.Color.warning
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
      }
    }
  }

  // Dual Download / Upload history chart
  LineChart {
    width: parent.width
    height: Style.space(76)
    compact: false
    autoScale: true
    minScale: 1024 * 16
    lineColor: Commons.Color.accent
    secondaryColor: Commons.Color.warning
    gridColor: root.foreground
    frameColor: root.foreground
    fontFamily: root.fontFamily
    peakLabel: Model.formatRateCompact(root.chartPeak, root.useBits)
    values: (root.history && root.history.netDown) || []
    secondaryValues: (root.history && root.history.netUp) || []
  }

  // Totals & Scope toggle
  Grid {
    width: parent.width
    columns: 2
    columnSpacing: Style.space(14)
    rowSpacing: Style.space(4)

    MetricRow {
      width: (parent.width - parent.columnSpacing) / 2
      label: root.tr("net.totalDown", "Downloaded")
      value: Model.formatBytes(root.net.totalRxBytes || 0)
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
    MetricRow {
      width: (parent.width - parent.columnSpacing) / 2
      label: root.tr("net.totalUp", "Uploaded")
      value: Model.formatBytes(root.net.totalTxBytes || 0)
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
  }

  // Quick scope selector (Physical NICs vs All interfaces)
  Item {
    width: parent.width
    implicitHeight: Math.max(scopeLbl.implicitHeight, scopeGroup.implicitHeight)

    Text {
      id: scopeLbl
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.tr("net.scope", "Counted interfaces")
      color: root.foreground
      opacity: 0.72
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }

    ButtonGroup {
      id: scopeGroup
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      focusable: false
      value: root.netMode
      options: [
        { value: "physical", label: root.tr("net.scopePhysical", "Physical") },
        { value: "all", label: root.tr("net.scopeAll", "All") }
      ]
      onChanged: function(val) { root.toggleNetworkMode(val) }
    }
  }

  // Interface table
  PanelSeparator { visible: root.interfaces.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.interfaces.length > 0
    text: root.tr("net.interfaces", "Interfaces")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.interfaces.length > 0
    width: parent.width
    spacing: Style.space(6)

    Repeater {
      model: root.interfaces

      delegate: MetricRow {
        required property var modelData
        readonly property string kindTag: modelData.physical ? (modelData.isWifi ? "Wi-Fi" : "NIC") : "TUN"
        label: String(modelData.name || "") + " [" + kindTag + "]"
        sublabel: (modelData.ipv4 ? modelData.ipv4 + " · " : "")
          + "↓" + Model.formatBytesCompact(modelData.totalRxBytes || 0)
          + " ↑" + Model.formatBytesCompact(modelData.totalTxBytes || 0)
        value: "↓ " + Model.formatRateCompact(modelData.downloadRate || 0, root.useBits)
          + "  ↑ " + Model.formatRateCompact(modelData.uploadRate || 0, root.useBits)
        foreground: root.foreground
        labelOpacity: modelData.included ? 0.92 : 0.45
        valueColor: modelData.included ? root.foreground : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.45)
        fontFamily: root.fontFamily
      }
    }
  }
}
