# Linka

<img src="build/linka-logo.png" alt="Linka logo" width="160">

**Use your Android phone as a second monitor for your Mac or as a trackpad with live remote viewing.**

[Build and pair Linka 2](linka2/) · [Product page](https://www.prompthea.com/projects/linka) · [Linka Classic](#linka-classic)

## What’s new in Linka 2

The original browser controller sent input to your computer. The native Android app now receives video from your Mac over local Wi-Fi, too.

Switch between **Trackpad**, **Extender** and **Bridge** from the same toolbar in portrait or landscape. Android 0.4.4 fixes a crash when opening the QR scanner.

| Mode | What you see on Android | What your fingers do |
| --- | --- | --- |
| Trackpad | A lightweight live preview of the main screen, typically 640 × 360 on a 16∶9 display | Tap the image to click, slide in the margins for relative movement and scroll with two fingers |
| Extender | A separate Mac desktop in portrait or landscape | Tap and drag directly on a window or pinch to zoom |

Drag a chat, a reference document or an AI assistant onto your phone while your main work stays on the Mac. **Bridge** also lets you send text, screenshots and files without starting a display session.

### Linka 2 in use

<table>
  <tr>
    <td align="center"><img src="docs/images/linka2-mac-pairing.png" alt="Linka 2 macOS pairing screen with QR hidden for privacy" width="240"></td>
    <td align="center"><img src="docs/images/linka2-android-connected.jpg" alt="Linka 2 on Android displaying the connected Mac desktop" width="240"></td>
  </tr>
  <tr>
    <td align="center">macOS pairing and Bridge</td>
    <td align="center">Mac desktop viewed on Android</td>
  </tr>
</table>

This source preview pairs **Mac 2.4.4** (macOS 14+) with **Android 0.4.4** (Android 8+). The Mac refreshes the full video frame after motion settles to sharpen static text. See the [setup guide](linka2/README.md) for permissions and virtual display limitations.

## Linka Classic

The original phone browser controller for macOS, Windows and Linux remains at the repository root. The following instructions apply to Classic.

### Current Capabilities

- Mouse move, drag, left/right click, and scroll from a phone browser
- Keyboard input with modifier shortcuts (Ctrl/Cmd/Alt/Option/Shift)
- Volume and mute control
- **Bridge**: transfer text, images, and small files between phone and computer, including screen capture
- Local pairing over the same network using QR-based session setup
- Tray or menu-bar presence to keep the app available

### How It Works

1. The desktop app starts a local server and shows a pairing QR code.
2. You scan the QR code with your phone and join the local session.
3. Your phone becomes a trackpad: touch moves and clicks the desktop cursor.
4. Bridge flows move local context such as text, screenshots, and small files.

### Platforms

| Platform | Desktop input | Packaging path | Notes |
| --- | --- | --- | --- |
| macOS | Yes | `npm run build:mac:app` / `npm run build:mac:dmg` | Native Swift helper; Accessibility permission required |
| Windows | Yes | `npm run build:win` / `npm run build:win:portable` | Uses C# native input |
| Linux | Yes on X11 | `npm run build:linux:dir` / `npm run build:linux:appimage` / `npm run build:linux:deb` | Uses bundled `xdotool`; Wayland input injection is not implemented |

Additional docs:

- [Architecture](ARCHITECTURE.md)
- [Linux validation report](docs/linka-linux-report-2026-06-09.md)

### Security And Local-First Principles

- Linka is designed for trusted local environments only
- Pairing and reconnect tokens are scoped to the current desktop session
- Local network access and platform permissions stay narrow and honest

Do not expose Linka to public or untrusted networks.

### Developing

```sh
npm install
npm run dev          # run the Electron app with a development server
npm run dev:server   # run only the local server (browser client)
npm test             # run the test suite
npm run lint         # typecheck
```

### Building

Build on the target operating system:

```sh
npm run build:mac:app   # build and install the app into /Applications (macOS)
npm run build:mac:dmg   # build a macOS DMG
npm run build:win       # build the Windows installer
npm run build:win:portable  # build the Windows portable app
npm run build:linux:dir     # build an unpacked Linux app
npm run build:linux:appimage  # build a Linux AppImage
npm run build:linux:deb       # build a Linux Debian package
```

Linux desktop input currently requires X11. The Linux package includes `xdotool` for mouse and keyboard control.

### Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution areas and guidelines.

### License

MIT. See [LICENSE](LICENSE).
