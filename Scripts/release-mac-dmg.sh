#!/usr/bin/env bash
# Builds the Mac (Catalyst) app for download outside the Mac App Store:
# archive with DIRECT_DISTRIBUTION → export signed with Developer ID → notarize
# and staple the app → wrap it in a DMG → sign, notarize and staple the DMG →
# write docs/site/mac/latest.json, the feed the DMG build checks for updates.
#
# It never uploads anything. The commands to publish are printed at the end.
#
# Credentials, either of (see docs/mac-dmg.md):
#   A. An Xcode account (Admin) allowed to use the cloud-managed Developer ID
#      certificate, which signs the app, plus an App Store Connect API key
#      (ASC_KEY_ID + ASC_ISSUER_ID, .p8 in ~/.appstoreconnect/private_keys/) that
#      notarizes (ASC_SIGN_WITH_KEY=1 signs with the key too). No local certificate
#      means the DMG itself stays unsigned; the notarized, stapled app inside is
#      what Gatekeeper checks.
#   B. A local "Developer ID Application" certificate (only the Account Holder can
#      create it) plus notary credentials stored as a keychain profile:
#        xcrun notarytool store-credentials OurDays-notary --apple-id <id> --team-id 3SF92B92JF
#      Then the DMG is signed, notarized and stapled as well.
#
# Usage: Scripts/release-mac-dmg.sh [--skip-notarize | --dmg-only]
#   --dmg-only  rebuild just the DMG (and latest.json) around the app already
#               exported and stapled in OUTPUT_DIR, e.g. after changing its look
#   ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_PATH  API key (A)
#   NOTARY_PROFILE  keychain profile name for B (default OurDays-notary)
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
step() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

SKIP_NOTARIZE=0
DMG_ONLY=0
case "${1:-}" in
  --skip-notarize) SKIP_NOTARIZE=1 ;;
  --dmg-only) DMG_ONLY=1 ;;
  "") ;;
  *) die "unknown option $1" ;;
esac


# ---------------------------------------------------------------- preflight
step "Preflight"
[[ "$(uname)" == "Darwin" ]] || die "run this on a Mac"

AUTH_ARGS=()
USE_API_KEY=0
NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
if [[ -n "${ASC_KEY_ID:-}" ]]; then
  [[ -n "${ASC_ISSUER_ID:-}" ]] || die "ASC_KEY_ID is set but ASC_ISSUER_ID is not"
  ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
  [[ -f "$ASC_KEY_PATH" ]] || die "API key file not found: $ASC_KEY_PATH"
  USE_API_KEY=1
  AUTH_ARGS=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
  NOTARY_AUTH=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
  echo "App Store Connect API key: $ASC_KEY_ID"
fi

# Cloud-managed Developer ID signing needs a per-user permission in App Store
# Connect that API keys may not carry, while the Admin account signed in to Xcode
# does. So by default archive/export use the Xcode account and the key only
# notarizes; ASC_SIGN_WITH_KEY=1 makes xcodebuild use the key too.
SIGN_AUTH_ARGS=()
if [[ $USE_API_KEY -eq 1 && "${ASC_SIGN_WITH_KEY:-0}" == "1" ]]; then
  SIGN_AUTH_ARGS=("${AUTH_ARGS[@]}")
fi

IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' "/Developer ID Application: .*\\($TEAM_ID\\)/ { print \$2; exit }")"
if [[ -n "$IDENTITY" ]]; then
  echo "local signing identity: $IDENTITY"
else
  echo "no local Developer ID certificate: Xcode signs the app with the cloud-managed one, the DMG stays unsigned"
fi

if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  xcrun notarytool history "${NOTARY_AUTH[@]}" >/dev/null 2>&1 \
    || die "notary credentials not usable (${NOTARY_AUTH[*]}). Set ASC_KEY_ID/ASC_ISSUER_ID, or run: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <id> --team-id $TEAM_ID"
  echo "notary credentials: ok"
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
if [[ $DMG_ONLY -eq 1 ]]; then
  [[ -d "$APP" ]] || die "--dmg-only needs an exported app at $APP"
  xcrun stapler validate "$APP" >/dev/null || die "$APP has no stapled notarization ticket"
  rm -f "$DMG"
