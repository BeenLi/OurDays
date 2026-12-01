#!/usr/bin/env bash
# Builds the Mac (Catalyst) app for download outside the Mac App Store:
# archive with DIRECT_DISTRIBUTION → export signed with Developer ID → notarize
# and staple the app → wrap it in a DMG → sign, notarize and staple the DMG →
# write docs/site/mac/latest.json, the feed the DMG build checks for updates.
#
# It never uploads anything. The commands to publish are printed at the end.
#
# One-time setup on the Mac that runs it (see docs/mac-dmg.md):
#   1. A "Developer ID Application" certificate for team 3SF92B92JF in the login
#      keychain (Xcode → Settings → Accounts → Manage Certificates → +).
#   2. Notary credentials stored under one name:
#        xcrun notarytool store-credentials OurDays-notary --apple-id <id> --team-id 3SF92B92JF
#
# Usage: Scripts/release-mac-dmg.sh [--skip-notarize]
#   NOTARY_PROFILE  keychain profile name (default OurDays-notary)
#   OUTPUT_DIR      where the archive, app and DMG go (default build/mac-dmg)
#   NOTES_ZH / NOTES_EN  one-paragraph release notes for latest.json (optional)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

TEAM_ID="3SF92B92JF"
BUNDLE_ID="com.leeberty.CoupleCalendar"
CONTAINER_ID="iCloud.com.leeberty.CoupleCalendar"
NOTARY_PROFILE="${NOTARY_PROFILE:-OurDays-notary}"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/build/mac-dmg}"
EXPORT_OPTIONS="$ROOT_DIR/Scripts/ExportOptions.DeveloperID.plist"
FEED_FILE="$ROOT_DIR/docs/site/mac/latest.json"
SKIP_NOTARIZE=0
[[ "${1:-}" == "--skip-notarize" ]] && SKIP_NOTARIZE=1

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- preflight
step "Preflight"
[[ "$(uname)" == "Darwin" ]] || die "run this on a Mac"

IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' "/Developer ID Application: .*\\($TEAM_ID\\)/ { print \$2; exit }")"
[[ -n "$IDENTITY" ]] || die "no 'Developer ID Application (…$TEAM_ID)' certificate in the keychain. Create one in Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application."
echo "signing identity: $IDENTITY"

if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
    || die "notary profile '$NOTARY_PROFILE' not usable. Run: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <id> --team-id $TEAM_ID"
  echo "notary profile: $NOTARY_PROFILE"
fi

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  echo "warning: the working tree has uncommitted changes; the DMG will contain them." >&2
fi

settings="$(xcodebuild -project OurDays.xcodeproj -scheme OurDays -configuration Release \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' -showBuildSettings 2>/dev/null)"
VERSION="$(awk -F' = ' '/^ *MARKETING_VERSION = / { print $2; exit }' <<<"$settings")"
BUILD="$(awk -F' = ' '/^ *CURRENT_PROJECT_VERSION = / { print $2; exit }' <<<"$settings")"
[[ -n "$VERSION" && -n "$BUILD" ]] || die "could not read MARKETING_VERSION / CURRENT_PROJECT_VERSION"
echo "version $VERSION ($BUILD)"

NAME="OurDays-$VERSION-$BUILD"
ARCHIVE="$OUTPUT_DIR/$NAME-DeveloperID.xcarchive"
EXPORT_DIR="$OUTPUT_DIR/$NAME-export"
APP="$EXPORT_DIR/OurDays.app"
DMG="$OUTPUT_DIR/OurDays-$VERSION.dmg"
rm -rf "$ARCHIVE" "$EXPORT_DIR" "$DMG"
mkdir -p "$OUTPUT_DIR"

# ---------------------------------------------------------------- archive
# The App Store archive is made separately (Xcode → Product → Archive) without
# these two overrides: DIRECT_DISTRIBUTION turns on the update check, and the
# hardened runtime is what notarization requires.
step "Archive (Release, Mac Catalyst, DIRECT_DISTRIBUTION)"
xcodebuild archive \
  -project OurDays.xcodeproj \
  -scheme OurDays \
  -configuration Release \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates \
  ENABLE_HARDENED_RUNTIME=YES \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DIRECT_DISTRIBUTION' \
  | tail -n 5

# ---------------------------------------------------------------- export
step "Export with Developer ID"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -allowProvisioningUpdates \
  | tail -n 5
[[ -d "$APP" ]] || die "export produced no OurDays.app in $EXPORT_DIR"

