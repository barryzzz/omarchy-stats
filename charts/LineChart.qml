import QtQuick
import qs.Commons
import qs.Commons as Commons

// Lightweight Canvas sparkline / area history chart used both inside the bar
// (compact sparklines) and inside the detail panel (full-width history charts).
Item {
  id: root

  property var values: []
  property var secondaryValues: []
  property real maxValue: 100
  property bool autoScale: false
  property real minScale: 1024
  property bool compact: false
  property bool showGrid: !compact
  property bool showBorder: compact
  property bool fillArea: true
  property real lineWidth: compact ? 1.25 : 1.75
  property color lineColor: Commons.Color.foreground
  property color secondaryColor: Commons.Color.accent
  property color gridColor: Commons.Color.foreground
  property color frameColor: Commons.Color.foreground
  property string peakLabel: ""
  property string fontFamily: Style.font.family

  readonly property real resolvedMax: {
    if (!autoScale) return Math.max(1, maxValue)
    var peak = minScale
    var i
    if (values && values.length) {
      for (i = 0; i < values.length; i++) {
        var v = Number(values[i]) || 0
        if (v > peak) peak = v
      }
    }
    if (secondaryValues && secondaryValues.length) {
      for (i = 0; i < secondaryValues.length; i++) {
        var sv = Number(secondaryValues[i]) || 0
        if (sv > peak) peak = sv
      }
    }
    return peak * 1.1
  }

  implicitWidth: compact ? Style.space(28) : Style.space(300)
  implicitHeight: compact ? Style.space(14) : Style.space(76)

  onValuesChanged: canvas.requestPaint()
  onSecondaryValuesChanged: canvas.requestPaint()
  onLineColorChanged: canvas.requestPaint()
  onSecondaryColorChanged: canvas.requestPaint()
  onWidthChanged: canvas.requestPaint()
  onHeightChanged: canvas.requestPaint()
  onVisibleChanged: if (visible) canvas.requestPaint()

  Canvas {
    id: canvas
    anchors.fill: parent
    renderStrategy: Canvas.Threaded
    onPaint: {
      var ctx = getContext("2d")
      var w = width
      var h = height
      ctx.reset()
      if (w <= 2 || h <= 2) return

      var pad = root.compact ? 1 : 2
      var plotW = w - pad * 2
      var plotH = h - pad * 2
      if (plotW <= 1 || plotH <= 1) return

      if (root.showBorder) {
        ctx.strokeStyle = Qt.rgba(root.frameColor.r, root.frameColor.g, root.frameColor.b, 0.28)
        ctx.lineWidth = 1
        ctx.strokeRect(0.5, 0.5, w - 1, h - 1)
      }

      if (root.showGrid) {
        ctx.fillStyle = Qt.rgba(root.frameColor.r, root.frameColor.g, root.frameColor.b, 0.04)
        ctx.fillRect(0, 0, w, h)
        ctx.strokeStyle = Qt.rgba(root.gridColor.r, root.gridColor.g, root.gridColor.b, 0.12)
        ctx.lineWidth = 1
        for (var g = 1; g <= 3; g++) {
          var gy = Math.round(pad + (plotH * g) / 4) + 0.5
          ctx.beginPath()
          ctx.moveTo(pad, gy)
          ctx.lineTo(w - pad, gy)
          ctx.stroke()
        }
        ctx.strokeStyle = Qt.rgba(root.gridColor.r, root.gridColor.g, root.gridColor.b, 0.2)
        ctx.strokeRect(0.5, 0.5, w - 1, h - 1)
      }

      var cap = root.resolvedMax

      function drawSeries(arr, color, fillAlpha, strokeAlpha) {
        if (!arr || arr.length < 2) return
        var n = arr.length
        var step = plotW / Math.max(1, n - 1)
        ctx.beginPath()
        for (var i = 0; i < n; i++) {
          var raw = Number(arr[i]) || 0
          var norm = Math.max(0, Math.min(1, raw / cap))
          var x = pad + i * step
          var y = pad + plotH - norm * plotH
          if (i === 0) ctx.moveTo(x, y)
          else ctx.lineTo(x, y)
        }
        if (root.fillArea && fillAlpha > 0) {
          ctx.lineTo(pad + (n - 1) * step, pad + plotH)
          ctx.lineTo(pad, pad + plotH)
          ctx.closePath()
          ctx.fillStyle = Qt.rgba(color.r, color.g, color.b, fillAlpha)
          ctx.fill()

          ctx.beginPath()
          for (var j = 0; j < n; j++) {
            var raw2 = Number(arr[j]) || 0
            var norm2 = Math.max(0, Math.min(1, raw2 / cap))
            var x2 = pad + j * step
            var y2 = pad + plotH - norm2 * plotH
            if (j === 0) ctx.moveTo(x2, y2)
            else ctx.lineTo(x2, y2)
          }
        }
        ctx.strokeStyle = Qt.rgba(color.r, color.g, color.b, strokeAlpha)
        ctx.lineWidth = root.lineWidth
        ctx.lineJoin = "round"
        ctx.lineCap = "round"
        ctx.stroke()
      }

      drawSeries(root.values, root.lineColor, root.compact ? 0.22 : 0.18, 0.95)
      drawSeries(root.secondaryValues, root.secondaryColor, root.compact ? 0.16 : 0.14, 0.85)
    }
  }

  Text {
    visible: !root.compact && root.peakLabel !== ""
    anchors.top: parent.top
    anchors.right: parent.right
    anchors.topMargin: Style.space(3)
    anchors.rightMargin: Style.space(5)
    textFormat: Text.PlainText
    text: root.peakLabel
    color: root.gridColor
    opacity: 0.65
    font.family: root.fontFamily
    font.pixelSize: Math.max(9, Style.font.caption - 1)
  }
}
