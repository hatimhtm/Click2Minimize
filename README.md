<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-banner-dark.svg" />
    <img src="assets/hero-banner.svg" alt="Click2Minimize" width="100%" />
  </picture>
</p>

<p align="center">
  <a href="https://github.com/hatimhtm/Click2Minimize/releases/latest"><img src="https://img.shields.io/github/v/release/hatimhtm/Click2Minimize?style=flat-square&label=DOWNLOAD&labelColor=14151A&color=2E4FD6" alt="Latest release" /></a>
  <img src="https://img.shields.io/badge/macOS-13.0+-2E4FD6?style=flat-square&logo=apple&logoColor=white&labelColor=14151A&color=2E4FD6" alt="macOS 13+" />
  <img src="https://img.shields.io/badge/Swift-5-2E4FD6?style=flat-square&logo=swift&logoColor=white&labelColor=14151A&color=2E4FD6" alt="Swift 5" />
  <img src="https://img.shields.io/badge/Xcode-16-2E4FD6?style=flat-square&logo=xcode&logoColor=white&labelColor=14151A&color=2E4FD6" alt="Xcode 16" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/LICENSE-POLYFORM_NC-2E4FD6?style=flat-square&labelColor=14151A&color=2E4FD6" alt="PolyForm Noncommercial" /></a>
</p>

<p align="center">
  <em><strong>Click an app's dock icon to minimize its windows.</strong> macOS doesn't ship with this behaviour by default: Click2Minimize is a ~570-LOC Swift menu-bar utility that adds it. Accessory app, no window, no telemetry. Lives in the menu bar, runs an event tap, talks to the dock via Accessibility. Free to use personally, not for commercial reuse (see <a href="LICENSE">LICENSE</a>).</em>
</p>

## What it does

When you click the dock icon of an already-focused app, macOS does nothing: the click just re-activates an app that's already active. Click2Minimize swaps that no-op for the obvious behaviour: minimize the app's windows. Click again to bring them back. Like the Windows taskbar, but on macOS.

- Click a **focused** app's dock icon → windows minimize.
- Click an **unfocused** app's icon → default macOS behaviour (focus, raise).
- Click **Launchpad / Trash / Downloads** → default behaviour (these have no windows to minimize).
- App is **fullscreen** → pass-through (no minimize, you didn't mean it).

## How it works

```
┌─────────────────┐    ┌──────────────────────────┐    ┌───────────────────────┐
│ CGEvent tap     │───▶│ AX hit-test on the Dock  │───▶│ match running app by  │
│ (left mousedown)│    │ → item under the cursor  │    │ the item's bundle URL │
└─────────────────┘    └──────────────────────────┘    └───────────┬───────────┘
         ▲                                                         │
         │ re-enable / recreate                                    ▼
┌────────┴────────┐                    ┌─────────────────────────────────────────┐
│ 3s watchdog     │                    │ AXUIElement → set kAXMinimized = true   │
│ → menu-bar state│                    │ on every visible window of the app      │
└─────────────────┘                    └─────────────────────────────────────────┘
```

- **Event tap** runs at `cghidEventTap` / `tailAppendEventTap`, captures left mouse-down only. macOS disables a tap whose callback is slow or while secure input is active; the callback re-enables it, and a 3-second watchdog re-enables or recreates it (including after Accessibility is granted post-launch).
- **Dock lookup** happens at click time: `AXUIElementCopyElementAtPosition` on the Dock process returns the item under the cursor, which is matched to a running app by bundle URL. No cached rects, no AppleScript, no name matching.
- **Window minimization** goes through `AXUIElementSetAttributeValue(kAXMinimizedAttribute)`: the proper accessibility API, not key-event simulation.
- **Fullscreen detection** reads `AXFullScreen` on the frontmost app's windows (rewritten in 1.5: the old check was inspecting Click2Minimize's own windows). It runs only after the click is known to be on the active app's dock icon, and every accessibility call in the callback is capped at 0.5s, so a hung app can't stall the tap.
- **Status** is shown in the menu bar: normal icon = active, pause = disabled in Settings, warning triangle = not working. The first line of the menu says why.

## Highlights

