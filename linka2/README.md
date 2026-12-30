# Linka 2 · Mac 2.4.4 and Android 0.4.4

This preview pairs a native Mac host with an Android client over a trusted local network. Build both apps from the same revision.

## Mac

Use macOS 14 or newer and a Swift 6 toolchain. From the linka2 directory run

```sh
make check
bash scripts/build-mac-app.sh
open macos/.build/Linka.app
```

The script produces a locally signed app. macOS may ask you to renew permissions after a rebuild. Allow Screen Recording for video and Accessibility for mouse input.

## Android

Install JDK 17 and Android SDK 36. Set ANDROID_HOME to your SDK directory. From linka2 run

```sh
cd android
./gradlew testDebugUnitTest assembleRelease
```

Install `app/build/outputs/apk/release/app-release.apk` on Android 8 or newer. This build uses a development signing key. Use your own distribution credentials before shipping either app.

## Pair and use

Connect both devices to the same LAN. Scan the Mac QR code in Linka on Android. Camera access is used for pairing. If discovery fails, check that the network allows devices to reach each other on TCP port 37920.

- **Trackpad** shows the main desktop at up to 15 fps. It opens in portrait. Touch the preview to position the Mac pointer under your finger, tap to click or slide along the margins for relative movement. Scroll with two fingers.
- **Extender** creates a separate desktop with H.264 video at up to 30 fps. Check the arrangement in macOS Displays to see which edge to drag a window across. Rotate the phone for portrait or landscape. Tap directly, drag or pinch to zoom locally up to 5×.
- **Bridge** transfers text, screenshots and files up to 25 MiB each. Drop photos, text or files anywhere in the feed. Open Bridge from the stream toolbar to reuse your current connection. The in-memory history holds up to 30 items or 64 MiB. Clear it in Bridge or quit the Mac app.

On reconnect, Linka reads saved macOS display arrangements to find a single compatible layout for the current main display and phone dimensions. It starts the virtual screen in the saved orientation before following the phone. If the main display uses a non-default mode and no unique compatible layout is found, Linka blocks Extender. If a switch from Trackpad to Extender is blocked, Android opens the QR scanner once. Scan the Mac code to reconnect directly in Extender. A new pairing cannot override a display safety check.

Extender relies on a private macOS virtual display API. macOS can recall a different resolution when a display connects. Linka checks for a change and can stop the virtual display if it detects one. It does not force a resolution on your physical monitor.

The optional Rust protocol tests run with `cd rust && cargo test --locked`.
