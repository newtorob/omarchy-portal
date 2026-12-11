# Portal — Omarchy plugin

Peel any live cropped slice off any window and carry it across Hyprland
workspaces as a floating glass portal.

![Portal floating live on Workspace 3 from a source monitor on Workspace 2](preview.png)

Built directly inside `omarchy-shell` using Quickshell's native Wayland
`ScreencopyView` and Hyprland's `render_unfocused` property—no extra daemon,
no second Quickshell process, and zero network access.

## Install

```bash
omarchy plugin add https://github.com/newtorob/omarchy-portal --enable
```

Verify locally before publishing or after editing:

```bash
omarchy plugin validate ~/.config/omarchy/plugins/newtorob.portal
```

### Recommended Hyprland keybinding

Add to `~/.config/hypr/bindings.lua` (Omarchy 4 / Hyprland Lua):

```lua
o.bind("SUPER + SHIFT + P", "Cut a live Portal", hl.dsp.exec_cmd("omarchy-shell shell toggle newtorob.portal"))
```

## Bar widget

![Portal bar pill with one active portal](docs/bar-active.png)

Supports both horizontal and vertical bars and follows your active Omarchy
theme (dark and light).

| Click | Action |
|---|---|
| **Left-click** | Open or close the glass marquee cutter |
| **Right-click** | Dock or undock all portals (or quick-peel the active window if none are open) |
| **Middle-click** | Close all active portals |

## Glass marquee cutter

![Glass marquee cutter sweeping over a live window region](docs/marquee.png)

- **Drag** a rectangle over any part of any window (a terminal build log, live
  chart, CI progress bar, video, or design frame) and release to peel that
  exact slice live off the window.
- **Single-click** any window to peel the entire window into a compact PiP card.
- **Esc** or **right-click** cancels without creating a portal.

## Floating portal controls

Every portal lives on `WlrLayer.Overlay` with a tight Wayland input mask so the
rest of your desktop stays 100% click-through and keyboard focus is never
stolen.

| Gesture / Button | Action |
|---|---|
| **Drag** | Move anywhere (stays clear of top/bottom/left/right bar) |
| **Flick to left / right edge** (`◫`) | Magnetically fold into a glowing edge tab; hover the tab to peek out |
| **Scroll wheel** | Smooth zoom around the card center |
| **`Shift` + Scroll** | Dial portal opacity (`28%` – `100%`) |
| **Drag bottom-right corner** | Aspect-locked resize |
| **Double-click** (or click app name) | Jump straight back to the source window & workspace |
| **Middle-click** (or `⤢`) | **Peek Full Window** — smoothly expands to the full source window, then snaps back to your crop |
| **Right-click** (or `❄`) | **Freeze / Resume** — pause on the current frame as a static pin |
| **`⧉`** | Copy the cropped portal image straight to the Wayland clipboard (`wl-copy`) |
| **`T`** | Extract text from the live or frozen portal via local OCR (`tesseract` + `wl-copy`) |
| **`◌`** | **Ghost mode** — semi-transparent and click-through except a small corner badge to exit Ghost mode |
| **`+`** | Cut another portal |
| **`×`** | Close portal (automatically resets `render_unfocused` when the last portal for a window closes) |

### Peek full window & staggered edge docking

![Peek full window expanding to the complete source terminal](docs/peek-full.png)

When multiple portals are docked to the same edge, their glowing tabs
automatically stagger vertically so they never overlap:

![Two portals docked as staggered edge tabs on the right monitor edge](docs/docked.png)

## Summon IPC actions

You can also drive `Portal` from keybindings, menu entries, or scripts:

```bash
omarchy-shell shell toggle newtorob.portal
omarchy-shell shell summon newtorob.portal '{"action":"quick"}'
omarchy-shell shell summon newtorob.portal '{"action":"toggleDock"}'
omarchy-shell shell summon newtorob.portal '{"action":"unghost"}'
omarchy-shell shell summon newtorob.portal '{"action":"clear"}'
```

## Settings

Configured via `Super + Space → Setup → Plugins` or inline in
`~/.config/omarchy/shell.json`:

| Key | Default | Description |
|---|---|---|
| `showLabel` | `true` | Show the `Portal` text label beside the bar icon |
| `defaultOpacity` | `96` | Starting opacity (`40` – `100%`) for newly created portals |
| `edgeDock` | `true` | Enable magnetic left/right screen-edge docking |
| `maxPortals` | `6` | Maximum simultaneous portals (`1` – `8`) |
| `showOcr` | `true` | Show the local `T` OCR button in the hover toolbar |

## Requirements & privacy

- **Core:** Omarchy 4 (`omarchy-shell` / Quickshell) on Hyprland. Everything
  stays 100% local inside your Wayland session—no network requests, no accounts,
  no persistent screen recordings.
- **Optional clipboard & OCR:** `wl-copy` (included in Omarchy) for image/text
  copy, and `tesseract` (included in Omarchy) for the `T` OCR button. Temporary
  capture PNGs are written inside `~/.local/state/omarchy-portal/` (`0700`) and
  deleted immediately after copying.
- **Local state:** Only the live active/docked/ghost count is written atomically
  to `~/.local/state/omarchy-portal/state.json` via Quickshell's native
  `FileView` so the bar widget stays in sync.

## Uninstall

```bash
omarchy plugin remove newtorob.portal
```

## License

AGPL-3.0 — see [LICENSE](LICENSE).
