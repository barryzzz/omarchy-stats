import QtQuick
import qs.Commons
import qs.Commons as Commons

// Vertical bar gauge (single metric or multi-core equalizer) rendered purely
// with Scene Graph Rectangles: zero Canvas threads, zero FBOs, single GPU batch.
Rectangle {
  id: root

  property var values: [0]
  property color fillColor: Commons.Color.foreground
  property color frameColor: Commons.Color.foreground
  property int maxColumns: 10
  property bool compact: true

  readonly property var bucketedValues: {
    var src = Array.isArray(values) && values.length > 0 ? values : [0]
    if (src.length <= maxColumns) return src
    var out = new Array(maxColumns)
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
      out[i] = count > 0 ? sum / count : 0
    }
    return out
  }

  readonly property bool multi: bucketedValues.length > 1
  readonly property int colCount: Math.max(1, bucketedValues.length)
  readonly property real innerW: Math.max(1, width - 4)
  readonly property real innerH: Math.max(1, height - 4)
  readonly property real colGap: multi ? 1 : 0
  readonly property real colW: Math.max(1, (innerW - colGap * (colCount - 1)) / colCount)

  implicitWidth: multi
    ? Math.max(Style.space(18), colCount * 3 + 2)
    : Style.space(7)
  implicitHeight: compact ? Style.space(14) : Style.space(48)

  color: "transparent"
  border.width: 1
  border.color: Qt.rgba(frameColor.r, frameColor.g, frameColor.b, 0.32)

  Row {
    anchors.fill: parent
    anchors.margins: 2
    spacing: root.colGap

    Repeater {
      model: root.colCount

      delegate: Item {
        required property int index
        readonly property real pct: Math.max(0, Math.min(100, Number(root.bucketedValues[index]) || 0))
        width: root.colW
        height: root.innerH

        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: parent.pct > 0 ? Math.max(1, Math.round((parent.pct / 100) * parent.height)) : 0
          color: root.fillColor
        }
      }
    }
  }
}
