import QtQuick
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Widgets
import qs.Commons as Commons

// PortalCard — a single floating live cropped window portal.
//
// Hosted inside a fixed full-screen transparent PanelWindow on WlrLayer.Overlay
// with a tight reactive Region mask so:
//   1. The Wayland surface never resizes during drags or animations.
//   2. Only the floating portal card (or collapsed edge tab) intercepts mouse
//      input; the rest of the desktop stays 100% click-through.
//   3. In Ghost mode, the entire live portal becomes click-through except for a
//      small corner un-ghost badge.
PanelWindow {
  id: panelWin

  // ---- injected identity & source ----
  property int portalId: 0
  property string windowAddress: ""
  property string appClass: ""
  property string windowTitle: ""
  property var waylandToplevel: null
  property bool allowEdgeDock: true
  property bool showOcr: true
  property string stateDir: Quickshell.env("HOME") + "/.local/state/omarchy-portal"

  // Live bar clearance along all 4 edges (injected from PortalOverlay)
  property real barTop: 26
  property real barBottom: 0
  property real barLeft: 0
  property real barRight: 0

  // Auto-staggered dock slot along the docked screen edge
  property int dockSlotIndex: 0
  property int dockSlotCount: 1

  // Normalized crop rectangle inside the source window (0..1)
  property real cropX: 0.0
  property real cropY: 0.0
  property real cropW: 1.0
  property real cropH: 1.0

  // Initial peel-off geometry and landing geometry (screen-local logical px)
  property real spawnX: 120
  property real spawnY: 120
  property real spawnW: 420
  property real spawnH: 260
  property real targetX: 120
  property real targetY: 108
  property real targetW: 420
  property real targetH: 260

  // ---- live floating state ----
  property real floatX: spawnX
  property real floatY: spawnY
  property real floatW: spawnW
  property real floatH: spawnH
  property real baseW: Math.max(120, targetW)
  property real cardOpacity: 0.96

  property bool frozen: false
  property bool ghostMode: false
  property bool peekingFull: false
  property string dockSide: ""          // "" | "left" | "right"
  property bool dockHovered: false
  property bool sourceClosed: false

  property bool dragging: false
  property bool resizing: false
  property string edgeMagnetPreview: "" // "" | "left" | "right"
  property string hoveredHint: ""

  property real spawnScale: 0.93
  property real spawnFlash: 1.0
  property bool closingAnim: false

  property string toastText: ""
  property bool toastVisible: false

  // Clipboard / OCR temporary capture path (deleted immediately after copy)
  property string _pendingClipPath: ""
  property bool _ocrBusy: false
  readonly property int maxOcrChars: 65536

  signal requestClose(int portalId)
  signal requestFocusSource(string windowAddress)
  signal requestNewPortal()
  signal stateUpdated()

  // ---- theme tokens (dark & light theme adaptive) ----
  readonly property color bgColor: Commons.Color.menu.background
  readonly property color fgColor: Commons.Color.menu.text
  readonly property color accentColor: Commons.Color.accent
  readonly property color urgentColor: Commons.Color.urgent
  readonly property bool isLightTheme: (bgColor.r * 0.299 + bgColor.g * 0.587 + bgColor.b * 0.114) > 0.5
  readonly property color frozenColor: isLightTheme ? "#0284c7" : "#7dcfff"
  readonly property string uiFont: Commons.Style.font.menuFamily

  // ---- PanelWindow configuration ----
  visible: true
  WlrLayershell.namespace: "omarchy-portal-card-" + portalId
  WlrLayershell.layer: WlrLayer.Overlay
  WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
  exclusionMode: ExclusionMode.Ignore
  color: "transparent"
  anchors { top: true; bottom: true; left: true; right: true }

  // ---- geometry calculations ----
  readonly property bool isDocked: dockSide !== ""
  readonly property bool isCollapsedTab: isDocked && !dockHovered && !dragging && !resizing
  readonly property real dockTabW: 14
  readonly property real dockTabH: 74
  readonly property real dockTabGap: 10

  readonly property real sourceAspect: (scv.sourceSize.width > 0 && scv.sourceSize.height > 0)
    ? (scv.sourceSize.width / scv.sourceSize.height)
    : (16.0 / 10.0)

  readonly property real cropAspect: Math.max(0.25, Math.min(4.5, floatW / Math.max(1, floatH)))

  readonly property real activeW: {
    if (!peekingFull) return floatW
    var maxW = Math.min(720, Math.max(360, (panelWin.width - panelWin.barLeft - panelWin.barRight) * 0.48))
    var maxH = Math.min(640, Math.max(320, (panelWin.height - panelWin.barTop - panelWin.barBottom) * 0.58))
    var w = Math.min(maxW, Math.max(floatW * 1.15, 460))
    var h = w / Math.max(0.3, sourceAspect)
    if (h > maxH) {
      h = maxH
      w = h * sourceAspect
    }
    return w
  }
  readonly property real activeH: {
    if (!peekingFull) return floatH
    return Math.max(160, activeW / Math.max(0.3, sourceAspect))
  }

  function clampVal(v, lo, hi) {
    return Math.max(lo, Math.min(hi, v))
  }

  readonly property real renderW: isCollapsedTab ? dockTabW : activeW
  readonly property real renderH: isCollapsedTab ? dockTabH : activeH

  readonly property real renderX: {
    var sw = Math.max(320, panelWin.width)
    var minX = panelWin.barLeft + 6
    var maxX = Math.max(minX, sw - panelWin.barRight - renderW - 6)
    if (isCollapsedTab) {
      return dockSide === "left" ? panelWin.barLeft : (sw - panelWin.barRight - dockTabW)
    }
    if (isDocked && dockHovered && !dragging) {
      return dockSide === "left" ? (panelWin.barLeft + 12) : (sw - panelWin.barRight - renderW - 12)
    }
    return clampVal(floatX, minX, maxX)
  }

  readonly property real renderY: {
    var sh = Math.max(240, panelWin.height)
    var minY = panelWin.barTop + 6
    var maxY = Math.max(minY, sh - panelWin.barBottom - renderH - 6)
    if (isCollapsedTab) {
      var count = Math.max(1, panelWin.dockSlotCount)
      var totalH = count * dockTabH + (count - 1) * dockTabGap
      var usableH = Math.max(dockTabH, sh - panelWin.barTop - panelWin.barBottom)
      var startY = panelWin.barTop + (usableH - totalH) / 2
      return clampVal(startY + panelWin.dockSlotIndex * (dockTabH + dockTabGap), minY, maxY)
    }
    return clampVal(floatY, minY, maxY)
  }

  // Effective normalized crop (smoothly morphs to 0,0,1,1 when peeking full window)
  property real effCropX: peekingFull ? 0.0 : cropX
  property real effCropY: peekingFull ? 0.0 : cropY
  property real effCropW: peekingFull ? 1.0 : cropW
  property real effCropH: peekingFull ? 1.0 : cropH

  Behavior on effCropX { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }
  Behavior on effCropY { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }
  Behavior on effCropW { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }
  Behavior on effCropH { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }

  // ---- reactive Wayland input mask ----
  mask: Region { item: maskHitbox }

  // ---- Copy Image & OCR helpers ----
  function copyPortalImage() {
    if (!scv.hasContent) {
      panelWin.showToast("Waiting for live frame…")
      return
    }
    var clipPath = panelWin.stateDir + "/clip-" + panelWin.portalId + "-" + Date.now() + ".png"
    cropViewport.grabToImage(function (result) {
      if (!result || !result.saveToFile(clipPath)) {
        panelWin.showToast("Could not capture portal")
        return
      }
      // Symlink-safe copy into Wayland clipboard followed by immediate cleanup.
      Quickshell.execDetached([
        "sh", "-c",
        'test ! -L "$1" && wl-copy --type image/png < "$1"; rm -f -- "$1"',
        "portal-copy-img",
        clipPath
      ])
      panelWin.showToast("Copied portal image")
    })
  }

  function copyPortalOcr() {
    if (panelWin._ocrBusy) return
    if (!scv.hasContent) {
      panelWin.showToast("Waiting for live frame…")
      return
    }
    var clipPath = panelWin.stateDir + "/ocr-" + panelWin.portalId + "-" + Date.now() + ".png"
    panelWin._ocrBusy = true
    panelWin.showToast("Reading text (OCR)…", 2500)
    cropViewport.grabToImage(function (result) {
      if (!result || !result.saveToFile(clipPath)) {
        panelWin._ocrBusy = false
        panelWin.showToast("Could not capture portal")
        return
      }
      panelWin._pendingClipPath = clipPath
      ocrProc.command = ["tesseract", clipPath, "stdout", "--psm", "6"]
      ocrProc.running = true
    })
  }

  // Send extracted OCR text over stdin, never process arguments or environment,
  // so sensitive text from screen regions is never exposed to local process
  // inspection.
  function copyTextViaStdin(raw) {
    if (wlCopyTextProc.running) wlCopyTextProc.running = false
    wlCopyTextProc.pendingText = raw
    wlCopyTextProc.stdinEnabled = true
    wlCopyTextProc.running = true
  }

  Process {
    id: wlCopyTextProc
    property string pendingText: ""
    command: ["wl-copy", "--type", "text/plain;charset=utf-8"]
    stdinEnabled: true
    onStarted: {
      write(pendingText)
      pendingText = ""
      stdinEnabled = false
    }
    onExited: {
      pendingText = ""
    }
  }

  Process {
    id: ocrProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").substring(0, panelWin.maxOcrChars).trim()
        var clipPath = panelWin._pendingClipPath
        panelWin._pendingClipPath = ""
        panelWin._ocrBusy = false
        if (clipPath !== "") {
          Quickshell.execDetached(["rm", "-f", "--", clipPath])
        }
        if (raw.length > 0) {
          panelWin.copyTextViaStdin(raw)
          panelWin.showToast("Copied " + raw.length + " chars (OCR)")
        } else {
          panelWin.showToast("No readable text found")
        }
      }
    }
    onExited: function (code) {
      if (code !== 0) {
        var clipPath = panelWin._pendingClipPath
        panelWin._pendingClipPath = ""
        panelWin._ocrBusy = false
        if (clipPath !== "") {
          Quickshell.execDetached(["rm", "-f", "--", clipPath])
        }
        if (code === 127) {
          panelWin.showToast("Install tesseract for OCR")
        }
      }
    }
  }

  Item {
    id: stageRoot
    anchors.fill: parent

    Item {
      id: maskHitbox
      x: (panelWin.dragging || panelWin.resizing)
        ? 0
        : (panelWin.ghostMode && !panelWin.isDocked
            ? (cardFrame.x + cardFrame.width - 36)
            : cardFrame.x)
      y: (panelWin.dragging || panelWin.resizing)
        ? 0
        : (panelWin.ghostMode && !panelWin.isDocked
            ? (cardFrame.y + 6)
            : cardFrame.y)
      width: (panelWin.dragging || panelWin.resizing)
        ? stageRoot.width
        : (panelWin.ghostMode && !panelWin.isDocked ? 30 : cardFrame.width)
      height: (panelWin.dragging || panelWin.resizing)
        ? stageRoot.height
        : (panelWin.ghostMode && !panelWin.isDocked ? 24 : cardFrame.height)
    }

    // ---- Magnetic edge-dock preview beacon while dragging near left/right edge ----
    Rectangle {
      visible: panelWin.dragging && panelWin.edgeMagnetPreview !== ""
      x: panelWin.edgeMagnetPreview === "left"
        ? (panelWin.barLeft + 4)
        : (stageRoot.width - panelWin.barRight - 12)
      y: panelWin.clampVal(
        panelWin.floatY + (panelWin.floatH - 120) / 2,
        panelWin.barTop + 10,
        Math.max(panelWin.barTop + 10, stageRoot.height - panelWin.barBottom - 130)
      )
      width: 8
      height: 120
      radius: 4
      color: panelWin.accentColor
      opacity: 0.9

      SequentialAnimation on opacity {
        running: panelWin.dragging && panelWin.edgeMagnetPreview !== ""
        loops: Animation.Infinite
        NumberAnimation { to: 0.45; duration: 420; easing.type: Easing.InOutSine }
        NumberAnimation { to: 0.95; duration: 420; easing.type: Easing.InOutSine }
      }
    }

    // ---- Floating Portal Card ----
    Item {
      id: cardFrame

      x: panelWin.renderX
      y: panelWin.renderY
      width: panelWin.renderW
      height: panelWin.renderH

      scale: panelWin.closingAnim ? 0.84 : panelWin.spawnScale
      opacity: panelWin.closingAnim
        ? 0.0
        : (panelWin.ghostMode ? Math.min(0.46, panelWin.cardOpacity) : panelWin.cardOpacity)

      Behavior on x { enabled: !panelWin.dragging && !panelWin.resizing; NumberAnimation { duration: 280; easing.type: Easing.OutCubic } }
      Behavior on y { enabled: !panelWin.dragging && !panelWin.resizing; NumberAnimation { duration: 280; easing.type: Easing.OutCubic } }
      Behavior on width { enabled: !panelWin.resizing; NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
      Behavior on height { enabled: !panelWin.resizing; NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
      Behavior on scale { NumberAnimation { duration: 280; easing.type: Easing.OutBack } }
      Behavior on opacity { NumberAnimation { duration: 180; easing.type: Easing.OutCubic } }

      // Tracks hover across the whole card AND its toolbar buttons without flicker
      HoverHandler {
        id: cardHover
        onHoveredChanged: {
          if (hovered) {
            dockCollapseTimer.stop()
            if (panelWin.isDocked) panelWin.dockHovered = true
          } else {
            panelWin.hoveredHint = ""
            if (panelWin.isDocked) dockCollapseTimer.restart()
          }
        }
      }

      // ---- 3D floating drop shadow ----
      Rectangle {
        id: shadowCaster
        anchors.fill: parent
        radius: panelWin.isCollapsedTab ? 7 : 14
        color: panelWin.bgColor
        layer.enabled: true
        visible: false
      }

      MultiEffect {
        anchors.fill: shadowCaster
        source: shadowCaster
        visible: !panelWin.ghostMode && !panelWin.isCollapsedTab
        shadowEnabled: true
        shadowBlur: 0.85
        shadowHorizontalOffset: 0
        shadowVerticalOffset: 10
        shadowOpacity: panelWin.isLightTheme
          ? (cardHover.hovered || panelWin.dragging ? 0.34 : 0.22)
          : (cardHover.hovered || panelWin.dragging ? 0.72 : 0.52)
        shadowColor: "#000000"
      }

      // ---- Outer peel-off accent aura glow ----
      Rectangle {
        anchors.fill: parent
        anchors.margins: -3
        radius: panelWin.isCollapsedTab ? 9 : 16
        color: "transparent"
        border.width: 2.5
        border.color: panelWin.frozen ? panelWin.frozenColor : panelWin.accentColor
        opacity: panelWin.spawnFlash * 0.85
        visible: panelWin.spawnFlash > 0.01
      }

      // ---- Rounded GPU-clipped live window surface ----
      ClippingRectangle {
        id: clipRect
        anchors.fill: parent
        radius: panelWin.isCollapsedTab ? 7 : 14
        color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.94)
        border.width: (cardHover.hovered || panelWin.dragging || panelWin.spawnFlash > 0.1) ? 1.8 : 1.2
        border.color: {
          if (panelWin.sourceClosed) return Qt.rgba(panelWin.urgentColor.r, panelWin.urgentColor.g, panelWin.urgentColor.b, 0.85)
          if (panelWin.frozen) return Qt.rgba(panelWin.frozenColor.r, panelWin.frozenColor.g, panelWin.frozenColor.b, cardHover.hovered ? 0.98 : 0.72)
          if (panelWin.ghostMode) return Qt.rgba(panelWin.fgColor.r, panelWin.fgColor.g, panelWin.fgColor.b, 0.35)
          if (cardHover.hovered || panelWin.dragging || panelWin.spawnFlash > 0.1) return panelWin.accentColor
          return Qt.rgba(panelWin.accentColor.r, panelWin.accentColor.g, panelWin.accentColor.b, panelWin.isLightTheme ? 0.62 : 0.48)
        }

        // Live cropped ScreencopyView
        Item {
          id: cropViewport
          anchors.fill: parent
          clip: true
          visible: !panelWin.isCollapsedTab

          ScreencopyView {
            id: scv
            captureSource: panelWin.waylandToplevel
            live: !panelWin.frozen && !panelWin.sourceClosed && panelWin.waylandToplevel !== null
            paintCursor: false
            width: cropViewport.width / Math.max(0.02, panelWin.effCropW)
            height: cropViewport.height / Math.max(0.02, panelWin.effCropH)
            x: -panelWin.effCropX * width
            y: -panelWin.effCropY * height
          }

          // Subtle connecting placeholder until first Wayland frame arrives
          Rectangle {
            anchors.fill: parent
            visible: !scv.hasContent && !panelWin.sourceClosed
            color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.92)

            Column {
              anchors.centerIn: parent
              spacing: 8

              Rectangle {
                width: 10
                height: 10
                radius: 5
                anchors.horizontalCenter: parent.horizontalCenter
                color: panelWin.accentColor
                SequentialAnimation on opacity {
                  running: !scv.hasContent
                  loops: Animation.Infinite
                  NumberAnimation { to: 0.25; duration: 600 }
                  NumberAnimation { to: 1.0; duration: 600 }
                }
              }

              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                text: "Connecting live feed…"
                color: Qt.rgba(panelWin.fgColor.r, panelWin.fgColor.g, panelWin.fgColor.b, 0.72)
                font.family: panelWin.uiFont
                font.pixelSize: 11
              }
            }
          }

          // Clean notice if the source window was closed
          Rectangle {
            anchors.fill: parent
            visible: panelWin.sourceClosed
            color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.78)

            Text {
              anchors.centerIn: parent
              text: "Source window closed"
              color: panelWin.fgColor
              font.family: panelWin.uiFont
              font.pixelSize: 12
            }
          }

          // Subtle top glass specular highlight
          Rectangle {
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            height: 1
            color: panelWin.isLightTheme ? Qt.rgba(1, 1, 1, 0.55) : Qt.rgba(1, 1, 1, 0.16)
          }

          // Subtle top glass vignette when hovered so toolbar icons stay crisp
          Rectangle {
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            height: 46
            opacity: (cardHover.hovered && !panelWin.dragging && !panelWin.ghostMode) ? 1.0 : 0.0
            Behavior on opacity { NumberAnimation { duration: 150 } }
            gradient: Gradient {
              GradientStop { position: 0.0; color: panelWin.isLightTheme ? Qt.rgba(0, 0, 0, 0.28) : Qt.rgba(0, 0, 0, 0.62) }
              GradientStop { position: 1.0; color: "transparent" }
            }
          }
        }

        // ---- Collapsed Docked Edge-Tab Visual ----
        Item {
          anchors.fill: parent
          visible: panelWin.isCollapsedTab

          Rectangle {
            anchors.fill: parent
            color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.90)
          }

          Rectangle {
            width: 3
            height: parent.height * 0.54
            radius: 1.5
            anchors.centerIn: parent
            color: panelWin.frozen ? panelWin.frozenColor : panelWin.accentColor

            SequentialAnimation on opacity {
              running: panelWin.isCollapsedTab && !panelWin.frozen
              loops: Animation.Infinite
              NumberAnimation { to: 0.45; duration: 1300; easing.type: Easing.InOutSine }
              NumberAnimation { to: 1.0; duration: 1300; easing.type: Easing.InOutSine }
            }
          }
        }
      }

      // ---- Minimal idle live/frozen corner indicator dot ----
      Rectangle {
        visible: !panelWin.isCollapsedTab && !cardHover.hovered && !panelWin.ghostMode
        x: 10
        y: 10
        width: 7
        height: 7
        radius: 3.5
        color: panelWin.frozen ? panelWin.frozenColor : panelWin.accentColor
        border.width: 1
        border.color: Qt.rgba(0, 0, 0, 0.35)

        SequentialAnimation on opacity {
          running: !panelWin.frozen && !panelWin.sourceClosed && !cardHover.hovered
          loops: Animation.Infinite
          NumberAnimation { to: 0.38; duration: 1200; easing.type: Easing.InOutSine }
          NumberAnimation { to: 0.95; duration: 1200; easing.type: Easing.InOutSine }
        }
      }

      // ---- Drag, Zoom, Opacity, Double-Click Jump, Middle-Click Peek Surface ----
      MouseArea {
        id: dragArea
        anchors.fill: parent
        visible: !panelWin.ghostMode
        acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
        cursorShape: panelWin.dragging ? Qt.ClosedHandCursor : (panelWin.isCollapsedTab ? Qt.PointingHandCursor : Qt.OpenHandCursor)

        property real grabOffsetX: 0
        property real grabOffsetY: 0
        property real pressScreenX: 0
        property real pressScreenY: 0
        property bool movedEnough: false

        onPressed: function (mouse) {
          if (mouse.button !== Qt.LeftButton) return
          var pt = dragArea.mapToItem(stageRoot, mouse.x, mouse.y)
          pressScreenX = pt.x
          pressScreenY = pt.y
          movedEnough = false

          if (panelWin.isDocked) {
            panelWin.floatX = cardFrame.x
            panelWin.floatY = cardFrame.y
            panelWin.dockSide = ""
            panelWin.dockHovered = false
            panelWin.stateUpdated()
          }
          grabOffsetX = pt.x - panelWin.floatX
          grabOffsetY = pt.y - panelWin.floatY
          panelWin.dragging = true
        }

        onPositionChanged: function (mouse) {
          if (!panelWin.dragging) return
          var pt = dragArea.mapToItem(stageRoot, mouse.x, mouse.y)
          if (Math.abs(pt.x - pressScreenX) > 4 || Math.abs(pt.y - pressScreenY) > 4)
            movedEnough = true
          panelWin.floatX = pt.x - grabOffsetX
          panelWin.floatY = pt.y - grabOffsetY

          if (panelWin.allowEdgeDock) {
            if (panelWin.floatX <= panelWin.barLeft + 22) panelWin.edgeMagnetPreview = "left"
            else if (panelWin.floatX + panelWin.activeW >= stageRoot.width - panelWin.barRight - 22) panelWin.edgeMagnetPreview = "right"
            else panelWin.edgeMagnetPreview = ""
          } else {
            panelWin.edgeMagnetPreview = ""
          }
        }

        onReleased: function (mouse) {
          if (!panelWin.dragging) return
          var magnet = panelWin.edgeMagnetPreview
          panelWin.dragging = false
          panelWin.edgeMagnetPreview = ""

          if (movedEnough && magnet !== "" && panelWin.allowEdgeDock) {
            panelWin.dockSide = magnet
            panelWin.dockHovered = false
            panelWin.stateUpdated()
            panelWin.showToast("Docked to " + magnet + " edge")
          } else {
            panelWin.floatX = panelWin.clampVal(
              panelWin.floatX,
              panelWin.barLeft + 8,
              Math.max(panelWin.barLeft + 8, stageRoot.width - panelWin.barRight - panelWin.activeW - 8)
            )
            panelWin.floatY = panelWin.clampVal(
              panelWin.floatY,
              panelWin.barTop + 8,
              Math.max(panelWin.barTop + 8, stageRoot.height - panelWin.barBottom - panelWin.activeH - 8)
            )
          }
        }

        onCanceled: {
          panelWin.dragging = false
          panelWin.edgeMagnetPreview = ""
        }

        onClicked: function (mouse) {
          if (mouse.button === Qt.MiddleButton) {
            panelWin.peekingFull = !panelWin.peekingFull
            panelWin.showToast(panelWin.peekingFull ? "Peeking full window" : "Back to cropped slice")
          } else if (mouse.button === Qt.RightButton) {
            panelWin.frozen = !panelWin.frozen
            panelWin.showToast(panelWin.frozen ? "Frozen static pin" : "Resumed live feed")
          }
        }

        onDoubleClicked: function (mouse) {
          if (mouse.button === Qt.LeftButton && !movedEnough) {
            panelWin.requestFocusSource(panelWin.windowAddress)
            panelWin.showToast("Focused " + (panelWin.appClass || "window"))
          }
        }

        onWheel: function (wheel) {
          var dy = wheel.angleDelta.y
          if (dy === 0) return
          var step = dy > 0 ? 1 : -1

          if (wheel.modifiers & Qt.ShiftModifier) {
            panelWin.cardOpacity = panelWin.clampVal(panelWin.cardOpacity + step * 0.08, 0.28, 1.0)
            panelWin.showToast("Opacity  " + Math.round(panelWin.cardOpacity * 100) + "%")
            return
          }

          if (panelWin.peekingFull || panelWin.isCollapsedTab) return
          var factor = step > 0 ? 1.09 : 0.91
          var oldW = panelWin.floatW
          var oldH = panelWin.floatH
          var availW = Math.max(240, stageRoot.width - panelWin.barLeft - panelWin.barRight)
          var availH = Math.max(200, stageRoot.height - panelWin.barTop - panelWin.barBottom)
          var newW = panelWin.clampVal(oldW * factor, 200, Math.min(1080, availW * 0.72))
          var newH = newW / panelWin.cropAspect
          if (newH > availH * 0.78) {
            newH = availH * 0.78
            newW = newH * panelWin.cropAspect
          }
          panelWin.floatX = panelWin.clampVal(
            panelWin.floatX - (newW - oldW) / 2,
            panelWin.barLeft + 8,
            Math.max(panelWin.barLeft + 8, stageRoot.width - panelWin.barRight - newW - 8)
          )
          panelWin.floatY = panelWin.clampVal(
            panelWin.floatY - (newH - oldH) / 2,
            panelWin.barTop + 8,
            Math.max(panelWin.barTop + 8, stageRoot.height - panelWin.barBottom - newH - 8)
          )
          panelWin.floatW = newW
          panelWin.floatH = newH
          panelWin.showToast("Zoom  " + Math.round((newW / panelWin.baseW) * 100) + "%")
        }
      }

      // ---- Floating Frosted-Glass Hover Toolbar ----
      Rectangle {
        id: toolbar
        z: 20
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.margins: 8
        height: 28
        radius: 9
        color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.88)
        border.width: 1
        border.color: Qt.rgba(panelWin.fgColor.r, panelWin.fgColor.g, panelWin.fgColor.b, 0.16)

        visible: !panelWin.isCollapsedTab && !panelWin.ghostMode
        opacity: (cardHover.hovered && !panelWin.dragging && !panelWin.resizing) ? 1.0 : 0.0
        Behavior on opacity { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }

        // Left: status dot + clickable app title (jumps to source window)
        Row {
          anchors.left: parent.left
          anchors.leftMargin: 9
          anchors.right: actionRow.left
          anchors.rightMargin: 6
          anchors.verticalCenter: parent.verticalCenter
          spacing: 6

          Rectangle {
            width: 7
            height: 7
            radius: 3.5
            anchors.verticalCenter: parent.verticalCenter
            color: panelWin.sourceClosed
              ? panelWin.urgentColor
              : (panelWin.frozen ? panelWin.frozenColor : panelWin.accentColor)
          }

          Text {
            width: Math.max(16, parent.width - 14)
            anchors.verticalCenter: parent.verticalCenter
            text: (panelWin.peekingFull ? "FULL · " : (panelWin.frozen ? "FROZEN · " : ""))
              + (panelWin.appClass !== "" ? panelWin.appClass : (panelWin.windowTitle || "Portal"))
            textFormat: Text.PlainText
            color: panelWin.fgColor
            font.family: panelWin.uiFont
            font.pixelSize: 11
            font.weight: Font.Medium
            elide: Text.ElideRight

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: panelWin.hoveredHint = "Focus source window"
              onExited: if (panelWin.hoveredHint === "Focus source window") panelWin.hoveredHint = ""
              onClicked: {
                panelWin.requestFocusSource(panelWin.windowAddress)
                panelWin.showToast("Jumped to " + (panelWin.appClass || "window"))
              }
            }
          }
        }

        // Right: sleek icon action buttons with live hover hints
        Row {
          id: actionRow
          anchors.right: parent.right
          anchors.rightMargin: 5
          anchors.verticalCenter: parent.verticalCenter
          spacing: 2

          PortalActionBtn {
            glyph: panelWin.peekingFull ? "⤡" : "⤢"
            hint: panelWin.peekingFull ? "Return to cropped slice" : "Peek full window"
            active: panelWin.peekingFull
            activeTint: panelWin.accentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: {
              panelWin.peekingFull = !panelWin.peekingFull
              panelWin.showToast(panelWin.peekingFull ? "Peeking full window" : "Back to cropped slice")
            }
          }

          PortalActionBtn {
            glyph: panelWin.frozen ? "▶" : "❄"
            hint: panelWin.frozen ? "Resume live stream" : "Freeze static pin"
            active: panelWin.frozen
            activeTint: panelWin.frozenColor
            hoverTint: panelWin.frozenColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: {
              panelWin.frozen = !panelWin.frozen
              panelWin.showToast(panelWin.frozen ? "Frozen static pin" : "Live stream active")
            }
          }

          PortalActionBtn {
            visible: cardFrame.width >= 275
            glyph: "⧉"
            hint: "Copy image to clipboard"
            active: false
            activeTint: panelWin.accentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: panelWin.copyPortalImage()
          }

          PortalActionBtn {
            visible: panelWin.showOcr && cardFrame.width >= 295
            glyph: "T"
            hint: "Copy text (OCR)"
            active: panelWin._ocrBusy
            activeTint: panelWin.accentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: panelWin.copyPortalOcr()
          }

          PortalActionBtn {
            glyph: "◌"
            hint: "Ghost (click-through)"
            active: panelWin.ghostMode
            activeTint: panelWin.accentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: {
              panelWin.ghostMode = true
              panelWin.hoveredHint = ""
              panelWin.stateUpdated()
              panelWin.showToast("Ghost click-through ON")
            }
          }

          PortalActionBtn {
            visible: panelWin.allowEdgeDock || panelWin.isDocked
            glyph: panelWin.isDocked ? "◰" : "◫"
            hint: panelWin.isDocked ? "Undock portal" : "Dock to screen edge"
            active: panelWin.isDocked
            activeTint: panelWin.accentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: {
              if (panelWin.isDocked) {
                panelWin.floatX = cardFrame.x
                panelWin.floatY = cardFrame.y
                panelWin.dockSide = ""
                panelWin.dockHovered = false
                panelWin.showToast("Undocked")
              } else {
                var centerX = panelWin.floatX + panelWin.activeW / 2
                panelWin.dockSide = centerX < stageRoot.width / 2 ? "left" : "right"
                panelWin.dockHovered = false
                panelWin.showToast("Docked to " + panelWin.dockSide + " edge")
              }
              panelWin.hoveredHint = ""
              panelWin.stateUpdated()
            }
          }

          PortalActionBtn {
            glyph: "+"
            hint: "Cut another portal"
            active: false
            activeTint: panelWin.accentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: panelWin.requestNewPortal()
          }

          PortalActionBtn {
            glyph: "×"
            hint: "Close portal"
            active: false
            activeTint: panelWin.urgentColor
            hoverTint: panelWin.urgentColor
            fg: panelWin.fgColor
            onHoverHint: function (h) { panelWin.hoveredHint = h }
            onTriggered: panelWin.closeAnimated()
          }
        }
      }

      // ---- Crisp toolbar hover label pill ----
      Rectangle {
        z: 24
        visible: !panelWin.isCollapsedTab && !panelWin.ghostMode && hintOpacity > 0.01
        anchors.top: toolbar.bottom
        anchors.topMargin: 5
        anchors.right: toolbar.right
        height: 22
        width: Math.min(parent.width - 20, hintLabel.implicitWidth + 14)
        radius: 6
        color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.90)
        border.width: 1
        border.color: Qt.rgba(panelWin.fgColor.r, panelWin.fgColor.g, panelWin.fgColor.b, 0.18)

        property real hintOpacity: (panelWin.hoveredHint !== "" && toolbar.opacity > 0.5) ? 1.0 : 0.0
        opacity: hintOpacity
        Behavior on hintOpacity { NumberAnimation { duration: 110 } }

        Text {
          id: hintLabel
          anchors.centerIn: parent
          text: panelWin.hoveredHint
          textFormat: Text.PlainText
          color: panelWin.fgColor
          font.family: panelWin.uiFont
          font.pixelSize: 11
        }
      }

      // ---- Tiny clickable un-ghost badge (ONLY clickable spot in Ghost mode) ----
      Rectangle {
        z: 30
        visible: panelWin.ghostMode && !panelWin.isCollapsedTab
        anchors.top: parent.top
        anchors.right: parent.right
        anchors.topMargin: 6
        anchors.rightMargin: 6
        width: 28
        height: 22
        radius: 6
        color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.92)
        border.width: 1
        border.color: panelWin.accentColor

        Text {
          anchors.centerIn: parent
          text: "◌"
          color: panelWin.accentColor
          font.pixelSize: 13
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: {
            panelWin.ghostMode = false
            panelWin.stateUpdated()
            panelWin.showToast("Ghost mode OFF")
          }
        }
      }

      // ---- Bottom-right aspect-locked resize grip ----
      Item {
        z: 20
        visible: !panelWin.isCollapsedTab && !panelWin.ghostMode && !panelWin.peekingFull
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        width: 22
        height: 22
        opacity: (cardHover.hovered || panelWin.resizing) ? 0.9 : 0.0
        Behavior on opacity { NumberAnimation { duration: 130 } }

        Canvas {
          anchors.fill: parent
          onPaint: {
            var ctx = getContext("2d")
            ctx.reset()
            ctx.strokeStyle = panelWin.fgColor
            ctx.lineWidth = 1.6
            ctx.lineCap = "round"
            ctx.beginPath()
            ctx.moveTo(15, 9)
            ctx.lineTo(9, 15)
            ctx.moveTo(16, 13)
            ctx.lineTo(13, 16)
            ctx.stroke()
          }
        }

        MouseArea {
          id: resizeArea
          anchors.fill: parent
          cursorShape: Qt.SizeFDiagCursor
          property real startX: 0
          property real startW: 0
          property real aspect: 1.6

          onPressed: function (mouse) {
            var pt = resizeArea.mapToItem(stageRoot, mouse.x, mouse.y)
            startX = pt.x
            startW = panelWin.floatW
            aspect = panelWin.cropAspect
            panelWin.resizing = true
          }
          onPositionChanged: function (mouse) {
            if (!panelWin.resizing) return
            var pt = resizeArea.mapToItem(stageRoot, mouse.x, mouse.y)
            var maxW = Math.min(1100, stageRoot.width - panelWin.barRight - panelWin.floatX - 10)
            var newW = panelWin.clampVal(startW + (pt.x - startX), 200, Math.max(200, maxW))
            var newH = newW / aspect
            var maxH = stageRoot.height - panelWin.barBottom - panelWin.floatY - 10
            if (newH > maxH) {
              newH = Math.max(120, maxH)
              newW = newH * aspect
            }
            panelWin.floatW = newW
            panelWin.floatH = newH
          }
          onReleased: {
            panelWin.resizing = false
            panelWin.showToast(Math.round(panelWin.floatW) + " × " + Math.round(panelWin.floatH))
          }
          onCanceled: panelWin.resizing = false
        }
      }

      // ---- Transient glass toast badge at bottom center ----
      Rectangle {
        z: 25
        visible: !panelWin.isCollapsedTab && toastOpacity > 0.01
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 10
        anchors.horizontalCenter: parent.horizontalCenter
        height: 24
        width: Math.min(parent.width - 20, toastLabel.implicitWidth + 18)
        radius: 8
        color: Qt.rgba(panelWin.bgColor.r, panelWin.bgColor.g, panelWin.bgColor.b, 0.90)
        border.width: 1
        border.color: Qt.rgba(panelWin.accentColor.r, panelWin.accentColor.g, panelWin.accentColor.b, 0.55)

        property real toastOpacity: panelWin.toastVisible ? 1.0 : 0.0
        opacity: toastOpacity
        Behavior on toastOpacity { NumberAnimation { duration: 180 } }

        Text {
          id: toastLabel
          anchors.centerIn: parent
          width: parent.width - 14
          horizontalAlignment: Text.AlignHCenter
          text: panelWin.toastText
          textFormat: Text.PlainText
          color: panelWin.fgColor
          font.family: panelWin.uiFont
          font.pixelSize: 11
          elide: Text.ElideRight
        }
      }
    }
  }

  // ---- Inline toolbar button component ----
  component PortalActionBtn: Rectangle {
    id: btn
    property string glyph: ""
    property string hint: ""
    property bool active: false
    property color activeTint: "#7aa2f7"
    property color hoverTint: "#7aa2f7"
    property color fg: "#ffffff"
    signal triggered()
    signal hoverHint(string text)

    width: 21
    height: 20
    radius: 5
    color: btnMouse.containsMouse
      ? Qt.rgba(hoverTint.r, hoverTint.g, hoverTint.b, 0.28)
      : (active ? Qt.rgba(activeTint.r, activeTint.g, activeTint.b, 0.24) : "transparent")
    Behavior on color { ColorAnimation { duration: 100 } }

    Text {
      anchors.centerIn: parent
      text: btn.glyph
      color: (btn.active || btnMouse.containsMouse) ? btn.hoverTint : Qt.rgba(btn.fg.r, btn.fg.g, btn.fg.b, 0.88)
      font.pixelSize: btn.glyph === "T" ? 11 : 12
      font.weight: btn.glyph === "T" ? Font.DemiBold : Font.Medium
    }

    MouseArea {
      id: btnMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: btn.hoverHint(btn.hint)
      onExited: btn.hoverHint("")
      onClicked: btn.triggered()
    }
  }

  // ---- Timers & Lifecycle ----
  Timer {
    id: dockCollapseTimer
    interval: 220
    onTriggered: {
      if (panelWin.isDocked && !cardHover.hovered && !panelWin.dragging && !panelWin.resizing)
        panelWin.dockHovered = false
    }
  }

  Timer {
    id: toastTimer
    interval: 1600
    onTriggered: panelWin.toastVisible = false
  }

  Timer {
    id: closeAnimTimer
    interval: 190
    onTriggered: panelWin.requestClose(panelWin.portalId)
  }

  NumberAnimation {
    id: flashFade
    target: panelWin
    property: "spawnFlash"
    from: 1.0
    to: 0.0
    duration: 620
    easing.type: Easing.OutCubic
  }

  Connections {
    target: panelWin.waylandToplevel
    ignoreUnknownSignals: true
    function onClosed() {
      panelWin.sourceClosed = true
      panelWin.frozen = true
      panelWin.showToast("Source window closed")
    }
  }

  function showToast(msg, ms) {
    panelWin.toastText = String(msg || "")
    panelWin.toastVisible = true
    toastTimer.interval = ms || 1600
    toastTimer.restart()
  }

  function closeAnimated() {
    if (panelWin.closingAnim) return
    panelWin.closingAnim = true
    closeAnimTimer.start()
  }

  Component.onCompleted: {
    Qt.callLater(function () {
      panelWin.spawnScale = 1.0
      panelWin.floatX = panelWin.targetX
      panelWin.floatY = panelWin.targetY
      panelWin.floatW = panelWin.targetW
      panelWin.floatH = panelWin.targetH
      flashFade.start()
    })
  }
}
