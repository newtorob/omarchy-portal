import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import QtQuick
import qs.Commons as Commons

// PortalOverlay — glass marquee cutter + live floating portal manager.
//
// Declares keepLoaded: true in manifest.json so active portals stay alive
// across workspace switches while `opened` tracks whether the marquee cutter
// is open.
//
// Summon payloads (JSON):
//   {} or {"action":"select"}     Open the interactive glass marquee cutter
//   {"action":"quick"}            Peel the active window into a compact PiP card
//   {"action":"toggleDock"}       Dock or undock all active portals
//   {"action":"unghost"}          Turn off click-through Ghost mode on all portals
//   {"action":"clear"}            Close all active portals
Item {
  id: root

  property var shell: null
  property var manifest: null

  property bool opened: false
  property bool selecting: false
  property string pendingAction: ""

  // Live portal tracking (id -> PortalCard QML object)
  property var _portalInstances: ({})
  property int _nextPortalId: 1
  property int portalCount: 0

  // Snapshot of Hyprland clients on the active monitor/workspace while selecting
  property var _clientsSnapshot: []
  property var _activeScreen: Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
  property real _monX: 0
  property real _monY: 0
  property int _activeWsId: -1

  readonly property string stateDir: Quickshell.env("HOME") + "/.local/state/omarchy-portal"
  readonly property string statePath: stateDir + "/state.json"
  readonly property int maxTitleChars: 120

  // ---- User settings read reactively from shell.barConfig ----
  readonly property var widgetSettings: {
    var cfg = root.shell && root.shell.barConfig ? root.shell.barConfig : null
    var layout = cfg && cfg.layout ? cfg.layout : null
    var sections = ["left", "center", "right"]
    var targetId = root.manifest && root.manifest.id ? String(root.manifest.id) : "newtorob.portal"
    if (layout) {
      for (var s = 0; s < sections.length; s++) {
        var arr = layout[sections[s]]
        if (!Array.isArray(arr)) continue
        for (var i = 0; i < arr.length; i++) {
          if (arr[i] && String(arr[i].id || "") === targetId) return arr[i]
        }
      }
    }
    return ({})
  }

  readonly property real defaultOpacity: {
    var v = Number(widgetSettings.defaultOpacity)
    if (!isFinite(v) || v <= 0) return 0.96
    return Math.max(0.40, Math.min(1.0, v / 100.0))
  }
  readonly property bool allowEdgeDock: widgetSettings.edgeDock !== undefined ? widgetSettings.edgeDock === true : true
  readonly property int maxPortals: {
    var v = Math.floor(Number(widgetSettings.maxPortals))
    return (isFinite(v) && v >= 1) ? Math.min(8, v) : 6
  }
  readonly property bool showOcr: widgetSettings.showOcr !== undefined ? widgetSettings.showOcr === true : true

  onAllowEdgeDockChanged: root._syncPortalPrefs()
  onShowOcrChanged: root._syncPortalPrefs()

  // ---- Bar clearance across all 4 edges (top / bottom / left / right) ----
  readonly property string barPosition: (root.shell && root.shell.bar && root.shell.bar.position)
    ? String(root.shell.bar.position) : "top"
  readonly property real barSize: (root.shell && root.shell.bar && !root.shell.bar.barHidden && root.shell.bar.barSize > 0)
    ? Number(root.shell.bar.barSize) : 0
  readonly property real barTop: barPosition === "top" ? barSize : 0
  readonly property real barBottom: barPosition === "bottom" ? barSize : 0
  readonly property real barLeft: barPosition === "left" ? barSize : 0
  readonly property real barRight: barPosition === "right" ? barSize : 0

  onBarTopChanged: root._syncPortalPrefs()
  onBarBottomChanged: root._syncPortalPrefs()
  onBarLeftChanged: root._syncPortalPrefs()
  onBarRightChanged: root._syncPortalPrefs()

  // ---- Theme tokens ----
  readonly property color bgColor: Commons.Color.menu.background
  readonly property color fgColor: Commons.Color.menu.text
  readonly property color accentColor: Commons.Color.accent
  readonly property string uiFont: Commons.Style.font.menuFamily

  // Atomic local state writer (no shell invocation)
  FileView {
    id: stateWriter
    path: root.statePath
    atomicWrites: true
    printErrors: false
  }

  // -------------------------------------------------------------------------
  // Lifecycle — Omarchy shell overlay contract
  // -------------------------------------------------------------------------

  function open(payloadJson) {
    var action = "select"
    if (payloadJson && String(payloadJson).trim() !== "") {
      try {
        var obj = JSON.parse(String(payloadJson))
        if (obj && typeof obj === "object" && obj.action) action = String(obj.action)
      } catch (e) {}
    }

    if (action === "clear") {
      root.clearAllPortals()
      root.cancelSelector()
      return
    }
    if (action === "toggleDock") {
      root.toggleDockAll()
      root.cancelSelector()
      return
    }
    if (action === "unghost") {
      root.unghostAll()
      root.cancelSelector()
      return
    }

    root.pendingAction = action
    root.refreshContextAndRun()
  }

  function close() {
    root.cancelSelector()
  }

  function cancelSelector() {
    root.selecting = false
    root.opened = false
    root.pendingAction = ""
    selectorCanvas.resetSelection()
  }

  Component.onCompleted: {
    Quickshell.execDetached(["mkdir", "-p", "-m", "700", root.stateDir])
    initStateTimer.start()
  }

  Timer {
    id: initStateTimer
    interval: 150
    onTriggered: root.syncStateFile()
  }

  Component.onDestruction: {
    root.clearAllPortals()
  }

  // -------------------------------------------------------------------------
  // Hyprland window snapshot & Wayland toplevel lookup
  // -------------------------------------------------------------------------

  function normAddr(a) {
    return String(a || "").toLowerCase().replace(/^0x/, "")
  }

  function clampText(s) {
    return String(s === undefined || s === null ? "" : s).substring(0, root.maxTitleChars)
  }

  function resolveScreenForMonitor(monName) {
    var screens = Quickshell.screens
    for (var i = 0; i < screens.length; i++) {
      if (screens[i] && screens[i].name === monName) return screens[i]
    }
    return screens.length > 0 ? screens[0] : null
  }

  function refreshContextAndRun() {
    Hyprland.refreshToplevels()
    Hyprland.refreshMonitors()

    var mon = Hyprland.focusedMonitor
    if (mon) {
      root._monX = mon.x || 0
      root._monY = mon.y || 0
      root._activeScreen = root.resolveScreenForMonitor(mon.name)
    } else if (Quickshell.screens.length > 0) {
      root._monX = 0
      root._monY = 0
      root._activeScreen = Quickshell.screens[0]
    }

    var ws = Hyprland.focusedWorkspace
    root._activeWsId = ws ? ws.id : -1

    if (clientsProc.running) clientsProc.running = false
    clientsProc.running = true
  }

  Process {
    id: clientsProc
    command: ["hyprctl", "clients", "-j"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var list = []
        var raw = String(text || "").trim()
        if (raw !== "") {
          try {
            var parsed = JSON.parse(raw)
            if (Array.isArray(parsed)) list = parsed
          } catch (e) {}
        }
        root._onClientsSnapshot(list)
      }
    }
  }

  function _onClientsSnapshot(allClients) {
    if (!Array.isArray(allClients) || allClients.length === 0) {
      allClients = []
      var vals = Hyprland.toplevels.values
      for (var k = 0; k < vals.length; k++) {
        var ht = vals[k]
        if (ht && ht.lastIpcObject) allClients.push(ht.lastIpcObject)
      }
    }

    var visible = []
    for (var i = 0; i < allClients.length; i++) {
      var c = allClients[i]
      if (!c || !c.mapped || c.hidden) continue
      if (root._activeWsId !== -1 && c.workspace && c.workspace.id !== root._activeWsId) continue
      if (!Array.isArray(c.at) || !Array.isArray(c.size)) continue
      if (c.size[0] < 16 || c.size[1] < 16) continue
      visible.push({
        address: String(c.address || ""),
        norm: root.normAddr(c.address),
        appClass: root.clampText(c.class || c.initialClass || "window"),
        title: root.clampText(c.title || ""),
        x: Number(c.at[0]) - root._monX,
        y: Number(c.at[1]) - root._monY,
        w: Number(c.size[0]),
        h: Number(c.size[1]),
        floating: c.floating === true,
        fullscreen: Number(c.fullscreen || 0) > 0,
        focusHistoryID: Number(c.focusHistoryID !== undefined ? c.focusHistoryID : 999)
      })
    }

    visible.sort(function (a, b) {
      if (a.fullscreen !== b.fullscreen) return a.fullscreen ? -1 : 1
      if (a.floating !== b.floating) return a.floating ? -1 : 1
      return a.focusHistoryID - b.focusHistoryID
    })

    root._clientsSnapshot = visible

    var act = root.pendingAction
    root.pendingAction = ""

    if (act === "quick") {
      root.spawnQuickPortal()
    } else {
      selectorCanvas.resetSelection()
      root.selecting = true
      root.opened = true
    }
  }

  function findWaylandToplevel(client) {
    if (!client) return null
    var targetNorm = root.normAddr(client.address)
    var hyprList = Hyprland.toplevels.values
    for (var i = 0; i < hyprList.length; i++) {
      var ht = hyprList[i]
      if (!ht) continue
      if (root.normAddr(ht.address) === targetNorm && ht.wayland)
        return ht.wayland
    }
    var wlList = ToplevelManager.toplevels.values
    var best = null
    for (var j = 0; j < wlList.length; j++) {
      var wt = wlList[j]
      if (!wt) continue
      if (wt.title === client.title) return wt
      if (wt.appId && client.appClass && wt.appId.toLowerCase() === client.appClass.toLowerCase())
        best = wt
    }
    return best || ToplevelManager.activeToplevel
  }

  function findBestClientForRect(rx, ry, rw, rh) {
    var bestClient = null
    var bestArea = 0
    for (var i = 0; i < root._clientsSnapshot.length; i++) {
      var c = root._clientsSnapshot[i]
      var ix1 = Math.max(rx, c.x)
      var iy1 = Math.max(ry, c.y)
      var ix2 = Math.min(rx + rw, c.x + c.w)
      var iy2 = Math.min(ry + rh, c.y + c.h)
      var area = Math.max(0, ix2 - ix1) * Math.max(0, iy2 - iy1)
      if (area <= 0) continue
      if (c.floating && area >= rw * rh * 0.4) return c
      if (area > bestArea) {
        bestArea = area
        bestClient = c
      }
    }
    return bestClient
  }

  function findClientAtPoint(px, py) {
    for (var i = 0; i < root._clientsSnapshot.length; i++) {
      var c = root._clientsSnapshot[i]
      if (px >= c.x && px <= c.x + c.w && py >= c.y && py <= c.y + c.h)
        return c
    }
    return null
  }

  function setRenderUnfocused(addr, enabled) {
    var clean = root.normAddr(addr)
    if (clean === "") return
    Hyprland.dispatch(
      'hl.dsp.window.set_prop({ prop = "render_unfocused", value = "'
      + (enabled ? "1" : "0")
      + '", window = "address:0x' + clean + '" })'
    )
  }

  function focusSourceWindow(card, addr) {
    if (card && card.waylandToplevel) {
      card.waylandToplevel.activate()
      return
    }
    var clean = root.normAddr(addr)
    if (clean === "") return
    Hyprland.dispatch('hl.dsp.focus({ window = "address:0x' + clean + '" })')
  }

  // -------------------------------------------------------------------------
  // Spawning & Managing Portals
  // -------------------------------------------------------------------------

  function _syncPortalPrefs() {
    var ids = Object.keys(root._portalInstances)
    for (var i = 0; i < ids.length; i++) {
      var c = root._portalInstances[ids[i]]
      if (!c) continue
      c.allowEdgeDock = root.allowEdgeDock
      c.showOcr = root.showOcr
      c.barTop = root.barTop
      c.barBottom = root.barBottom
      c.barLeft = root.barLeft
      c.barRight = root.barRight
    }
  }

  function recomputeDockSlots() {
    var ids = Object.keys(root._portalInstances)
      .map(function (k) { return Number(k) })
      .sort(function (a, b) { return a - b })
    var leftCards = []
    var rightCards = []
    for (var i = 0; i < ids.length; i++) {
      var c = root._portalInstances[ids[i]]
      if (!c) continue
      if (c.dockSide === "left") leftCards.push(c)
      else if (c.dockSide === "right") rightCards.push(c)
      else {
        c.dockSlotIndex = 0
        c.dockSlotCount = 1
      }
    }
    for (var l = 0; l < leftCards.length; l++) {
      leftCards[l].dockSlotIndex = l
      leftCards[l].dockSlotCount = leftCards.length
    }
    for (var r = 0; r < rightCards.length; r++) {
      rightCards[r].dockSlotIndex = r
      rightCards[r].dockSlotCount = rightCards.length
    }
  }

  function spawnPortalFromRect(client, rx, ry, rw, rh, opts) {
    if (!client) return false
    var wl = root.findWaylandToplevel(client)
    if (!wl) return false

    var ids = Object.keys(root._portalInstances)
      .map(function (k) { return Number(k) })
      .sort(function (a, b) { return a - b })
    while (ids.length >= root.maxPortals) {
      var oldest = ids.shift()
      root.destroyPortal(oldest)
    }

    var ix1 = Math.max(rx, client.x)
    var iy1 = Math.max(ry, client.y)
    var ix2 = Math.min(rx + rw, client.x + client.w)
    var iy2 = Math.min(ry + rh, client.y + client.h)
    var cw = Math.max(24, ix2 - ix1)
    var ch = Math.max(24, iy2 - iy1)

    var cropX = Math.max(0, Math.min(0.95, (ix1 - client.x) / Math.max(1, client.w)))
    var cropY = Math.max(0, Math.min(0.95, (iy1 - client.y) / Math.max(1, client.h)))
    var cropW = Math.max(0.05, Math.min(1.0 - cropX, cw / Math.max(1, client.w)))
    var cropH = Math.max(0.05, Math.min(1.0 - cropY, ch / Math.max(1, client.h)))

    var screenW = root._activeScreen ? root._activeScreen.width : 1920
    var screenH = root._activeScreen ? root._activeScreen.height : 1200
    var usableW = Math.max(320, screenW - root.barLeft - root.barRight)
    var usableH = Math.max(240, screenH - root.barTop - root.barBottom)

    var targetW = (opts && opts.targetW) ? opts.targetW : Math.min(Math.max(cw, 220), usableW * 0.65)
    var aspect = cw / Math.max(1, ch)
    var targetH = (opts && opts.targetH) ? opts.targetH : (targetW / aspect)
    if (targetH > usableH * 0.65) {
      targetH = usableH * 0.65
      targetW = targetH * aspect
    }

    var minX = root.barLeft + 10
    var maxX = Math.max(minX, screenW - root.barRight - targetW - 10)
    var minY = root.barTop + 10
    var maxY = Math.max(minY, screenH - root.barBottom - targetH - 10)

    var targetX = (opts && opts.targetX !== undefined)
      ? opts.targetX : Math.max(minX, Math.min(maxX, ix1))
    var targetY = (opts && opts.targetY !== undefined)
      ? opts.targetY : Math.max(minY, Math.min(maxY, iy1 - 12))

    if (client.address !== "") {
      root.setRenderUnfocused(client.address, true)
    }

    var id = root._nextPortalId++
    var card = portalCardComponent.createObject(root, {
      portalId: id,
      screen: root._activeScreen,
      windowAddress: client.address,
      appClass: client.appClass,
      windowTitle: client.title,
      waylandToplevel: wl,
      allowEdgeDock: root.allowEdgeDock,
      showOcr: root.showOcr,
      stateDir: root.stateDir,
      cardOpacity: root.defaultOpacity,
      barTop: root.barTop,
      barBottom: root.barBottom,
      barLeft: root.barLeft,
      barRight: root.barRight,
      cropX: cropX,
      cropY: cropY,
      cropW: cropW,
      cropH: cropH,
      spawnX: ix1,
      spawnY: iy1,
      spawnW: cw,
      spawnH: ch,
      targetX: targetX,
      targetY: targetY,
      targetW: targetW,
      targetH: targetH
    })

    if (!card) return false
    var next = ({})
    for (var k in root._portalInstances) next[k] = root._portalInstances[k]
    next[id] = card
    root._portalInstances = next
    root.portalCount = Object.keys(next).length
    root.recomputeDockSlots()
    root.syncStateFile()
    return true
  }

  function spawnQuickPortal() {
    if (root._clientsSnapshot.length === 0) return
    var c = root._clientsSnapshot[0]
    var screenW = root._activeScreen ? root._activeScreen.width : 1920
    var screenH = root._activeScreen ? root._activeScreen.height : 1200
    var dstW = 440
    var dstH = Math.round(dstW * (c.h / Math.max(1, c.w)))
    if (dstH > 320) { dstH = 320; dstW = Math.round(dstH * (c.w / Math.max(1, c.h))) }
    var offset = (root.portalCount % 4) * 24
    root.spawnPortalFromRect(c, c.x, c.y, c.w, c.h, {
      targetW: dstW,
      targetH: dstH,
      targetX: Math.max(root.barLeft + 16, screenW - root.barRight - dstW - 24 - offset),
      targetY: Math.max(root.barTop + 16, screenH - root.barBottom - dstH - 24 - offset)
    })
  }

  function destroyPortal(id) {
    var card = root._portalInstances[id]
    if (!card) return
    var addr = card.windowAddress

    var next = ({})
    var stillWatchingAddr = false
    for (var k in root._portalInstances) {
      if (Number(k) === Number(id)) continue
      next[k] = root._portalInstances[k]
      if (addr !== "" && root.normAddr(next[k].windowAddress) === root.normAddr(addr))
        stillWatchingAddr = true
    }
    root._portalInstances = next
    root.portalCount = Object.keys(next).length

    card.destroy()

    if (addr !== "" && !stillWatchingAddr) {
      root.setRenderUnfocused(addr, false)
    }
    root.recomputeDockSlots()
    root.syncStateFile()
  }

  function clearAllPortals() {
    var ids = Object.keys(root._portalInstances)
    for (var i = 0; i < ids.length; i++) {
      root.destroyPortal(Number(ids[i]))
    }
  }

  function toggleDockAll() {
    var ids = Object.keys(root._portalInstances)
    if (ids.length === 0) return
    var anyUndocked = false
    for (var i = 0; i < ids.length; i++) {
      if (root._portalInstances[ids[i]].dockSide === "") {
        anyUndocked = true
        break
      }
    }
    var sw = root._activeScreen ? root._activeScreen.width : 1920
    for (var j = 0; j < ids.length; j++) {
      var card = root._portalInstances[ids[j]]
      if (anyUndocked) {
        var cx = card.floatX + card.activeW / 2
        card.dockSide = cx < sw / 2 ? "left" : "right"
        card.dockHovered = false
      } else {
        card.dockSide = ""
        card.dockHovered = false
      }
    }
    root.recomputeDockSlots()
    root.syncStateFile()
  }

  function unghostAll() {
    var ids = Object.keys(root._portalInstances)
    for (var i = 0; i < ids.length; i++) {
      root._portalInstances[ids[i]].ghostMode = false
    }
    root.syncStateFile()
  }

  function syncStateFile() {
    var docked = 0
    var ghost = 0
    var ids = Object.keys(root._portalInstances)
    for (var i = 0; i < ids.length; i++) {
      var c = root._portalInstances[ids[i]]
      if (!c) continue
      if (c.dockSide !== "") docked++
      if (c.ghostMode) ghost++
    }
    stateWriter.setText(JSON.stringify({
      count: ids.length,
      docked: docked,
      ghost: ghost
    }))
  }

  Component {
    id: portalCardComponent

    PortalCard {
      id: portalDelegate
      onRequestClose: function (pid) { root.destroyPortal(pid) }
      onRequestFocusSource: function (addr) {
        root.focusSourceWindow(portalDelegate, addr)
      }
      onRequestNewPortal: {
        root.open('{"action":"select"}')
      }
      onStateUpdated: {
        root.recomputeDockSlots()
        root.syncStateFile()
      }
    }
  }

  // -------------------------------------------------------------------------
  // Full-Screen Interactive Glass Marquee Cutter
  // -------------------------------------------------------------------------

  PanelWindow {
    id: selectorWindow
    screen: root._activeScreen
    visible: root.selecting

    WlrLayershell.namespace: "omarchy-portal-selector"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.selecting ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore
    color: "transparent"
    anchors { top: true; bottom: true; left: true; right: true }

    FocusScope {
      id: selectorCanvas
      anchors.fill: parent
      focus: root.selecting

      property bool dragging: false
      property real startX: 0
      property real startY: 0
      property real curX: 0
      property real curY: 0
      property var hoveredClient: null

      readonly property real selX: Math.min(startX, curX)
      readonly property real selY: Math.min(startY, curY)
      readonly property real selW: Math.abs(curX - startX)
      readonly property real selH: Math.abs(curY - startY)
      readonly property bool hasMarquee: dragging && selW >= 14 && selH >= 14

      readonly property var activeTarget: hasMarquee
        ? root.findBestClientForRect(selX, selY, selW, selH)
        : hoveredClient

      function resetSelection() {
        dragging = false
        startX = 0
        startY = 0
        curX = 0
        curY = 0
        hoveredClient = null
      }

      Keys.onPressed: function (event) {
        if (event.key === Qt.Key_Escape) {
          root.cancelSelector()
          event.accepted = true
        }
      }

      // ---- 4-part cutout scrim: leaves the marquee interior 100% crystal clear ----
      readonly property color veilColor: Qt.rgba(0, 0, 0, selectorCanvas.hasMarquee ? 0.44 : 0.28)

      Rectangle {
        x: 0; y: 0
        width: parent.width
        height: selectorCanvas.hasMarquee ? selectorCanvas.selY : parent.height
        color: selectorCanvas.veilColor
      }
      Rectangle {
        visible: selectorCanvas.hasMarquee
        x: 0; y: selectorCanvas.selY + selectorCanvas.selH
        width: parent.width
        height: Math.max(0, parent.height - y)
        color: selectorCanvas.veilColor
      }
      Rectangle {
        visible: selectorCanvas.hasMarquee
        x: 0; y: selectorCanvas.selY
        width: selectorCanvas.selX
        height: selectorCanvas.selH
        color: selectorCanvas.veilColor
      }
      Rectangle {
        visible: selectorCanvas.hasMarquee
        x: selectorCanvas.selX + selectorCanvas.selW; y: selectorCanvas.selY
        width: Math.max(0, parent.width - x)
        height: selectorCanvas.selH
        color: selectorCanvas.veilColor
      }

      // ---- Hovered window silhouette highlight (before dragging) ----
      Rectangle {
        visible: !selectorCanvas.hasMarquee && selectorCanvas.hoveredClient !== null
        x: selectorCanvas.hoveredClient ? selectorCanvas.hoveredClient.x + 2 : 0
        y: selectorCanvas.hoveredClient ? selectorCanvas.hoveredClient.y + 2 : 0
        width: selectorCanvas.hoveredClient ? Math.max(0, selectorCanvas.hoveredClient.w - 4) : 0
        height: selectorCanvas.hoveredClient ? Math.max(0, selectorCanvas.hoveredClient.h - 4) : 0
        radius: 12
        color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.06)
        border.width: 2
        border.color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.72)

        Behavior on x { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }
        Behavior on y { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }
        Behavior on width { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }
        Behavior on height { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }
      }

      // ---- Active glass marquee viewfinder ----
      Item {
        id: marqueeBox
        visible: selectorCanvas.hasMarquee
        x: selectorCanvas.selX
        y: selectorCanvas.selY
        width: selectorCanvas.selW
        height: selectorCanvas.selH

        Rectangle {
          anchors.fill: parent
          radius: 10
          color: "transparent"
          border.width: 2
          border.color: root.accentColor
        }

        // Subtle rule-of-thirds laser guides inside cutout
        Rectangle {
          x: parent.width / 3; y: 8; width: 1; height: Math.max(0, parent.height - 16)
          color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.22)
        }
        Rectangle {
          x: parent.width * 2 / 3; y: 8; width: 1; height: Math.max(0, parent.height - 16)
          color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.22)
        }
        Rectangle {
          x: 8; y: parent.height / 3; width: Math.max(0, parent.width - 16); height: 1
          color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.22)
        }
        Rectangle {
          x: 8; y: parent.height * 2 / 3; width: Math.max(0, parent.width - 16); height: 1
          color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.22)
        }

        // 4 bright L-shaped corner reticles
        readonly property int rLen: 14
        readonly property int rThick: 3
        Rectangle { x: -1; y: -1; width: marqueeBox.rLen; height: marqueeBox.rThick; radius: 1; color: root.fgColor }
        Rectangle { x: -1; y: -1; width: marqueeBox.rThick; height: marqueeBox.rLen; radius: 1; color: root.fgColor }
        Rectangle { x: parent.width - marqueeBox.rLen + 1; y: -1; width: marqueeBox.rLen; height: marqueeBox.rThick; radius: 1; color: root.fgColor }
        Rectangle { x: parent.width - marqueeBox.rThick + 1; y: -1; width: marqueeBox.rThick; height: marqueeBox.rLen; radius: 1; color: root.fgColor }
        Rectangle { x: -1; y: parent.height - marqueeBox.rThick + 1; width: marqueeBox.rLen; height: marqueeBox.rThick; radius: 1; color: root.fgColor }
        Rectangle { x: -1; y: parent.height - marqueeBox.rLen + 1; width: marqueeBox.rThick; height: marqueeBox.rLen; radius: 1; color: root.fgColor }
        Rectangle { x: parent.width - marqueeBox.rLen + 1; y: parent.height - marqueeBox.rThick + 1; width: marqueeBox.rLen; height: marqueeBox.rThick; radius: 1; color: root.fgColor }
        Rectangle { x: parent.width - marqueeBox.rThick + 1; y: parent.height - marqueeBox.rLen + 1; width: marqueeBox.rThick; height: marqueeBox.rLen; radius: 1; color: root.fgColor }
      }

      // ---- Floating live dimension & source badge near the marquee ----
      Rectangle {
        visible: selectorCanvas.hasMarquee
        x: Math.max(12, Math.min(parent.width - width - 12, selectorCanvas.selX + (selectorCanvas.selW - width) / 2))
        y: (selectorCanvas.selY + selectorCanvas.selH + 44 < parent.height)
          ? (selectorCanvas.selY + selectorCanvas.selH + 10)
          : Math.max(root.barTop + 14, selectorCanvas.selY - 38)
        width: dimText.implicitWidth + 22
        height: 28
        radius: 9
        color: Qt.rgba(root.bgColor.r, root.bgColor.g, root.bgColor.b, 0.92)
        border.width: 1
        border.color: root.accentColor

        Text {
          id: dimText
          anchors.centerIn: parent
          text: Math.round(selectorCanvas.selW) + " × " + Math.round(selectorCanvas.selH) + " px"
            + (selectorCanvas.activeTarget ? ("  ·  " + selectorCanvas.activeTarget.appClass) : "")
            + "  ·  Release to peel live"
          textFormat: Text.PlainText
          color: root.fgColor
          font.family: root.uiFont
          font.pixelSize: 12
          font.weight: Font.Medium
        }
      }

      // ---- Top-center glass instruction pill ----
      Rectangle {
        anchors.top: parent.top
        anchors.topMargin: root.barTop + 16
        anchors.horizontalCenter: parent.horizontalCenter
        width: bannerRow.implicitWidth + 28
        height: 36
        radius: 12
        color: Qt.rgba(root.bgColor.r, root.bgColor.g, root.bgColor.b, 0.90)
        border.width: 1
        border.color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.65)
        opacity: selectorCanvas.hasMarquee ? 0.35 : 1.0
        Behavior on opacity { NumberAnimation { duration: 150 } }

        Row {
          id: bannerRow
          anchors.centerIn: parent
          spacing: 10

          Rectangle {
            width: 8
            height: 8
            radius: 4
            anchors.verticalCenter: parent.verticalCenter
            color: root.accentColor
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: selectorCanvas.hoveredClient
              ? ("PORTAL  ·  " + selectorCanvas.hoveredClient.appClass + "  ·  Drag a slice to peel live, or click for full window  ·  Esc cancel")
              : "PORTAL  ·  Drag over any window region to peel it live  ·  Esc / Right-click cancel"
            textFormat: Text.PlainText
            color: root.fgColor
            font.family: root.uiFont
            font.pixelSize: 12
            font.weight: Font.Medium
          }
        }
      }

      // ---- Full-screen pointer capture for marquee drawing ----
      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        cursorShape: Qt.CrossCursor

        onPositionChanged: function (mouse) {
          if (selectorCanvas.dragging) {
            selectorCanvas.curX = mouse.x
            selectorCanvas.curY = mouse.y
          } else {
            selectorCanvas.hoveredClient = root.findClientAtPoint(mouse.x, mouse.y)
          }
        }

        onPressed: function (mouse) {
          if (mouse.button === Qt.RightButton) {
            root.cancelSelector()
            return
          }
          if (mouse.button !== Qt.LeftButton) return
          selectorCanvas.dragging = true
          selectorCanvas.startX = mouse.x
          selectorCanvas.startY = mouse.y
          selectorCanvas.curX = mouse.x
          selectorCanvas.curY = mouse.y
        }

        onReleased: function (mouse) {
          if (mouse.button !== Qt.LeftButton || !selectorCanvas.dragging) return
          selectorCanvas.curX = mouse.x
          selectorCanvas.curY = mouse.y

          var rx = selectorCanvas.selX
          var ry = selectorCanvas.selY
          var rw = selectorCanvas.selW
          var rh = selectorCanvas.selH
          var clickMode = (rw < 14 || rh < 14)

          var target = clickMode
            ? root.findClientAtPoint(mouse.x, mouse.y)
            : root.findBestClientForRect(rx, ry, rw, rh)

          root.cancelSelector()

          if (!target) return

          if (clickMode) {
            var sw = root._activeScreen ? root._activeScreen.width : 1920
            var sh = root._activeScreen ? root._activeScreen.height : 1200
            var dstW = 440
            var dstH = Math.round(dstW * (target.h / Math.max(1, target.w)))
            if (dstH > 320) { dstH = 320; dstW = Math.round(dstH * (target.w / Math.max(1, target.h))) }
            var offset = (root.portalCount % 4) * 24
            root.spawnPortalFromRect(target, target.x, target.y, target.w, target.h, {
              targetW: dstW,
              targetH: dstH,
              targetX: Math.max(root.barLeft + 16, sw - root.barRight - dstW - 28 - offset),
              targetY: Math.max(root.barTop + 16, sh - root.barBottom - dstH - 28 - offset)
            })
          } else {
            root.spawnPortalFromRect(target, rx, ry, rw, rh, {})
          }
        }
      }
    }
  }
}
