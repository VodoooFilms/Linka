#!/bin/bash
# Builds Linka.app (the Mac app that unites both sides) from the LinkaApp target.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/macos/.build/Linka.app"

cd "$ROOT/macos"
swift build -c release --product LinkaApp

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/LinkaApp "$APP/Contents/MacOS/Linka"
cp Sources/LinkaApp/Resources/LinkaLogo.png "$APP/Contents/Resources/LinkaLogo.png"
cp Sources/LinkaApp/Resources/linka.icns "$APP/Contents/Resources/linka.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Linka 2</string>
    <key>CFBundleDisplayName</key><string>Linka 2</string>
    <key>CFBundleIdentifier</key><string>app.linka.mac</string>
    <key>CFBundleExecutable</key><string>Linka</string>
    <key>CFBundleIconFile</key><string>linka</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>2.4.2</string>
    <key>CFBundleVersion</key><string>25</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSLocalNetworkUsageDescription</key><string>Linka usa la red local para conectar tu Android como segunda pantalla o trackpad.</string>
    <key>NSAppleEventsUsageDescription</key><string>Linka controla tu Mac desde tu Android.</string>
    <key>NSScreenCaptureUsageDescription</key><string>Linka captura la pantalla para mostrarla en tu Android.</string>
    <key>NSAccessibilityDescription</key><string>Linka necesita Accesibilidad para mover el cursor y escribir desde tu Android.</string>
</dict>
</plist>
PLIST

# Use a real signing identity for repeatable TCC attribution where available.
# Never accept an unsigned build or trust an identifier alone.
printf 'designated => identifier "app.linka.mac"\n' > "$ROOT/macos/.build/linkarc.txt"
codesign --force --deep --sign "${LINKA_SIGN_IDENTITY:--}" --identifier app.linka.mac -r "$ROOT/macos/.build/linkarc.txt" "$APP"
codesign --verify --strict --verbose=2 "$APP"
echo "Built: $APP"
