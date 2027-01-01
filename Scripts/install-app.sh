#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Atrium"
DIST_APP="$ROOT_DIR/dist/${APP_NAME}.app"
TARGET_APP="/Applications/${APP_NAME}.app"
DAEMON_PLIST="/Library/LaunchDaemons/dev.atrium.hub.plist"
DAEMON_LABEL="dev.atrium.hub"
NO_LAUNCH=false

for arg in "$@"; do
  case "$arg" in
    --no-launch) NO_LAUNCH=true ;;
    *)
      echo "Usage: $0 [--no-launch]" >&2
      exit 2
      ;;
  esac
done

echo "==> Building ${APP_NAME}.app and all external plugins..."
"$ROOT_DIR/Scripts/build-app.sh"

if [[ ! -d "$DIST_APP" ]]; then
  echo "Error: $DIST_APP was not created." >&2
  exit 1
fi

echo "==> Stopping any running ${APP_NAME}.app UI instance..."
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  osascript -e 'tell application "Atrium" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
      break
    fi
    sleep 0.3
  done
  if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    pkill -x "$APP_NAME" || true
    sleep 0.5
  fi
fi

echo "==> Installing to ${TARGET_APP}..."
TMP_STAGE="/Applications/.${APP_NAME}.app.staging.$$"
rm -rf "$TMP_STAGE"
ditto "$DIST_APP" "$TMP_STAGE"
rm -rf "$TARGET_APP"
mv "$TMP_STAGE" "$TARGET_APP"

echo "==> Installed ${TARGET_APP}"

if [[ -f "$DAEMON_PLIST" ]]; then
  echo "==> Detected system LaunchDaemon (${DAEMON_LABEL}); restarting daemon..."
  if sudo -n launchctl kickstart -k "system/${DAEMON_LABEL}" >/dev/null 2>&1; then
    echo "==> Restarted system/${DAEMON_LABEL}"
    sleep 2
  else
    echo "Note: Run 'sudo launchctl kickstart -k system/${DAEMON_LABEL}' to load the updated daemon binary."
  fi
fi

if [[ "$NO_LAUNCH" == "false" ]]; then
  echo "==> Launching ${TARGET_APP}..."
  sleep 1
  if ! open "$TARGET_APP"; then
    sleep 1
    open -n "$TARGET_APP"
  fi
fi