else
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
  ${SIGN_AUTH_ARGS[@]+"${SIGN_AUTH_ARGS[@]}"} \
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
  ${SIGN_AUTH_ARGS[@]+"${SIGN_AUTH_ARGS[@]}"} \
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
# Read the signature once: grep -q on a pipe exits early and, under pipefail,
# codesign's SIGPIPE would fail the check even when it matched.
signature="$(codesign -d --verbose=2 "$APP" 2>&1)"
grep -q 'flags=.*runtime' <<<"$signature" || die "hardened runtime is off"
echo "ok   hardened runtime"
grep -q "Authority=Developer ID Application" <<<"$signature" || die "not signed with Developer ID"
echo "ok   Developer ID"

fi # DMG_ONLY

MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist" 2>/dev/null || true)"

json_field() {
  python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get(sys.argv[2],""))
except Exception: print("")' "$1" "$2"
}

# Submit, then wait on the submission id. Waiting is separate so a dropped
# connection or a sleeping Mac only costs a retry of the wait: the submission
# keeps going on Apple's side (a team's first ones can take an hour or more).
notarize() {
  local file="$1" out id status="" attempt
  echo "submitting $(basename "$file") to the notary service…"
  out="$(xcrun notarytool submit "$file" "${NOTARY_AUTH[@]}" --output-format json)" || die "upload to the notary service failed"
  id="$(json_field "$out" id)"
  [[ -n "$id" ]] || die "notary service returned no submission id: $out"
  echo "submission $id"
  for attempt in 1 2 3 4 5 6; do
    out="$(xcrun notarytool wait "$id" "${NOTARY_AUTH[@]}" --timeout 2h --output-format json 2>/dev/null || true)"
    status="$(json_field "$out" status)"
    [[ -n "$status" && "$status" != "In Progress" ]] && break
    echo "still waiting on $id (attempt $attempt)…"
    sleep 30
  done
  echo "status: $status"
  if [[ "$status" != "Accepted" ]]; then
    xcrun notarytool log "$id" "${NOTARY_AUTH[@]}" || true
    die "notarization of $(basename "$file") ended as '${status:-unknown}' (resume later with: xcrun notarytool wait $id)"
  fi
}

# ---------------------------------------------------------------- notarize app
if [[ $SKIP_NOTARIZE -eq 0 && $DMG_ONLY -eq 0 ]]; then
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
# dmgbuild writes the Finder window layout (background with the drag hint, icon
# positions, no toolbar) straight into the image's .DS_Store, so no Finder
# scripting is needed. It lives in a throwaway venv under the output folder.
DMG_DIR="$ROOT_DIR/Scripts/dmg"
venv="$OUTPUT_DIR/.dmgbuild-venv"
if [[ ! -x "$venv/bin/dmgbuild" ]]; then
  python3 -m venv "$venv"
  "$venv/bin/pip" install --quiet --disable-pip-version-check 'dmgbuild>=1.6,<2'
fi
background="$OUTPUT_DIR/dmg-background.tiff"
tiffutil -cathidpicheck "$DMG_DIR/background.png" "$DMG_DIR/background@2x.png" -out "$background" >/dev/null
volume_icon="$APP/Contents/Resources/AppIcon.icns"
[[ -f "$volume_icon" ]] || volume_icon=""
"$venv/bin/dmgbuild" \
  -s "$DMG_DIR/dmgbuild-settings.py" \
  -D app="$APP" \
  -D background="$background" \
  -D volume_icon="$volume_icon" \
  "OurDays $VERSION" "$DMG"
rm -f "$background"
if [[ -n "$IDENTITY" ]]; then
  codesign --sign "$IDENTITY" --timestamp "$DMG"
  if [[ $SKIP_NOTARIZE -eq 0 ]]; then
    step "Notarize and staple the DMG"
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
  fi
fi

if [[ $SKIP_NOTARIZE -eq 0 ]]; then
  step "Gatekeeper check (app)"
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
                      ssh tencent 'cp /usr/share/nginx/html/mac/$(basename "$DMG") /usr/share/nginx/html/mac/OurDays.dmg'
                      (OurDays.dmg is the stable link the README and the site button use)
  3. Update feed:     scp "$FEED_FILE" tencent:/usr/share/nginx/html/mac/latest.json
                      and commit docs/site/mac/latest.json to main (the GitHub copy of the feed).
EOF
