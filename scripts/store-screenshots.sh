#!/usr/bin/env bash
# App Store and README screenshots from made-up files (Docker Samba fixture on 127.0.0.1).
#   scripts/smb-fixture.sh start && scripts/store-screenshots.sh "iPhone 17 Pro Max" build/shots-iphone
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR="${1:-iPhone 17 Pro Max}"; OUT="${2:-build/shots}"
eval "$(scripts/smb-fixture.sh env)"
docker exec files-backups-smb-fixture sh -c 'cd /shared && [ -d Photos ] || {
  mkdir -p "Photos/Lake Weekend" "Photos/Garden" Documents Recipes Music Projects
  f() { head -c "$2" /dev/urandom > "$1"; }
  for i in 1 2 3 4 5 6; do f "Photos/Lake Weekend/Lake $i.jpg" 2400000; f "Photos/Garden/Garden $i.jpg" 1900000; done
  f Documents/Insurance.pdf 840000; f Documents/Lease.pdf 420000; f Projects/Birdhouse.pdf 1300000
  f Recipes/Bread.pdf 220000; f Recipes/Soup.pdf 180000; f Music/Demo.m4a 5200000
  f "Reading list.txt" 1800; f "Trip budget.xlsx" 64000; chown -R fixture:smb /shared/*; }'
xcodegen generate >/dev/null
for key in HOST PORT SHARE USER PASSWORD; do n="FB_SMB_TEST_$key"; export "TEST_RUNNER_$n=${!n}"; done
export TEST_RUNNER_FB_STORE_SCREENSHOTS=1
xcrun simctl boot "$SIMULATOR" 2>/dev/null || true
xcrun simctl status_bar "$SIMULATOR" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4 || true
rm -rf build/StoreScreenshots.xcresult "$OUT"
xcodebuild test -project FilesBackups.xcodeproj -scheme FilesBackups -destination "platform=iOS Simulator,name=$SIMULATOR" \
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
