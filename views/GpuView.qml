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

  property int selectedIndex: 0

  readonly property var gpuRoot: (snapshot && snapshot.gpu) || ({})
  readonly property var gpuList: Array.isArray(gpuRoot.gpus) && gpuRoot.gpus.length > 0
    ? gpuRoot.gpus
    : (gpuRoot.available ? [gpuRoot] : [])
  readonly property var activeGpu: gpuList.length > 0
    ? gpuList[Math.min(selectedIndex, gpuList.length - 1)]
    : null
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

  // Empty state if no GPU sensor is exposed
  Text {
    visible: !root.activeGpu
    width: parent.width
    textFormat: Text.PlainText
    text: root.tr("gpu.unavailable", "No supported GPU telemetry available.")
    color: root.foreground
    opacity: 0.65
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    wrapMode: Text.WordWrap
  }

  // Multi-GPU picker
  ButtonGroup {
    visible: root.gpuList.length > 1
    foreground: root.foreground
    accent: Commons.Color.accent
    fontFamily: root.fontFamily
    fontSize: Style.font.caption
    focusable: false
    value: String(root.selectedIndex)
    options: {
      var opts = []
      for (var i = 0; i < root.gpuList.length; i++) {
        opts.push({ value: String(i), label: "GPU " + i + " (" + (root.gpuList[i].vendor || "") + ")" })
      }
      return opts
    }
    onChanged: function(v) { root.selectedIndex = Number(v) || 0 }
  }

  // Hero header
  Item {
    visible: !!root.activeGpu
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
        text: root.activeGpu ? (root.activeGpu.name || "GPU") : "GPU"
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
        elide: Text.ElideRight
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: root.activeGpu
          ? ((root.activeGpu.vendor || "GPU")
            + (root.activeGpu.clockMhz ? " · " + Model.formatFreqMhz(root.activeGpu.clockMhz) : "")
            + (root.activeGpu.tempC !== null && root.activeGpu.tempC !== undefined ? " · " + Model.formatTemp(root.activeGpu.tempC, root.tempUnit) : ""))
          : ""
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
      text: root.activeGpu ? Model.formatPercent(root.activeGpu.usagePct || 0, 0) : "--"
      color: root.alertColor(root.activeGpu ? (root.activeGpu.usagePct || 0) : 0)
      font.family: root.fontFamily
      font.pixelSize: Style.font.heading
      font.bold: true
    }
  }

  // Utilization + VRAM history chart
  LineChart {
    visible: !!root.activeGpu
    width: parent.width
    height: Style.space(74)
    compact: false
    maxValue: 100
    lineColor: root.alertColor(root.activeGpu ? (root.activeGpu.usagePct || 0) : 0)
    secondaryColor: Commons.Color.warning
    gridColor: root.foreground
    frameColor: root.foreground
    fontFamily: root.fontFamily
    peakLabel: "100%"
    values: (root.history && root.history.gpu) || []
    secondaryValues: (root.history && root.history.gpuVram) || []
  }

  // VRAM progress bar
  ProgressBarRow {
    visible: !!root.activeGpu && (root.activeGpu.vramTotalBytes || 0) > 0
    label: root.tr("gpu.vram", "VRAM")
    value: root.activeGpu
      ? Model.formatBytes(root.activeGpu.vramUsedBytes || 0) + " / " + Model.formatBytes(root.activeGpu.vramTotalBytes || 0)
      : "--"
    fraction: root.activeGpu ? ((root.activeGpu.vramPct || 0) / 100) : 0
    foreground: root.foreground
    fillColor: root.alertColor(root.activeGpu ? (root.activeGpu.vramPct || 0) : 0)
    fontFamily: root.fontFamily
  }

  PanelSeparator { visible: !!root.activeGpu; foreground: root.foreground }

  // Detailed metrics
  Column {
    visible: !!root.activeGpu
    width: parent.width
    spacing: Style.space(5)

    MetricRow {
      visible: root.activeGpu && root.activeGpu.tempC !== null && root.activeGpu.tempC !== undefined
      label: root.tr("gpu.temperature", "Temperature")
      value: root.activeGpu ? Model.formatTemp(root.activeGpu.tempC, root.tempUnit) : "--"
      foreground: root.foreground
      valueColor: {
        var lvl = Model.alertLevelForTemp(root.activeGpu ? root.activeGpu.tempC : null)
        return lvl === "critical" ? Commons.Color.urgent : (lvl === "warning" ? Commons.Color.warning : root.foreground)
      }
      fontFamily: root.fontFamily
    }

    MetricRow {
      visible: root.activeGpu && root.activeGpu.powerW !== null && root.activeGpu.powerW !== undefined
      label: root.tr("gpu.power", "Power")
      value: root.activeGpu
        ? (Model.formatPowerW(root.activeGpu.powerW)
          + (root.activeGpu.powerLimitW ? " / " + Model.formatPowerW(root.activeGpu.powerLimitW) : ""))
        : "--"
      foreground: root.foreground
      fontFamily: root.fontFamily
    }

    MetricRow {
      visible: root.activeGpu && ((root.activeGpu.fanPct !== null && root.activeGpu.fanPct !== undefined) || (root.activeGpu.fanRpm !== null && root.activeGpu.fanRpm !== undefined))
      label: root.tr("gpu.fan", "Fan")
      value: root.activeGpu
        ? (root.activeGpu.fanRpm !== null && root.activeGpu.fanRpm !== undefined
          ? Model.formatRpm(root.activeGpu.fanRpm)
          : Model.formatPercent(root.activeGpu.fanPct || 0, 0))
        : "--"
      foreground: root.foreground
      fontFamily: root.fontFamily
    }

    MetricRow {
      visible: root.activeGpu && root.activeGpu.clockMhz !== null && root.activeGpu.clockMhz !== undefined
      label: root.tr("gpu.clock", "Graphics clock")
      value: root.activeGpu ? Model.formatFreqMhz(root.activeGpu.clockMhz) : "--"
      foreground: root.foreground
      fontFamily: root.fontFamily
    }
  }
}
