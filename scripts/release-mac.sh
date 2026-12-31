#!/bin/bash
# Build, sign (Developer ID), notarize, staple, check and zip the Mac app.
#
#   scripts/release-mac.sh               # makes build/release/FilesBackups-<version>-mac.zip
#   PUBLISH=1 scripts/release-mac.sh     # also creates the GitHub release
#
# Version: MARKETING_VERSION / CURRENT_PROJECT_VERSION in project.yml.
# ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (optional) let Xcode create the
# signing profile and notarize without an Apple Account signed in to Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
TEAM_ID="${TEAM_ID:-MF8J7AY2X3}"
REPO="${REPO:-ZSturman/Files-and-Backups-Public}"
VERSION="$(awk -F'"' '/MARKETING_VERSION:/ {print $2; exit}' project.yml)"
BUILD="$(awk -F'"' '/CURRENT_PROJECT_VERSION:/ {print $2; exit}' project.yml)"
OUT=build/release
ARCHIVE="$OUT/mac.xcarchive"
ZIP="$OUT/FilesBackups-$VERSION-mac.zip"
AUTH=()
if [[ -n "${ASC_KEY_ID:-}" ]]; then
  AUTH=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

xcodegen generate >/dev/null
mkdir -p "$OUT"
rm -rf "$ARCHIVE" "$OUT/export" "$OUT/notarized" "$ZIP"
xcodebuild archive -project FilesBackups.xcodeproj -scheme FilesBackups -destination 'generic/platform=macOS' \
  -derivedDataPath build/DerivedData-mac -archivePath "$ARCHIVE" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
  DEVELOPMENT_TEAM="$TEAM_ID" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  "OTHER_CFLAGS=\$(inherited) '-ffile-prefix-map=$PWD=.'" -quiet
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist scripts/ExportOptions-notarize.plist \
  -exportPath "$OUT/export" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} -quiet
for _ in $(seq 1 60); do
  xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT/notarized" ${AUTH[@]+"${AUTH[@]}"} >/dev/null 2>&1 && break
  sleep 20
done
APP="$(find "$OUT/notarized" -maxdepth 1 -name '*.app' | head -1)"
xcrun stapler validate "$APP"
codesign --verify --deep --strict "$APP"
spctl --assess --type execute --verbose "$APP"
if grep -rlaE "/Users/[a-z]" "$APP"; then echo "The app contains a personal folder path (files above)." >&2; exit 1; fi
ditto -c -k --keepParent "$APP" "$ZIP"
SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
echo "Built $ZIP ($VERSION build $BUILD) sha256=$SHA"

if [[ "${PUBLISH:-0}" == 1 ]]; then
  NOTES="docs/releases/v$VERSION.md"
  [[ -f "$NOTES" ]] || { echo "Missing release notes $NOTES" >&2; exit 1; }
  { cat "$NOTES"; printf '\n\nSHA-256 (`%s`): `%s`\n' "$(basename "$ZIP")" "$SHA"; } > "$OUT/notes.md"
  gh release create "v$VERSION" "$ZIP" --repo "$REPO" --title "Files & Backups $VERSION" --notes-file "$OUT/notes.md"
fi
