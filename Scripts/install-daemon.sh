#!/usr/bin/env bash
set -euo pipefail

PLIST_LABEL="dev.atrium.hub"
PLIST_PATH="/Library/LaunchDaemons/${PLIST_LABEL}.plist"
CLI_BIN="/Applications/Atrium.app/Contents/MacOS/atrium-cli"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "This script installs a system-wide pre-login LaunchDaemon and requires sudo."
  echo "Re-running with sudo..."
  exec sudo "$0" "$@"
fi

TARGET_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console)}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  echo "Error: Could not determine non-root target macOS user. Pass TARGET_USER=<username>." >&2
  exit 1
fi

TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory | awk '{print $2}')"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
DATA_DIR="${TARGET_HOME}/Library/Application Support/Atrium"
LOGS_DIR="${TARGET_HOME}/Library/Logs/Atrium"

if [[ ! -x "$CLI_BIN" ]]; then
  echo "Error: ${CLI_BIN} not found. Run ./Scripts/install-app.sh first." >&2
  exit 1
fi

# Check FileVault status (informational warning only)
if fdesetup status 2>/dev/null | grep -qi "FileVault is On"; then
  echo "Note: FileVault is On — macOS requires one unlock at boot before LaunchDaemons can start."
fi

echo "==> Preparing Atrium directories for user '${TARGET_USER}'..."
mkdir -p "${DATA_DIR}/run" "${LOGS_DIR}"
chown -R "${TARGET_USER}:${TARGET_GROUP}" "${DATA_DIR}" "${LOGS_DIR}"

echo "==> Stopping any standalone Atrium.app instance..."
if pgrep -x Atrium >/dev/null 2>&1; then
  su - "$TARGET_USER" -c "osascript -e 'tell application \"Atrium\" to quit'" >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! pgrep -x Atrium >/dev/null 2>&1; then
      break
    fi
    sleep 0.3
  done
  if pgrep -x Atrium >/dev/null 2>&1; then
    pkill -x Atrium || true
    sleep 0.5
  fi
fi

echo "==> Unloading any previous ${PLIST_LABEL} LaunchDaemon..."
launchctl bootout "system/${PLIST_LABEL}" >/dev/null 2>&1 || true
sleep 0.5

echo "==> Writing ${PLIST_PATH}..."
# Note: Runs as root (no UserName key) so macOS 15+ Local Network Privacy (Apple TN3179)
# exempts the daemon and its external LAN plugin processes (Dyson, Lutron, Roomba, Protect)
# from silent pre-login socket blocks, while using --data-dir / --logs-dir for ${TARGET_USER}'s Atrium store.
cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_LABEL}</string>

    <key>ProgramArguments</key>
    <array>
        <string>${CLI_BIN}</string>
        <string>run</string>
        <string>--daemon</string>
        <string>--data-dir</string>
        <string>${DATA_DIR}</string>
        <string>--logs-dir</string>
        <string>${LOGS_DIR}</string>
    </array>

    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>${TARGET_HOME}</string>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>

    <key>WorkingDirectory</key>
    <string>${DATA_DIR}</string>

    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>ExitTimeOut</key>
    <integer>15</integer>

    <key>StandardOutPath</key>
    <string>${LOGS_DIR}/daemon-stdout.log</string>
    <key>StandardErrorPath</key>
    <string>${LOGS_DIR}/daemon-stderr.log</string>
</dict>
</plist>
PLIST

chown root:wheel "$PLIST_PATH"
chmod 644 "$PLIST_PATH"
plutil -lint "$PLIST_PATH"

echo "==> Bootstrapping system/${PLIST_LABEL}..."
launchctl bootstrap system "$PLIST_PATH"
launchctl enable "system/${PLIST_LABEL}"
launchctl kickstart -k "system/${PLIST_LABEL}"

echo "==> Waiting for Atrium daemon to initialize..."
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if su - "$TARGET_USER" -c "\"${CLI_BIN}\" daemon status" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

su - "$TARGET_USER" -c "\"${CLI_BIN}\" daemon status" || true

# Launch Atrium.app in lightweight Menu Bar companion mode if a GUI user is logged in
if [[ -d "/Applications/Atrium.app" ]]; then
  echo "==> Opening Atrium.app in Menu Bar companion mode..."
  su - "$TARGET_USER" -c "open /Applications/Atrium.app" >/dev/null 2>&1 || true
fi

echo ""
echo "Installed pre-login LaunchDaemon: ${PLIST_PATH}"
echo "  Status:    sudo launchctl print system/${PLIST_LABEL}"
echo "  Restart:   sudo launchctl kickstart -k system/${PLIST_LABEL}"
echo "  Uninstall: sudo ./Scripts/uninstall-daemon.sh"
