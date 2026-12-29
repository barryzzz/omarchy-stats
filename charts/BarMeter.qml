import QtQuick
import qs.Commons
import qs.Commons as Commons

// Vertical bar gauge (single metric or multi-core equalizer) for the status bar.
Item {
  id: root

  // Array of percentages 0..100. Length 1 draws a single bordered vertical bar;
  // length > 1 draws an equalizer of thin vertical bars (bucketing high core
  // counts so each column stays crisp at bar height).
  property var values: [0]
  property color fillColor: Commons.Color.foreground
  property color frameColor: Commons.Color.foreground
  property int maxColumns: 10
  property bool compact: true

  readonly property var bucketedValues: {
    var src = Array.isArray(values) && values.length > 0 ? values : [0]
    if (src.length <= maxColumns) return src
    var out = []
    var step = src.length / maxColumns
    for (var i = 0; i < maxColumns; i++) {
      var start = Math.floor(i * step)
      var end = Math.max(start + 1, Math.floor((i + 1) * step))
      var sum = 0
      var count = 0
      for (var j = start; j < end && j < src.length; j++) {
        sum += Number(src[j]) || 0
        count++
      }
      out.push(count > 0 ? sum / count : 0)
    }
    return out
  }

  readonly property bool multi: bucketedValues.length > 1

  implicitWidth: multi
    ? Math.max(Style.space(18), bucketedValues.length * 3 + 2)
    : Style.space(7)
  implicitHeight: compact ? Style.space(14) : Style.space(48)

  onBucketedValuesChanged: canvas.requestPaint()
  onFillColorChanged: canvas.requestPaint()
  onFrameColorChanged: canvas.requestPaint()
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

      ctx.strokeStyle = Qt.rgba(root.frameColor.r, root.frameColor.g, root.frameColor.b, 0.32)
      ctx.lineWidth = 1
      ctx.strokeRect(0.5, 0.5, w - 1, h - 1)

      var vals = root.bucketedValues
      var n = vals.length
      if (n <= 0) return

      var innerX = 1.5
      var innerY = 1.5
      var innerW = Math.max(1, w - 3)
      var innerH = Math.max(1, h - 3)
      var gap = n > 1 ? 1 : 0
      var barW = Math.max(1, (innerW - gap * (n - 1)) / n)

      ctx.fillStyle = root.fillColor
      for (var i = 0; i < n; i++) {
        var pct = Math.max(0, Math.min(100, Number(vals[i]) || 0))
        var bh = pct > 0 ? Math.max(1, (pct / 100) * innerH) : 0
        var bx = innerX + i * (barW + gap)
        var by = innerY + (innerH - bh)
        if (bh > 0) ctx.fillRect(bx, by, barW, bh)
      }
    }
  }
}
