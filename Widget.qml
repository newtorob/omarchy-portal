import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons as Commons

// Portal bar widget.
//
// Renders a crisp custom portal glyph (a source frame with a popped-out live
// slice) plus the active portal count. Supports both horizontal and vertical
// bars and adapts to light and dark Omarchy themes.
//
//   Left-click    open / close the glass marquee cutter
//   Right-click   dock or undock all portals (or quick-peel the active window)
//   Middle-click  close all active portals
Item {
  id: root

  property var bar: null
  property string moduleName: "newtorob.portal"
  property var settings: ({})

  readonly property bool isVertical: !!(bar && bar.vertical)
  readonly property bool showLabel: (settings && settings.showLabel !== undefined)
    ? settings.showLabel === true
    : true
  readonly property bool wantText: showLabel && !isVertical

  readonly property color fg: bar ? bar.foreground : Commons.Color.foreground
  readonly property color accentColor: Commons.Color.accent

  readonly property string statePath: Quickshell.env("HOME") + "/.local/state/omarchy-portal/state.json"
  readonly property int maxStateBytes: 4096

  property int portalCount: 0
  property int dockedCount: 0
  property int ghostCount: 0

  implicitWidth: isVertical ? (bar ? bar.barSize : 28) : Math.max(26, hRow.implicitWidth + 12)
  implicitHeight: isVertical ? Math.max(28, vCol.implicitHeight + 8) : (bar ? bar.barSize : 26)

  function clampInt(v, lo, hi) {
    var n = Math.floor(Number(v))
    if (!isFinite(n)) return lo
    return Math.max(lo, Math.min(hi, n))
  }

  function parseState(raw) {
    var text = String(raw || "")
    if (text.length === 0 || text.length >= root.maxStateBytes) {
      root.portalCount = 0
      root.dockedCount = 0
      root.ghostCount = 0
      return
    }
    try {
      var obj = JSON.parse(text)
      if (!obj || typeof obj !== "object") return
      root.portalCount = root.clampInt(obj.count, 0, 16)
      root.dockedCount = root.clampInt(obj.docked, 0, 16)
      root.ghostCount = root.clampInt(obj.ghost, 0, 16)
    } catch (e) {}
  }

  FileView {
    id: stateFile
    path: root.statePath
    watchChanges: true
    printErrors: false
    onLoaded: root.parseState(text())
    onFileChanged: reload()
  }

  // Fallback lightweight refresh in case state.json is created after startup.
  Timer {
    interval: 3000
    running: true
    repeat: true
    onTriggered: stateFile.reload()
  }

  function summonAction(action) {
    var id = root.moduleName !== "" ? root.moduleName : "newtorob.portal"
    if (!root.bar) return
    if (action === "toggle") {
      root.bar.run("omarchy-shell shell toggle " + id)
    } else {
      root.bar.run("omarchy-shell shell summon " + id + " '{\"action\":\"" + action + "\"}'")
    }
  }

  function tooltipText() {
    var lines = ["Portal"]
    if (root.portalCount > 0) {
      var parts = [root.portalCount + (root.portalCount === 1 ? " live portal" : " live portals")]
      if (root.dockedCount > 0) parts.push(root.dockedCount + " docked")
      if (root.ghostCount > 0) parts.push(root.ghostCount + " ghost")
      lines.push(parts.join("  ·  "))
      lines.push("Left-click: cut new portal")
      lines.push("Right-click: dock / undock all")
      lines.push("Middle-click: close all portals")
    } else {
      lines.push("Peel live cropped slices off any window")
      lines.push("Left-click: drag region to peel")
      lines.push("Right-click: quick-peel active window")
    }
    return lines.join("\n")
  }

  component PortalGlyph: Item {
    width: 14
    height: 14

    // Outer source window frame
    Rectangle {
      x: 0
      y: 2
      width: 10
      height: 10
      radius: 2.5
      color: "transparent"
      border.width: 1.3
      border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, root.portalCount > 0 ? 0.88 : 0.65)
    }

    // Popped-out floating portal card in upper-right corner
    Rectangle {
      x: 6
      y: 0
      width: 8
      height: 8
      radius: 2
      color: root.portalCount > 0 ? root.accentColor : root.fg
      opacity: root.portalCount > 0 ? 1.0 : 0.72

      SequentialAnimation on opacity {
        running: root.portalCount > 0
        loops: Animation.Infinite
        NumberAnimation { to: 0.52; duration: 1400; easing.type: Easing.InOutSine }
        NumberAnimation { to: 1.0; duration: 1400; easing.type: Easing.InOutSine }
      }
    }
  }

  // Horizontal bar layout
  Row {
    id: hRow
    visible: !root.isVertical
    anchors.centerIn: parent
    spacing: root.wantText ? 6 : 0

    PortalGlyph {
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      visible: root.wantText
      anchors.verticalCenter: parent.verticalCenter
      text: root.portalCount > 0 ? ("Portal · " + root.portalCount) : "Portal"
      textFormat: Text.PlainText
      color: root.fg
      opacity: root.portalCount > 0 ? 1.0 : 0.88
      font.family: bar ? bar.fontFamily : Commons.Style.font.menuFamily
      font.pixelSize: 12
      font.weight: root.portalCount > 0 ? Font.Medium : Font.Normal
    }
  }

  // Vertical bar layout (28px column)
  Column {
    id: vCol
    visible: root.isVertical
    anchors.centerIn: parent
    spacing: 2

    PortalGlyph {
      anchors.horizontalCenter: parent.horizontalCenter
    }

    Text {
      visible: root.portalCount > 0
      anchors.horizontalCenter: parent.horizontalCenter
      text: String(root.portalCount)
      textFormat: Text.PlainText
      color: root.accentColor
      font.family: bar ? bar.fontFamily : Commons.Style.font.menuFamily
      font.pixelSize: 10
      font.weight: Font.DemiBold
    }
  }

  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton

    onEntered: if (root.bar) root.bar.showTooltip(root, root.tooltipText())
    onExited: if (root.bar) root.bar.hideTooltip(root)

    onClicked: function (mouse) {
      if (mouse.button === Qt.MiddleButton) {
        if (root.portalCount > 0) root.summonAction("clear")
        return
      }
      if (mouse.button === Qt.RightButton) {
        if (root.portalCount > 0) root.summonAction("toggleDock")
        else root.summonAction("quick")
        return
      }
      root.summonAction("toggle")
    }
  }
}