| | |
|---|---|
| **No window** | `LSUIElement`-style accessory app; lives only in the menu bar |
| **No telemetry** | Zero network calls except the GitHub releases check on launch |
| **No background daemon** | Just one process, registers a `CGEvent` tap via Accessibility |
| **Modern Swift logging** | `os.Logger` with subsystem + privacy modifiers; no `print()` spam in Release |
| **Opt-in launch-at-login** | SwiftUI toggle wires `SMAppService.mainApp` register/unregister; was unconditional before 1.5 |
| **Self-healing** | Tap is re-enabled or recreated automatically; menu-bar icon shows whether the app is actually working |
| **One permission** | Accessibility only; no Automation / Apple Events |
| **Universal binary** | `xcodebuild -configuration Release` produces arm64 + x86_64; ad-hoc signed DMG |
| **Source-available** | PolyForm Noncommercial 1.0.0: read it, learn from it, run it personally, don't ship it |

## Unreleased

- **Fixed**: the app could silently stop working until relaunched. The tap callback ignored `tapDisabledByTimeout` / `tapDisabledByUserInput`; it now re-enables the tap, backed by a 3-second watchdog.
- **Fixed**: a failed AppleScript dock query (e.g. error -1728 when an item vanished mid-enumeration) emptied the rect cache, so every click was ignored. The dock is now hit-tested live through Accessibility; AppleScript and the Automation permission are gone.
- **Improved**: menu-bar icon and a status line in the menu show whether the app is active, paused, or not working.
- **Improved**: no quit-and-relaunch after granting Accessibility.

## 2.1: what changed from 2.0

- **Fixed**: `isActiveAppFullscreen()` was inspecting Click2Minimize's own `NSWindow`s: always returned false. Rewritten to read `AXFullScreen` on the frontmost app via Accessibility.
- **Fixed**: dock-item ignore-list was `"Launchpad||Trash||Downloads".contains(name)`: substring match, would catch "TrashCan" or any app with "Trash" in the name. Replaced with proper `Set` membership.
- **Fixed**: dock-update debounce was firing every event and only suppressing later ones inside the 0.5s window: it never actually coalesced bursts. Rewritten with `DispatchWorkItem` trailing-edge debounce at 300ms.
- **Improved**: all `print()` calls migrated to `os.Logger` with privacy modifiers. Release builds no longer write to stdout.
- **Improved**: launch-at-login is now an opt-in toggle in Settings instead of unconditional. Existing installs that were auto-registered stay registered until toggled off.
- **Improved**: settings sheet redesigned (launch-at-login row, cleaner spacing, footnote anchored).
- **Improved**: deprecated `NSWorkspace.launchApplication(_:)` swapped for `openApplication(at:configuration:completionHandler:)`.
- **Bumped**: marketing version → 2.1 to align the in-app version with the GitHub release tag (was 1.4 in-plist while the latest release was already tagged v2.0).

## Install

1. Grab the latest `.dmg` from [Releases](../../releases/latest).
2. Open it, drag `Click2Minimize.app` into `/Applications`.
3. Launch it. You'll be prompted for **Accessibility** permission: open System Settings → Privacy & Security → Accessibility, toggle Click2Minimize on.
4. Check the menu-bar icon: a warning triangle means the app isn't working, and the first line of its menu says why. It starts working by itself once permission is granted, no relaunch needed.

The DMG is ad-hoc signed, so the first launch will need a right-click → Open to get past Gatekeeper.

## Build from source

```bash
git clone https://github.com/hatimhtm/Click2Minimize.git
cd Click2Minimize

# Release build into ./build
xcodebuild -scheme Click2Minimize -configuration Release -derivedDataPath build

# Or build the full DMG in ./dist
./build_dmg.sh
```

Requires Xcode 15+. Targets macOS 13.0+.

## License

[PolyForm Noncommercial 1.0.0](LICENSE). In plain English:

- **Allowed**: reading, learning, personal use, hobby use, non-profit / educational / research use, forking to improve, distributing your fork under the same license.
- **Not allowed**: shipping it inside a paid product, selling support for it, embedding it in commercial software, any commercial use.

If you want a commercial license, [open an issue](../../issues) or [book a call](https://cal.com/hatimelhassak/engineering-discovery).

---

<p align="center">
  <a href="https://hatimelhassak.is-a.dev">Portfolio</a> ·
  <a href="https://cal.com/hatimelhassak/engineering-discovery">Book a call</a> ·
  <a href="https://www.linkedin.com/in/hatim-elhassak/">LinkedIn</a> ·
  <a href="mailto:hatimelhassak.official@gmail.com">Email</a> ·
  <a href="https://buymeacoffee.com/hatimelhassak">Buy me a coffee</a>
</p>
