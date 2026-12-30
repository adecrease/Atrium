#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$HOME/Library/Application Support/Atrium/plugins/roomba"
PRODUCT="atrium-plugin-roomba"

echo "Building external plugin ${PRODUCT} (release)..."
cd "$ROOT_DIR"
swift build -c release --product "$PRODUCT"

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/$PRODUCT"

if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: compiled plugin binary not found at $BIN_PATH" >&2
  exit 1
fi

mkdir -p "$PLUGIN_DIR"
cp "$BIN_PATH" "$PLUGIN_DIR/$PRODUCT"
chmod 755 "$PLUGIN_DIR/$PRODUCT"
codesign --force --sign - "$PLUGIN_DIR/$PRODUCT"

"$PLUGIN_DIR/$PRODUCT" --print-manifest > "$PLUGIN_DIR/manifest.json"
chmod 600 "$PLUGIN_DIR/manifest.json"

echo "Installed external plugin to $PLUGIN_DIR"
