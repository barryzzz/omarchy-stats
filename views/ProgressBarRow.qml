import QtQuick
import qs.Commons
import qs.Commons as Commons

// Labeled horizontal progress meter used for RAM, VRAM, Disk volumes, and Sensors.
Column {
  id: root

  property string label: ""
  property string value: ""
  property string sublabel: ""
  property real fraction: 0   // 0..1
  property color foreground: Commons.Color.popups.text
  property color fillColor: Commons.Color.accent
  property string fontFamily: Style.font.family

  readonly property real clamped: Math.max(0, Math.min(1, isFinite(fraction) ? fraction : 0))

  width: parent ? parent.width : Style.space(280)
  spacing: Style.space(3)

  Item {
    width: parent.width
    implicitHeight: Math.max(lbl.implicitHeight, val.implicitHeight)

    Text {
      id: lbl
      anchors.left: parent.left
      anchors.right: val.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.label
      color: root.foreground
      opacity: 0.85
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
    }

    Text {
      id: val
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.value
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
  }

  Rectangle {
    width: parent.width
    height: Style.space(5)
    radius: Style.cornerRadius > 0 ? height / 2 : 0
    color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.14)
    clip: true

    Rectangle {
      width: Math.round(parent.width * root.clamped)
      height: parent.height
      radius: parent.radius
      color: root.fillColor

      Behavior on width {
        NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic }
      }
    }
  }

  Text {
    visible: root.sublabel !== ""
    width: parent.width
    textFormat: Text.PlainText
    text: root.sublabel
    color: root.foreground
    opacity: 0.55
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    elide: Text.ElideRight
  }
}
