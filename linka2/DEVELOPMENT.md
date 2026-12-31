# Linka 2

[Guided Extender setup report (Spanish)](REPORTE-GUIA-EXTENDER.md) · [Bridge report (Spanish)](REPORTE-2.3.1.md)

The Mac app listens on TCP 37920. Open Linka 2 on the Mac and select the saved Mac on Android, or scan the QR for first pairing. The screen and input permissions are independent.

- Bridge exchanges text, files and images with the paired Mac. Open Bridge on the phone to sync. The temporary history resets when another phone opens Bridge, when cleared or when the Mac app quits. Each item can be up to 25 MiB.
- Trackpad (Freepad) streams a monochrome reference capped at 640 pixels on the long edge and 15 fps. Touch is relative.
- Extend uses an independent full-color virtual desktop at up to 30 fps. On a Mac with no compatible saved layout for its main display mode, Linka offers a one-time guided setup: after explicit consent on the Mac it adds a temporary Linka display, the user restores the main mode and arranges Linka in Displays, and Linka finishes automatically. Linka never changes the physical display settings; Android waits without rescanning the QR or switching to Trackpad.

## Layout

```
macos/     Swift host daemon (Pairing/Handshake, ProfileStore, DisplayManager,
           ScreenCaptureKit + VideoToolbox, CGEvent injector) + `linka-check`
android/   Kotlin client (mDNS listener, MediaCodec decoder, TrackpadEngine,
           StreamActivity with mode toggle, keyboard/voice → TEXT)
shared/    PROTOCOL.md + vectors.json (must pass on both platforms)
```

## Build & run

Run `make check` for Swift tests and `bash scripts/build-mac-app.sh` to package the native app. Set `LINKA_SIGN_IDENTITY` for signed updates. The default is ad hoc. Run `cd macos && swift run vdprobe` for read-only display diagnostics.

### Android app

```sh
cd android
export JAVA_HOME=$(/usr/libexec/java_home -v 17)   # or your JDK 17 path
export ANDROID_HOME=$HOME/Library/Android/sdk
./gradlew assembleDebug testDebugUnitTest
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

Or from the repo root: `make check`, `make android`, `make host`.

## License

MIT. The CGVirtualDisplay declaration pattern follows UseThatScreen (MIT,
github.com/efekurucay/usethatscreen); Linka 2's own code is new.
