import QtQuick
import QtQuick.Shapes
import qs.Commons
import qs.Commons as Commons

// GPU Scene Graph sparkline / area history chart built on QtQuick.Shapes
// (PathPolyline) instead of Canvas: zero Canvas render threads, zero QImage
// backing buffers, and zero CPU software rasterization.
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

  readonly property real pad: compact ? 1.5 : 2.0
  readonly property real plotW: Math.max(0, width - pad * 2)
  readonly property real plotH: Math.max(0, height - pad * 2)
  readonly property bool canDraw: visible && plotW > 1 && plotH > 1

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

  function buildLinePoints(arr) {
    if (!canDraw || !arr || arr.length < 2) return []
    var n = arr.length
    var step = plotW / Math.max(1, n - 1)
    var cap = resolvedMax
    var pts = new Array(n)
    for (var i = 0; i < n; i++) {
      var raw = Number(arr[i]) || 0
      var norm = Math.max(0, Math.min(1, raw / cap))
      pts[i] = Qt.point(pad + i * step, pad + plotH - norm * plotH)
    }
    return pts
  }

  function buildAreaPoints(linePts) {
    if (!fillArea || !linePts || linePts.length < 2) return []
    var n = linePts.length
    var out = new Array(n + 2)
    var baseY = pad + plotH
    out[0] = Qt.point(linePts[0].x, baseY)
    for (var i = 0; i < n; i++) out[i + 1] = linePts[i]
    out[n + 1] = Qt.point(linePts[n - 1].x, baseY)
    return out
  }

  readonly property var primaryLine: buildLinePoints(values)
  readonly property var primaryArea: buildAreaPoints(primaryLine)
  readonly property var secondaryLine: buildLinePoints(secondaryValues)
  readonly property var secondaryArea: buildAreaPoints(secondaryLine)

  implicitWidth: compact ? Style.space(28) : Style.space(300)
  implicitHeight: compact ? Style.space(14) : Style.space(76)

  // Background + border + subtle gridlines (batched GPU Rectangles)
  Rectangle {
    anchors.fill: parent
    visible: root.showBorder || root.showGrid
    color: root.showGrid
      ? Qt.rgba(root.frameColor.r, root.frameColor.g, root.frameColor.b, 0.04)
      : "transparent"
    border.width: 1
    border.color: root.showGrid
      ? Qt.rgba(root.gridColor.r, root.gridColor.g, root.gridColor.b, 0.2)
      : Qt.rgba(root.frameColor.r, root.frameColor.g, root.frameColor.b, 0.28)

    Repeater {
      model: root.showGrid ? 3 : 0
      delegate: Rectangle {
        required property int index
        x: root.pad
        y: Math.round(root.pad + (root.plotH * (index + 1)) / 4)
        width: root.plotW
        height: 1
        color: Qt.rgba(root.gridColor.r, root.gridColor.g, root.gridColor.b, 0.12)
      }
    }
  }

  // GPU-accelerated vector series
  Shape {
    anchors.fill: parent
    visible: root.canDraw && (root.primaryLine.length >= 2 || root.secondaryLine.length >= 2)
    layer.enabled: false

    // Primary fill
    ShapePath {
      strokeWidth: 0
      strokeColor: "transparent"
      fillColor: root.primaryArea.length >= 4
        ? Qt.rgba(root.lineColor.r, root.lineColor.g, root.lineColor.b, root.compact ? 0.22 : 0.18)
        : "transparent"
      PathPolyline { path: root.primaryArea }
    }

    // Secondary fill
    ShapePath {
      strokeWidth: 0
      strokeColor: "transparent"
      fillColor: root.secondaryArea.length >= 4
        ? Qt.rgba(root.secondaryColor.r, root.secondaryColor.g, root.secondaryColor.b, root.compact ? 0.16 : 0.14)
        : "transparent"
      PathPolyline { path: root.secondaryArea }
    }

    // Primary stroke
    ShapePath {
      strokeWidth: root.primaryLine.length >= 2 ? root.lineWidth : 0
      strokeColor: Qt.rgba(root.lineColor.r, root.lineColor.g, root.lineColor.b, 0.95)
      fillColor: "transparent"
      joinStyle: ShapePath.RoundJoin
      capStyle: ShapePath.RoundCap
      PathPolyline { path: root.primaryLine }
    }

    // Secondary stroke
    ShapePath {
      strokeWidth: root.secondaryLine.length >= 2 ? root.lineWidth : 0
      strokeColor: Qt.rgba(root.secondaryColor.r, root.secondaryColor.g, root.secondaryColor.b, 0.85)
      fillColor: "transparent"
      joinStyle: ShapePath.RoundJoin
      capStyle: ShapePath.RoundCap
      PathPolyline { path: root.secondaryLine }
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
