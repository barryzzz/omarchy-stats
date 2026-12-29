import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "views"
import "Model.js" as Model

// Detail dashboard + Settings panel for Stats for Omarchy.
// Opens anchored to the clicked bar module; supports keyboard tab switching
// (h/l, Left/Right, 1-6, s for settings, r to refresh, Esc to close, Tab to
// switch adjacent Omarchy bar panels).
Panel {
  id: root
  moduleName: "io.github.barryzzz.stats"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null

  readonly property var host: hostWidget || null
  readonly property var snapshot: host ? host.snapshot : ({})
  readonly property var history: host ? host.history : ({})
  readonly property var config: host ? host.effectiveConfig : Model.defaultConfig()
  readonly property var shellSettings: host ? host.settings : ({})
  readonly property string activeTab: host ? host.activeTab : "cpu"
  readonly property var visibleModules: host ? host.visibleModules : Model.defaultConfig().modules

  // Always use Color.popups.text (never barForeground!) so popup text remains
  // legible when the bar is transparent over a light wallpaper.
  readonly property color contentForeground: Commons.Color.popups.text
  readonly property string fontFamily: root.bar && root.bar.fontFamily ? root.bar.fontFamily : Style.font.family

  readonly property var allTabs: {
    var list = visibleModules ? visibleModules.slice() : []
    list.push("settings")
    return list
  }

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  function setTab(tabId) {
    if (host) host.activeTab = tabId
    bodyFlick.contentY = 0
  }

  function stepTab(delta) {
    var tabs = allTabs
    if (!tabs || tabs.length === 0) return
    var idx = tabs.indexOf(activeTab)
    if (idx < 0) idx = 0
    var next = (idx + delta + tabs.length) % tabs.length
    setTab(tabs[next])
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.hostWidget || root, direction)
    return false
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget || root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(356))
    contentHeight: panel.fittedContentHeight(panelColumn.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (dx !== 0) {
          root.stepTab(dx)
        } else if (dy !== 0) {
          var step = Style.space(48)
          var maxScroll = Math.max(0, bodyFlick.contentHeight - bodyFlick.height)
          bodyFlick.contentY = Math.max(0, Math.min(maxScroll, bodyFlick.contentY + dy * step))
        }
      }
      onTextKey: function(t, modifiers) {
        if (t === "s" || t === "S") {
          root.setTab(root.activeTab === "settings" ? (root.visibleModules[0] || "cpu") : "settings")
        } else if (t === "r" || t === "R") {
          if (root.host) root.host.requestRefresh()
        } else if (t >= "1" && t <= "6") {
          var idx = Number(t) - 1
          if (root.visibleModules && idx < root.visibleModules.length) {
            root.setTab(root.visibleModules[idx])
          }
        }
      }

      Column {
        id: panelColumn
        width: parent.width
        spacing: Style.space(10)

        // Top tab bar: enabled modules + refresh + settings gear
        Item {
          width: parent.width
          implicitHeight: Math.max(tabsRow.implicitHeight, rightActions.implicitHeight)

          Row {
            id: tabsRow
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(3)

            Repeater {
              model: root.visibleModules

              delegate: Button {
                required property string modelData
                iconText: Model.MODULE_ICONS[modelData] || ""
                text: ""
                tooltipText: strings.t("mod." + modelData)
                selected: root.activeTab === modelData
                bordered: false
                focusable: false
                foreground: root.contentForeground
                accent: Commons.Color.accent
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                iconSize: Style.font.bodySmall
                horizontalPadding: Style.space(7)
                verticalPadding: Style.space(4)
                onClicked: root.setTab(modelData)
              }
            }
          }

          Row {
            id: rightActions
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(3)

            Button {
              iconText: Model.MODULE_ICONS.refresh
              text: ""
              tooltipText: strings.t("common.refresh")
              bordered: false
              focusable: false
              foreground: root.contentForeground
              accent: Commons.Color.accent
              fontFamily: root.fontFamily
              iconSize: Style.font.bodySmall
              horizontalPadding: Style.space(6)
              verticalPadding: Style.space(4)
              onClicked: if (root.host) root.host.requestRefresh()
            }

            Button {
              iconText: Model.MODULE_ICONS.settings
              text: ""
              tooltipText: strings.t("settings.title")
              selected: root.activeTab === "settings"
              bordered: false
              focusable: false
              foreground: root.contentForeground
              accent: Commons.Color.accent
              fontFamily: root.fontFamily
              iconSize: Style.font.bodySmall
              horizontalPadding: Style.space(6)
              verticalPadding: Style.space(4)
              onClicked: root.setTab(root.activeTab === "settings" ? (root.visibleModules[0] || "cpu") : "settings")
            }
          }
        }

        PanelSeparator { foreground: root.contentForeground }

        // Scrollable detail view area (clamped so large sensor/settings lists
        // stay comfortably on screen while compact tabs fit tightly).
        Flickable {
          id: bodyFlick
          width: parent.width
          readonly property real maxBodyHeight: Style.space(480)
          implicitHeight: Math.min(maxBodyHeight, Math.max(Style.space(80), viewContainer.implicitHeight))
          height: implicitHeight
          contentWidth: width
          contentHeight: viewContainer.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height

          Item {
            id: viewContainer
            width: bodyFlick.width
            implicitHeight: {
              if (cpuView.visible) return cpuView.implicitHeight
              if (gpuView.visible) return gpuView.implicitHeight
              if (ramView.visible) return ramView.implicitHeight
              if (diskView.visible) return diskView.implicitHeight
              if (netView.visible) return netView.implicitHeight
              if (sensorsView.visible) return sensorsView.implicitHeight
              if (settingsView.visible) return settingsView.implicitHeight
              return Style.space(80)
            }
            height: implicitHeight

            CpuView {
              id: cpuView
              visible: root.activeTab === "cpu"
              width: parent.width
              snapshot: root.snapshot
              history: root.history
              config: root.config
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
            }

            GpuView {
              id: gpuView
              visible: root.activeTab === "gpu"
              width: parent.width
              snapshot: root.snapshot
              history: root.history
              config: root.config
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
            }

            RamView {
              id: ramView
              visible: root.activeTab === "ram"
              width: parent.width
              snapshot: root.snapshot
              history: root.history
              config: root.config
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
            }

            DiskView {
              id: diskView
              visible: root.activeTab === "disk"
              width: parent.width
              snapshot: root.snapshot
              history: root.history
              config: root.config
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
            }

            NetworkView {
              id: netView
              visible: root.activeTab === "net"
              width: parent.width
              snapshot: root.snapshot
              history: root.history
              config: root.config
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
              onToggleNetworkMode: function(mode) {
                if (root.host) root.host.setOption("networkMode", mode)
              }
            }

            SensorsView {
              id: sensorsView
              visible: root.activeTab === "sensors"
              width: parent.width
              snapshot: root.snapshot
              history: root.history
              config: root.config
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
            }

            SettingsView {
              id: settingsView
              visible: root.activeTab === "settings"
              width: parent.width
              config: root.config
              shellSettings: root.shellSettings
              strings: strings
              foreground: root.contentForeground
              fontFamily: root.fontFamily
              onToggleModule: function(modId) { if (root.host) root.host.toggleModuleEnabled(modId) }
              onMoveModule: function(modId, delta) { if (root.host) root.host.moveModuleOrder(modId, delta) }
              onStyleChanged: function(modId, styleName) { if (root.host) root.host.setModuleStyle(modId, styleName) }
              onOptionChanged: function(key, val) { if (root.host) root.host.setOption(key, val) }
              onResetDefaults: if (root.host) root.host.resetConfigDefaults()
            }
          }
        }
      }
    }
  }
}
