#!/usr/bin/env bash
set -euo pipefail

PLIST_LABEL="dev.atrium.hub"
PLIST_PATH="/Library/LaunchDaemons/${PLIST_LABEL}.plist"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "This script removes the system-wide LaunchDaemon and requires sudo."
  exec sudo "$0" "$@"
fi

TARGET_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console)}"
TARGET_HOME=""
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
  TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory | awk '{print $2}')"
fi

echo "==> Stopping and removing system/${PLIST_LABEL}..."
launchctl bootout "system/${PLIST_LABEL}" >/dev/null 2>&1 || true
rm -f "$PLIST_PATH"

if [[ -n "$TARGET_HOME" ]]; then
  rm -f "${TARGET_HOME}/Library/Application Support/Atrium/run/atrium-daemon.json"
fi

echo "Removed ${PLIST_LABEL} LaunchDaemon."
echo "You can now launch /Applications/Atrium.app normally in standalone mode."
