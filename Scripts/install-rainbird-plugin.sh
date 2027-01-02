#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGINS_ROOT="${HOME}/Library/Application Support/Atrium/plugins"
PLUGIN_DIR="${PLUGINS_ROOT}/rainbird"
BIN_NAME="atrium-plugin-rainbird"

echo "Building external plugin ${BIN_NAME} (release)..."
cd "$ROOT_DIR"
swift build -c release --product "$BIN_NAME"

BIN_PATH="$(swift build -c release --show-bin-path)/$BIN_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: compiled plugin binary not found at $BIN_PATH" >&2
  exit 1
fi

mkdir -p "$PLUGIN_DIR"
cp "$BIN_PATH" "$PLUGIN_DIR/$BIN_NAME"
chmod 755 "$PLUGIN_DIR/$BIN_NAME"
codesign --force --sign - "$PLUGIN_DIR/$BIN_NAME"

"$PLUGIN_DIR/$BIN_NAME" --print-manifest > "$PLUGIN_DIR/manifest.json"
chmod 600 "$PLUGIN_DIR/manifest.json"

echo "Installed external plugin to $PLUGIN_DIR"