# ---------------------------------------------------------------- verify
# The DMG build talks to the same CloudKit container as the App Store and iPhone
# builds, in Production. If any of these is missing it would install fine and
# then never sync, so stop here instead.
step "Verify signature and entitlements"
codesign --verify --deep --strict --verbose=2 "$APP"
entitlements="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - - )"
check_entitlement() {
  local key="$1" expected="$2"
  python3 -c '
import json, sys
ents = json.loads(sys.argv[1]); key, expected = sys.argv[2], sys.argv[3]
value = ents.get(key)
ok = value == expected or (isinstance(value, list) and expected in value) or (expected == "true" and value is True)
print(("ok   " if ok else "FAIL ") + key + " = " + json.dumps(value))
sys.exit(0 if ok else 1)
' "$entitlements" "$key" "$expected" || die "entitlement $key is not $expected"
}
check_entitlement com.apple.application-identifier "$TEAM_ID.$BUNDLE_ID"
check_entitlement com.apple.developer.icloud-container-identifiers "$CONTAINER_ID"
check_entitlement com.apple.developer.icloud-container-environment Production
check_entitlement com.apple.developer.icloud-services CloudKit
check_entitlement com.apple.developer.aps-environment production
check_entitlement com.apple.security.app-sandbox true
check_entitlement com.apple.security.personal-information.calendars true
codesign -d --verbose=2 "$APP" 2>&1 | grep -q 'flags=.*runtime' || die "hardened runtime is off"
echo "ok   hardened runtime"
codesign -d --verbose=2 "$APP" 2>&1 | grep -q "Authority=Developer ID Application" || die "not signed with Developer ID"
echo "ok   Developer ID"

MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist" 2>/dev/null || true)"

notarize() {
  local file="$1"
  echo "submitting $(basename "$file") to the notary service…"
  local out
  out="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json || true)"
  echo "$out"
  local status id
  status="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("status",""))
except Exception: print("")' "$out")"
  id="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("id",""))
except Exception: print("")' "$out")"
  if [[ "$status" != "Accepted" ]]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
    die "notarization of $(basename "$file") ended as '$status'"
  fi
}

# ---------------------------------------------------------------- notarize app
if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  step "Notarize and staple the app"
  zip="$OUTPUT_DIR/$NAME.zip"
  rm -f "$zip"
  ditto -c -k --keepParent "$APP" "$zip"
  notarize "$zip"
  rm -f "$zip"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
fi

# ---------------------------------------------------------------- DMG
step "Build the DMG"
staging="$OUTPUT_DIR/dmg-staging"
rm -rf "$staging"
mkdir -p "$staging"
ditto "$APP" "$staging/OurDays.app"
ln -s /Applications "$staging/Applications"
hdiutil create -volname "OurDays $VERSION" -srcfolder "$staging" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
rm -rf "$staging"
codesign --sign "$IDENTITY" --timestamp "$DMG"

if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  step "Notarize and staple the DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  step "Gatekeeper check"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
  spctl --assess --type execute --verbose=2 "$APP"
fi

SHA256="$(shasum -a 256 "$DMG" | awk '{ print $1 }')"
SIZE="$(stat -f %z "$DMG")"

# ---------------------------------------------------------------- feed
# ourdays.cn serves the DMG to people in mainland China (GitHub downloads are
# slow there); the same file is also attached to the GitHub Release.
step "Write docs/site/mac/latest.json"
mkdir -p "$(dirname "$FEED_FILE")"
python3 - "$FEED_FILE" "$VERSION" "$BUILD" "$MIN_MACOS" "$SHA256" "$SIZE" <<'PY'
import json, os, sys
path, version, build, min_macos, sha256, size = sys.argv[1:]
feed = {
    "version": version,
    "build": int(build),
    "downloadURL": f"https://ourdays.cn/mac/OurDays-{version}.dmg",
    "releaseNotesURL": f"https://github.com/BeenLi/OurDays/releases/tag/v{version}",
    "notesZh": os.environ.get("NOTES_ZH") or None,
    "notesEn": os.environ.get("NOTES_EN") or None,
    "minimumSystemVersion": min_macos or None,
    "sha256": sha256,
    "size": int(size),
}
with open(path, "w") as f:
    json.dump(feed, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
cat "$FEED_FILE"

step "Done"
cat <<EOF
DMG:    $DMG
SHA256: $SHA256

To publish (in this order, so nobody is offered a file that is not up yet):
  1. GitHub Release:  gh release upload v$VERSION "$DMG" --clobber
     (create the release first if v$VERSION does not exist yet)
  2. ourdays.cn:      scp "$DMG" tencent:/usr/share/nginx/html/mac/
  3. Update feed:     scp "$FEED_FILE" tencent:/usr/share/nginx/html/mac/latest.json
                      and commit docs/site/mac/latest.json to main (the GitHub copy of the feed).
EOF
