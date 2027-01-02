#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Atrium"
APP_DIR="$ROOT_DIR/dist/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "Building ${APP_NAME} and atrium-cli (release)..."
cd "$ROOT_DIR"
swift build -c release --product "$APP_NAME"
swift build -c release --product atrium-cli

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"
CLI_PATH="$BIN_DIR/atrium-cli"

if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
if [[ -f "$CLI_PATH" ]]; then
  cp "$CLI_PATH" "$MACOS_DIR/atrium-cli"
fi

# Build macOS AppIcon.icns from Resources/AppIcon-1024.png (generating PNG if missing)
ICON_PNG="$ROOT_DIR/Resources/AppIcon-1024.png"
ICON_ICNS="$ROOT_DIR/Resources/AppIcon.icns"
if [[ ! -f "$ICON_PNG" && -f "$ROOT_DIR/Scripts/generate-icon.swift" ]]; then
  swift "$ROOT_DIR/Scripts/generate-icon.swift" "$ICON_PNG"
fi
if [[ -f "$ICON_PNG" ]]; then
  ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET_DIR"
  for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$ICON_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET_DIR" -o "$ICON_ICNS"
  cp "$ICON_ICNS" "$RESOURCES_DIR/AppIcon.icns"
  rm -rf "$(dirname "$ICONSET_DIR")"
fi

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Atrium</string>
    <key>CFBundleExecutable</key>
    <string>Atrium</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.atrium.Atrium</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Atrium</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Atrium connects to smart-home devices and exposes HomeKit bridges and cameras on your local network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_hap._tcp</string>
        <string>_matterc._udp</string>
        <string>_matter._tcp</string>
    </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_DIR"
echo "Built $APP_DIR"

if [[ -x "$ROOT_DIR/Scripts/install-concord4-plugin.sh" ]]; then
  "$ROOT_DIR/Scripts/install-concord4-plugin.sh"
fi

if [[ -x "$ROOT_DIR/Scripts/install-nest-plugin.sh" ]]; then
  "$ROOT_DIR/Scripts/install-nest-plugin.sh"
fi

if [[ -x "$ROOT_DIR/Scripts/install-lutron-plugin.sh" ]]; then
  "$ROOT_DIR/Scripts/install-lutron-plugin.sh"
fi

if [[ -x "$ROOT_DIR/Scripts/install-dyson-plugin.sh" ]]; then
  "$ROOT_DIR/Scripts/install-dyson-plugin.sh"
fi

if [[ -x "$ROOT_DIR/Scripts/install-roomba-plugin.sh" ]]; then
  "$ROOT_DIR/Scripts/install-roomba-plugin.sh"
fi

if [[ -x "$ROOT_DIR/Scripts/install-rainbird-plugin.sh" ]]; then
  "$ROOT_DIR/Scripts/install-rainbird-plugin.sh"
fi

echo "Launch with: open \"$APP_DIR\""
