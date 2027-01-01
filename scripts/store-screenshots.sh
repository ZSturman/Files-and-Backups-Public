#!/usr/bin/env bash
# App Store and README screenshots from the app's own made-up files and backups. No server needed.
#   scripts/store-screenshots.sh <simulator name or udid> build/shots-iphone
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR="${1:-iPhone 17 Pro Max}"; OUT="${2:-build/shots}"
case "$SIMULATOR" in *-*-*-*-*) WHERE="id=$SIMULATOR";; *) WHERE="platform=iOS Simulator,name=$SIMULATOR";; esac
xcodegen generate >/dev/null
export TEST_RUNNER_FB_STORE_SCREENSHOTS=1
xcrun simctl boot "$SIMULATOR" 2>/dev/null || true
xcrun simctl status_bar "$SIMULATOR" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4 || true
rm -rf build/StoreScreenshots.xcresult "$OUT"
xcodebuild test -project FilesBackups.xcodeproj -scheme FilesBackups -destination "$WHERE" \
  -only-testing:FilesBackupsUITests/StoreScreenshotTests -derivedDataPath build/DerivedData-ios \
  -resultBundlePath build/StoreScreenshots.xcresult CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|Test Case|\*\* TEST" || true
xcrun xcresulttool export attachments --path build/StoreScreenshots.xcresult --output-path "$OUT" >/dev/null
python3 - "$OUT" <<'P'
import json, os, re, sys
out = sys.argv[1]
for test in json.load(open(out + "/manifest.json")):
    for a in test["attachments"]:
        name = re.sub(r"_\d+_[0-9A-F-]{36}", "", a["suggestedHumanReadableName"])
        source = f"{out}/{a['exportedFileName']}"
        os.rename(source, f"{out}/{name}") if name.startswith("store-") else os.remove(source)
os.remove(out + "/manifest.json")
P
ls "$OUT"
