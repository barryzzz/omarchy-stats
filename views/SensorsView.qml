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

  readonly property var sensors: (snapshot && snapshot.sensors) || ({})
  readonly property var temps: Array.isArray(sensors.temps) ? sensors.temps : []
  readonly property var fans: Array.isArray(sensors.fans) ? sensors.fans : []
  readonly property var powers: Array.isArray(sensors.powers) ? sensors.powers : []
  readonly property var voltages: Array.isArray(sensors.voltages) ? sensors.voltages : []
  readonly property string tempUnit: (config && config.tempUnit) || "C"

  function tr(key, fallback) {
    return strings ? strings.t(key) : fallback
  }

  function tempColor(celsius) {
    var lvl = Model.alertLevelForTemp(celsius)
    if (lvl === "critical") return Commons.Color.urgent
    if (lvl === "warning") return Commons.Color.warning
    return Commons.Color.accent
  }

  width: parent ? parent.width : Style.space(320)
  spacing: Style.space(10)

  // Hero summary
  Item {
    width: parent.width
    implicitHeight: Math.max(heroLeft.implicitHeight, heroTemp.implicitHeight)

    Column {
      id: heroLeft
      anchors.left: parent.left
      anchors.right: heroTemp.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: root.tr("mod.sensors", "Sensors")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: {
          var parts = []
          if (root.sensors.maxTempC !== null && root.sensors.maxTempC !== undefined)
            parts.push(root.tr("sensors.peak", "Peak") + " " + Model.formatTemp(root.sensors.maxTempC, root.tempUnit))
          if (root.sensors.totalPowerW !== null && root.sensors.totalPowerW !== undefined)
            parts.push(Model.formatPowerW(root.sensors.totalPowerW))
          if (root.sensors.primaryFanRpm !== null && root.sensors.primaryFanRpm !== undefined)
            parts.push(Model.formatRpm(root.sensors.primaryFanRpm))
          return parts.length > 0 ? parts.join(" · ") : root.tr("sensors.none", "No sensors found")
        }
        color: root.foreground
        opacity: 0.68
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }

    Text {
      id: heroTemp
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: Model.formatTemp(root.sensors.primaryTempC, root.tempUnit)
      color: root.tempColor(root.sensors.primaryTempC)
      font.family: root.fontFamily
      font.pixelSize: Style.font.heading
      font.bold: true
    }
  }

  // Primary temperature history chart
  LineChart {
    width: parent.width
    height: Style.space(62)
    compact: false
    maxValue: 105
    lineColor: root.tempColor(root.sensors.primaryTempC)
    gridColor: root.foreground
    frameColor: root.foreground
    fontFamily: root.fontFamily
    peakLabel: root.tempUnit === "F" ? "220°F" : "105°C"
    values: (root.history && root.history.temp) || []
  }

  // Temperatures
  PanelSeparator { visible: root.temps.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.temps.length > 0
    text: root.tr("sensors.temperatures", "Temperatures")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.temps.length > 0
    width: parent.width
    spacing: Style.space(6)

    Repeater {
      model: root.temps

      delegate: ProgressBarRow {
        required property var modelData
        readonly property real cap: (modelData.crit && modelData.crit > 20)
          ? modelData.crit
          : ((modelData.max && modelData.max > 20) ? modelData.max : 100)
        label: String(modelData.label || modelData.chip || "")
        value: Model.formatTemp(modelData.value, root.tempUnit)
        fraction: Math.max(0, Math.min(1, Number(modelData.value || 0) / cap))
        foreground: root.foreground
        fillColor: root.tempColor(modelData.value)
        fontFamily: root.fontFamily
      }
    }
  }

  // Fans
  PanelSeparator { visible: root.fans.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.fans.length > 0
    text: root.tr("sensors.fans", "Fans")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.fans.length > 0
    width: parent.width
    spacing: Style.space(4)

    Repeater {
      model: root.fans

      delegate: MetricRow {
        required property var modelData
        label: String(modelData.label || "")
        value: modelData.unit === "%"
          ? Model.formatPercent(modelData.value || 0, 0)
          : Model.formatRpm(modelData.value)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }

  // Power
  PanelSeparator { visible: root.powers.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.powers.length > 0
    text: root.tr("sensors.power", "Power")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.powers.length > 0
    width: parent.width
    spacing: Style.space(4)

    Repeater {
      model: root.powers

      delegate: MetricRow {
        required property var modelData
        label: String(modelData.label || "")
        value: Model.formatPowerW(modelData.value)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }

  // Voltages
  PanelSeparator { visible: root.voltages.length > 0; foreground: root.foreground }

  PanelSectionHeader {
    visible: root.voltages.length > 0
    text: root.tr("sensors.voltages", "Voltages")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    visible: root.voltages.length > 0
    width: parent.width
    spacing: Style.space(4)

    Repeater {
      model: root.voltages

      delegate: MetricRow {
        required property var modelData
        label: String(modelData.label || "")
        value: Model.formatVoltage(modelData.value)
        foreground: root.foreground
        fontFamily: root.fontFamily
      }
    }
  }
}
