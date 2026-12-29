import QtQuick
import qs.Commons
import qs.Commons as Commons

// Two-column key/value metric row for detail panel views.
Item {
  id: root

  property string label: ""
  property string value: ""
  property string sublabel: ""
  property color foreground: Commons.Color.popups.text
  property color valueColor: foreground
  property string fontFamily: Style.font.family
  property real labelOpacity: 0.72

  width: parent ? parent.width : Style.space(280)
  implicitHeight: Math.max(leftCol.implicitHeight, valText.implicitHeight)

  Column {
    id: leftCol
    anchors.left: parent.left
    anchors.right: valText.left
    anchors.rightMargin: Style.space(8)
    anchors.verticalCenter: parent.verticalCenter
    spacing: 1

    Text {
      width: parent.width
      textFormat: Text.PlainText
      text: root.label
      color: root.foreground
      opacity: root.labelOpacity
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
    }

    Text {
      visible: root.sublabel !== ""
      width: parent.width
      textFormat: Text.PlainText
      text: root.sublabel
      color: root.foreground
      opacity: 0.5
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      elide: Text.ElideRight
    }
  }

  Text {
    id: valText
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    textFormat: Text.PlainText
    text: root.value
    color: root.valueColor
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    horizontalAlignment: Text.AlignRight
  }
}
