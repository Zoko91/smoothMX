# SmoothMX

Ultra-lightweight native macOS menu bar utility written in pure Swift (`AppKit` + `IOKit` + `CoreGraphics`, zero external dependencies) replacing **Logi Options+** for the **Logitech MX Master 3 / 3S**.

Communicates directly with the mouse over **Logitech HID++ 2.0** (Logi Bolt, Unifying, or direct Bluetooth) to enable full 15× high-resolution scrolling, smooth horizontal thumb-wheel scrolling, hardware DPI, MagSpeed/SmartShift control, universal back/forward navigation, and thumb window-navigation gestures — with **0% idle CPU**, minimal memory footprint, and **100% reversibility**.

## Supported Hardware

- **Logitech MX Master 3S** (`0x046D:0xB034`) via **Logi Bolt Receiver** (`0xC548`) or direct **Bluetooth**
- **Logitech MX Master 3** (`0x046D:0xB023`) via **Logi Unifying Receiver** (`0xC52B`) or direct **Bluetooth**

## Features

- **15× High-Resolution Vertical Scroll (`0x2121`)**: Diverts the MagSpeed optical encoder at full 15× hardware resolution (`125 Hz`), emitting zero-latency continuous pixel scroll events with a smooth velocity curve (`1.0 px/unit` slow precision → `6.85 px/unit` fast / free-spin). Stopping the wheel with your finger stops scrolling instantaneously.
- **High-Res Horizontal Thumb Wheel (`0x2150`)**: Diverted at 120 counts/rev with 60 Hz smooth horizontal panning and native macOS scroll phases (`began → changed → ended`).
- **MagSpeed & SmartShift (`0x2110` / `0x2111`)**: Supports both manual Ratchet / Free-Spin toggling via the physical top Mode-Shift button (`0x00C4`) and optional SmartShift auto-disengage sensitivity presets.
- **Hardware DPI (`0x2201`)**: Configurable from `600` to `4000` DPI (`1000 DPI` default) directly in hardware.
- **Buttons & Gestures (`0x1B04`)**:
  - **Middle Click (`0x0052`)**: Untouched native hardware (zero latency).
  - **Back / Forward (`0x0053` / `0x0056`)**: Keyboard-layout-independent macOS navigation swipe (works on AZERTY, QWERTY, QWERTZ across Safari, Finder, Chrome, Preview, VS Code, Xcode), or optional native Mouse Buttons 4/5.
  - **Thumb Gesture Button (`0x00C3`)**:
    - Click → **Mission Control**
    - Hold + Drag Up → **Mission Control**
    - Hold + Drag Down → **App Exposé**
    - Hold + Drag Left / Right → **Switch Desktop Left / Right** *(automatically reads your macOS Symbolic HotKeys)*
- **Sleep-Recovery Watchdog**: Automatically detects volatile hardware RAM resets after mouse sleep or Mac wake and restores all settings silently.
- **Auto-Hiding Menu Bar Icon**: Automatically hides from the menu bar when the mouse is disconnected or powered off, and reappears the instant it reconnects.
- **Minimal Footprint**: Pure Swift, ~227 KB stripped arm64 binary, **~13 MB physical memory footprint**, **0% idle CPU**, non-exclusive IOHID access (coexists cleanly with battery monitors like `PowerLevel`).
- **100% Reversible**: Quitting or pausing `SmoothMX` immediately restores the mouse to pure native hardware mode (`0x2121 = 0x00`, `0x2150 = 0x00`, all buttons undiverted).

## Build & Install

```bash
chmod +x scripts/bundle.sh scripts/uninstall.sh
./scripts/bundle.sh
cp -R build/SmoothMX.app /Applications/SmoothMX.app
open /Applications/SmoothMX.app
```

### Accessibility Permission

On first launch, macOS will prompt for **Accessibility** permission (**System Settings → Privacy & Security → Accessibility**). Until granted, `SmoothMX` keeps the mouse in safe native hardware mode; as soon as permission is enabled, all features activate automatically.

> **Tip for developers:** `scripts/bundle.sh` automatically signs with a local `Apple Development` certificate if present (or via `CODESIGN_IDENTITY="..." ./scripts/bundle.sh`) so macOS Accessibility approval persists across rebuilds. Otherwise it falls back to ad-hoc signing (`-`).

## Uninstall

Quitting `SmoothMX` restores the mouse to native hardware mode. To completely remove the app, LaunchAgent, and preferences:

```bash
./scripts/uninstall.sh
```

## License

MIT — see [LICENSE](LICENSE).
