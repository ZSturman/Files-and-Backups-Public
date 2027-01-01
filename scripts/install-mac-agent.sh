#!/usr/bin/env bash
# Builds the standalone Mac backup companion and installs it outside this
# checkout, in ~/Library/Application Support/FilesBackups.
#
#   scripts/install-mac-agent.sh            # build + install; switch an existing schedule to it
#   scripts/install-mac-agent.sh --launchd  # also install the LaunchAgents the first time
#
# The tool sits in a small background app ("Files & Backups Helper"), so macOS
# shows that name when it asks for Desktop, Documents or Downloads. An existing
# schedule keeps using the old version until the new one can read every folder
# it backs up (waits up to WAIT_SECONDS, default 60, for you to click Allow).
# It never starts while a backup is running and does not configure any backup.
# FILES_BACKUPS_HOME redirects everything to an isolated fixture directory.
set -euo pipefail
cd "$(dirname "$0")/../Packages/FileCore"

HOME_DIR="${FILES_BACKUPS_HOME:-$HOME/Library/Application Support/FilesBackups}"
BIN="$HOME_DIR/bin/fbbackup-agent"
APP="$HOME_DIR/Files & Backups Helper.app"
LABEL=com.zacharysturman.filesbackups.agent
REQUESTS=com.zacharysturman.filesbackups.requests
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

swift build -c release --product fbbackup-agent
mkdir -p "$HOME_DIR/bin" "$HOME_DIR/logs"
chmod 700 "$HOME_DIR" "$HOME_DIR/bin"

busy() { pgrep -f "FilesBackups/.*fbbackup-agent (tick|run|restore|serve-requests)" >/dev/null; }
if [[ -z "${FILES_BACKUPS_HOME:-}" ]] && busy; then
  echo "A backup or restore is running. Nothing was changed; try again when it is done." >&2; exit 1
fi

NEW="$HOME_DIR/.helper.new.app"
rm -rf "$NEW"; mkdir -p "$NEW/Contents/MacOS"
install -m 755 .build/release/fbbackup-agent "$NEW/Contents/MacOS/fbbackup-agent"
WHY="Your backups include files in this folder. They are only read, never changed."
cat > "$NEW/Contents/Info.plist" <<PLISTEND
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.zacharysturman.filesbackups.helper</string>
  <key>CFBundleName</key><string>Files &amp; Backups Helper</string>
  <key>CFBundleDisplayName</key><string>Files &amp; Backups Helper</string>
  <key>CFBundleExecutable</key><string>fbbackup-agent</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSDesktopFolderUsageDescription</key><string>$WHY</string>
  <key>NSDocumentsFolderUsageDescription</key><string>$WHY</string>
  <key>NSDownloadsFolderUsageDescription</key><string>$WHY</string>
  <key>NSRemovableVolumesUsageDescription</key><string>Backups can be stored on an attached drive.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>Backups can be stored on a network drive.</string>
</dict></plist>
PLISTEND
# A stable signature keeps the permissions macOS granted across updates.
IDENTITY="$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)"
codesign --force --options runtime --sign "${IDENTITY:--}" "$NEW"
rm -rf "$APP"; mv "$NEW" "$APP"
TOOL="$APP/Contents/MacOS/fbbackup-agent"

link() { # bin/fbbackup-agent stays the documented command
  if [[ -f "$BIN" && ! -L "$BIN" ]]; then mv -f "$BIN" "$BIN.previous"; fi
  ln -sfn "../Files & Backups Helper.app/Contents/MacOS/fbbackup-agent" "$BIN"
}

if [[ -z "${FILES_BACKUPS_HOME:-}" && -f "$PLIST" ]] && launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  # Ask under launchd, the way backups run: Terminal's own permissions differ.
  CHECK=com.zacharysturman.filesbackups.access-check
  OUT="$HOME_DIR/logs/access-check.log"; rm -f "$OUT"
  launchctl remove "$CHECK" 2>/dev/null || true
  launchctl submit -l "$CHECK" -o "$OUT" -e "$OUT" -- "$TOOL" access-check
  echo "Checking folder access. If macOS asks for \"Files & Backups Helper\", click Allow."
  for _ in $(seq "${WAIT_SECONDS:-60}"); do grep -q finished "$OUT" 2>/dev/null && break; sleep 1; done
  launchctl remove "$CHECK" || true
  cat "$OUT" 2>/dev/null || true
  if ! grep -q finished "$OUT" 2>/dev/null || grep -q "NOT READABLE" "$OUT"; then
    echo "The new helper cannot read every folder yet. The previous version keeps running; nothing else changed." >&2
    exit 1
  fi
  while busy; do sleep 10; done
  link
  "$TOOL" install-launchagent
else
  link
  if [[ "${1:-}" == "--launchd" ]]; then "$TOOL" install-launchagent; fi
fi
echo "Installed $TOOL"
