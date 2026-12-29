import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "../Model.js" as Model

Column {
  id: root

  property var config: Model.defaultConfig()
  property var shellSettings: ({})
  property var strings: null
  property color foreground: Commons.Color.popups.text
  property string fontFamily: Style.font.family

  signal toggleModule(string modId)
  signal moveModule(string modId, int delta)
  signal styleChanged(string modId, string styleName)
  signal optionChanged(string key, var value)
  signal resetDefaults()

  function tr(key, fallback) {
    return strings ? strings.t(key) : fallback
  }

  function styleLabel(styleId) {
    return tr("style." + styleId, styleId)
  }

  function moduleLabel(modId) {
    return tr("mod." + modId, modId.toUpperCase())
  }

  // Order enabled modules first (in current display order), then disabled modules
  readonly property var orderedModules: {
    var active = (config && Array.isArray(config.modules)) ? config.modules : []
    var out = active.slice()
    for (var i = 0; i < Model.ALL_MODULES.length; i++) {
      var m = Model.ALL_MODULES[i]
      if (out.indexOf(m) === -1) out.push(m)
    }
    return out
  }

  readonly property bool anyShellOverride: {
    var keys = ["modules", "intervalMs", "tempUnit", "networkBits", "networkMode", "colorAlerts", "showLabels", "styles"]
    for (var i = 0; i < keys.length; i++) {
      if (Model.hasShellOverride(shellSettings, keys[i])) return true
    }
    return false
  }

  width: parent ? parent.width : Style.space(320)
  spacing: Style.space(10)

  // Header
  Item {
    width: parent.width
    implicitHeight: Math.max(titleTxt.implicitHeight, resetBtn.implicitHeight)

    Text {
      id: titleTxt
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: root.tr("settings.title", "Stats Settings")
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.subtitle
      font.bold: true
    }

    Button {
      id: resetBtn
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: root.tr("settings.reset", "Reset")
      bordered: true
      focusable: false
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      horizontalPadding: Style.space(8)
      verticalPadding: Style.space(3)
      onClicked: root.resetDefaults()
    }
  }

  Text {
    visible: root.anyShellOverride
    width: parent.width
    textFormat: Text.PlainText
    text: root.tr("settings.shellOverrideNote", "Some options are overridden by shell.json.")
    color: Commons.Color.warning
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    wrapMode: Text.WordWrap
  }

  // Modules enable / reorder / bar style
  PanelSectionHeader {
    text: root.tr("settings.modules", "Bar modules & styles")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    width: parent.width
    spacing: Style.space(8)

    Repeater {
      model: root.orderedModules

      delegate: Column {
        id: modCard
        required property string modelData
        readonly property var activeList: (root.config && Array.isArray(root.config.modules)) ? root.config.modules : []
        readonly property int activeIdx: activeList.indexOf(modelData)
        readonly property bool modEnabled: activeIdx !== -1
        readonly property string currentStyle: (root.config && root.config.styles && root.config.styles[modelData]) || "mini"
        readonly property var styleChoices: {
          var raw = Model.MODULE_STYLES[modelData] || ["mini"]
          var out = []
          for (var i = 0; i < raw.length; i++) {
            out.push({ value: raw[i], label: root.styleLabel(raw[i]) })
          }
          return out
        }

        width: parent.width
        spacing: Style.space(4)

        Item {
          width: parent.width
          implicitHeight: Math.max(leftRow.implicitHeight, rightRow.implicitHeight)

          Row {
            id: leftRow
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(6)

            Text {
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: Model.MODULE_ICONS[modCard.modelData] || ""
              color: root.foreground
              opacity: modCard.modEnabled ? 0.9 : 0.4
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
            }

            Text {
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText
              text: root.moduleLabel(modCard.modelData)
              color: root.foreground
              opacity: modCard.modEnabled ? 1.0 : 0.45
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              font.bold: modCard.modEnabled
            }
          }

          Row {
            id: rightRow
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(4)

            Button {
              visible: modCard.modEnabled && modCard.activeList.length > 1
              enabled: modCard.activeIdx > 0
              opacity: enabled ? 1.0 : 0.35
              anchors.verticalCenter: parent.verticalCenter
              text: "↑"
              bordered: true
              focusable: false
              foreground: root.foreground
              accent: Commons.Color.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.caption
              horizontalPadding: Style.space(5)
              verticalPadding: Style.space(2)
              onClicked: root.moveModule(modCard.modelData, -1)
            }

            Button {
              visible: modCard.modEnabled && modCard.activeList.length > 1
              enabled: modCard.activeIdx >= 0 && modCard.activeIdx < modCard.activeList.length - 1
              opacity: enabled ? 1.0 : 0.35
              anchors.verticalCenter: parent.verticalCenter
              text: "↓"
              bordered: true
              focusable: false
              foreground: root.foreground
              accent: Commons.Color.accent
              fontFamily: root.fontFamily
              fontSize: Style.font.caption
              horizontalPadding: Style.space(5)
              verticalPadding: Style.space(2)
              onClicked: root.moveModule(modCard.modelData, 1)
            }

            ToggleSwitch {
              anchors.verticalCenter: parent.verticalCenter
              checked: modCard.modEnabled
              trackHeight: Style.space(16)
              cursorRing: false
              foreground: root.foreground
              accent: Commons.Color.accent
              onToggled: root.toggleModule(modCard.modelData)
            }
          }
        }

        // Per-module bar widget style chips
        ButtonGroup {
          visible: modCard.modEnabled
          foreground: root.foreground
          accent: Commons.Color.accent
          fontFamily: root.fontFamily
          fontSize: Style.font.caption
          spacing: Style.space(4)
          focusable: false
          value: modCard.currentStyle
          options: modCard.styleChoices
          onChanged: function(val) { root.styleChanged(modCard.modelData, val) }
        }
      }
    }
  }

  PanelSeparator { foreground: root.foreground }

  // General settings
  PanelSectionHeader {
    text: root.tr("settings.general", "General")
    foreground: root.foreground
    fontFamily: root.fontFamily
  }

  Column {
    width: parent.width
    spacing: Style.space(8)

    // Refresh interval
    Item {
      width: parent.width
      implicitHeight: Math.max(intLbl.implicitHeight, intGrp.implicitHeight)

      Text {
        id: intLbl
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: root.tr("settings.interval", "Refresh")
        color: root.foreground
        opacity: 0.8
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      ButtonGroup {
        id: intGrp
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        foreground: root.foreground
        accent: Commons.Color.accent
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        spacing: Style.space(4)
        focusable: false
        value: String(root.config ? root.config.intervalMs : 1000)
        options: [
          { value: "500", label: "0.5s" },
          { value: "1000", label: "1s" },
          { value: "2000", label: "2s" },
          { value: "5000", label: "5s" }
        ]
        onChanged: function(v) { root.optionChanged("intervalMs", Number(v)) }
      }
    }

    // Temperature unit
    Item {
      width: parent.width
      implicitHeight: Math.max(tempLbl.implicitHeight, tempGrp.implicitHeight)

      Text {
        id: tempLbl
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: root.tr("settings.tempUnit", "Temperature")
        color: root.foreground
        opacity: 0.8
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      ButtonGroup {
        id: tempGrp
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        foreground: root.foreground
        accent: Commons.Color.accent
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        spacing: Style.space(4)
        focusable: false
        value: root.config ? root.config.tempUnit : "C"
        options: [
          { value: "C", label: "°C" },
          { value: "F", label: "°F" }
        ]
        onChanged: function(v) { root.optionChanged("tempUnit", v) }
      }
    }

    // Network speed unit
    Item {
      width: parent.width
      implicitHeight: Math.max(unitLbl.implicitHeight, unitGrp.implicitHeight)

      Text {
        id: unitLbl
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: root.tr("settings.netUnit", "Network unit")
        color: root.foreground
        opacity: 0.8
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      ButtonGroup {
        id: unitGrp
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        foreground: root.foreground
        accent: Commons.Color.accent
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        spacing: Style.space(4)
        focusable: false
        value: (root.config && root.config.networkBits) ? "bits" : "bytes"
        options: [
          { value: "bytes", label: "B/s" },
          { value: "bits", label: "b/s" }
        ]
        onChanged: function(v) { root.optionChanged("networkBits", v === "bits") }
      }
    }

    // Network scope
    Item {
      width: parent.width
      implicitHeight: Math.max(netScopeLbl.implicitHeight, netScopeGrp.implicitHeight)

      Text {
        id: netScopeLbl
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: root.tr("settings.netScope", "NIC scope")
        color: root.foreground
        opacity: 0.8
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      ButtonGroup {
        id: netScopeGrp
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        foreground: root.foreground
        accent: Commons.Color.accent
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        spacing: Style.space(4)
        focusable: false
        value: root.config ? root.config.networkMode : "physical"
        options: [
          { value: "physical", label: root.tr("net.scopePhysical", "Physical") },
          { value: "all", label: root.tr("net.scopeAll", "All") }
        ]
        onChanged: function(v) { root.optionChanged("networkMode", v) }
      }
    }

    // Color alerts toggle
    Item {
      width: parent.width
      implicitHeight: Math.max(alertLbl.implicitHeight, alertSw.implicitHeight)

      Text {
        id: alertLbl
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: root.tr("settings.colorAlerts", "Color alerts")
        color: root.foreground
        opacity: 0.8
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      ToggleSwitch {
        id: alertSw
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        checked: !root.config || root.config.colorAlerts !== false
        trackHeight: Style.space(16)
        cursorRing: false
        foreground: root.foreground
        accent: Commons.Color.accent
        onToggled: root.optionChanged("colorAlerts", !(root.config && root.config.colorAlerts !== false))
      }
    }

    // Show bar icons toggle
    Item {
      width: parent.width
      implicitHeight: Math.max(lblLbl.implicitHeight, lblSw.implicitHeight)

      Text {
        id: lblLbl
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: root.tr("settings.showLabels", "Show bar icons")
        color: root.foreground
        opacity: 0.8
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      ToggleSwitch {
        id: lblSw
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        checked: !root.config || root.config.showLabels !== false
        trackHeight: Style.space(16)
        cursorRing: false
        foreground: root.foreground
        accent: Commons.Color.accent
        onToggled: root.optionChanged("showLabels", !(root.config && root.config.showLabels !== false))
      }
    }
  }

  Text {
    width: parent.width
    textFormat: Text.PlainText
    text: root.tr("settings.tip", "Tip: Right-click any module in the bar to cycle its chart style.")
    color: root.foreground
    opacity: 0.52
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    wrapMode: Text.WordWrap
  }
}
