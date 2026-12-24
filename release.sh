#!/bin/bash
# Cut a new release: bump version, archive, sign with Developer ID, notarize
# with Apple, staple, package the DMG, tag, push, and publish to GitHub
# Releases — which is exactly where the in-app updater looks.
#
#   ./release.sh 1.4.0 "What changed in this version"
#
# If Apple is slow and the wait times out, pick up the SAME upload (no new
# version bump, no re-archive) with:
#
#   RESUME=1 ./release.sh 1.4.0 "notes"
#
# Build + notarize + package WITHOUT publishing (to test the real signed build
# locally first): NO_PUBLISH=1 ./release.sh 1.4.0. Publish it afterwards with
# RESUME=1 ./release.sh 1.4.0 "notes".
#
# Requirements:
#   * Team CH6CSBA54G's "Developer ID Application" certificate in the login
#     keychain.
#   * To talk to Apple, either of:
#       - an App Store Connect API key. Put these in the environment, or in
#         release.env next to this script (git-ignored; keep the .p8 itself
#         outside this folder):
#             ASC_KEY_PATH="$HOME/.private_keys/AuthKey_XXXXXXXXXX.p8"
#             ASC_KEY_ID=XXXXXXXXXX
#             ASC_ISSUER_ID=…        (not needed for an individual key)
#         Xcode doesn't have to be signed in, and the DMG is notarized too.
#       - otherwise, Xcode signed in to the team (Settings → Accounts).
#   * xcodegen (brew install xcodegen) and gh (logged in).
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-}"
NOTES="${2:-}"
if [ -z "$VERSION" ]; then
    echo "usage: ./release.sh <version> [release notes]"
    echo "   eg: ./release.sh 1.4.0 \"Added the file shelf\""
    exit 1
fi

die() { echo "✗ $*" >&2; exit 1; }
say() { echo "▸ $*"; }

# The updater compares plain numbers; "v1.9" or "1.9 beta" would never be offered.
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "Version must look like 1.9.0, not '$VERSION'."

TEAM_ID="CH6CSBA54G"
BUILD_DIR=".release-build"
APP_NAME="MyNotch"

SIGN_IDENTITY=$(security find-identity -v -p codesigning \
    | grep "Developer ID Application:.*($TEAM_ID)" | head -1 | awk '{print $2}' || true)
# ^ the certificate's SHA-1, not its name: with two certificates of the same
#   name in the keychain, signing by name fails as "ambiguous".
[ -n "$SIGN_IDENTITY" ] || die "No 'Developer ID Application' certificate for team $TEAM_ID in the keychain.
  Xcode → Settings → Accounts → (team) → Manage Certificates → + → Developer ID Application"
echo "  signing as: $SIGN_IDENTITY"

# App Store Connect API key, if there is one.
if [ -f release.env ]; then
    git check-ignore -q release.env || die "release.env isn't git-ignored. Fix .gitignore first."
    # shellcheck disable=SC1091
    . ./release.env
fi
USE_KEY=""
if [ -n "${ASC_KEY_PATH:-}" ]; then
    [ -f "$ASC_KEY_PATH" ] || die "ASC_KEY_PATH: no file at $ASC_KEY_PATH"
    [ -n "${ASC_KEY_ID:-}" ] || die "ASC_KEY_PATH is set but ASC_KEY_ID isn't."
    USE_KEY=1
    echo "  notarizing with API key $ASC_KEY_ID"
fi

notary() {   # <notarytool command> [arguments…]
    local cmd="$1"; shift
    xcrun notarytool "$cmd" "$@" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" \
        ${ASC_ISSUER_ID:+--issuer "$ASC_ISSUER_ID"}
}

# Upload a file and wait for Apple's answer. The submission id is kept in a
# file, so RESUME=1 waits on the same upload instead of sending it again.
notarize() {   # <file> <id file>
    local id status
    if [ ! -s "$2" ]; then
        # notarytool gives up on a laggy connection; our own uploader is patient.
        if notary submit "$1" --no-wait --output-format json > "$2.json"; then
            id=$(plutil -extract id raw -o - "$2.json") || die "Apple's answer had no submission id: $2.json"
        else
            echo "  upload timed out, trying again more patiently…"
            id=$(ASC_KEY_PATH="$ASC_KEY_PATH" ASC_KEY_ID="$ASC_KEY_ID" ASC_ISSUER_ID="${ASC_ISSUER_ID:-}" \
                 python3 tools/notary-upload.py "$1") || die "Upload to Apple failed: $1"
        fi
        echo "$id" > "$2"
    fi
    id=$(cat "$2")
    echo "  waiting for Apple ($id)"
    notary wait "$id" --timeout "${WAIT_MIN}m" >/dev/null 2>&1 || true      # the real answer is in info
    status=$(notary info "$id" --output-format json | plutil -extract status raw -o - - || true)
    case "$status" in
        Accepted) echo "  notarized" ;;
        "In Progress") die "Still not notarized after $WAIT_MIN minutes. Apple is still processing it.
  Resume (same upload, nothing re-sent): RESUME=1 ./release.sh $VERSION \"notes\"" ;;
        "") die "Couldn't ask Apple for the result. Try again: RESUME=1 ./release.sh $VERSION \"notes\"" ;;
        *) notary log "$id" || true
           rm -f "$2"
           die "Apple's answer: $status. Details above." ;;
    esac
}

# Publishing commits only the version bump, so everything else has to be
# committed already, and has to be what was built.
publish_checks() {
    [ "${NO_PUBLISH:-}" = 1 ] && return 0
    local branch dirty tagged
    branch=$(git branch --show-current)
    [ "$branch" = main ] || die "On branch '$branch'. Releases are cut from main."
    dirty=$(git status --porcelain -- . ':!Info.plist' ':!MyNotch.xcodeproj')
    [ -z "$dirty" ] || die "Commit or remove these first:
$dirty"
    tagged=$(git rev-parse -q --verify "refs/tags/v$VERSION^{commit}" || true)
    [ -z "$tagged" ] || [ "$tagged" = "$(git rev-parse HEAD)" ] \
        || die "v$VERSION is already tagged on another commit. Pick a new version."
}
publish_checks

RESUME="${RESUME:-}"
WAIT_MIN="${NOTARY_WAIT_MIN:-30}"
ARCHIVE="$BUILD_DIR/$APP_NAME.xcarchive"

if [ "$RESUME" = 1 ]; then
    [ -d "$ARCHIVE" ] || die "Nothing to resume: no archive at $ARCHIVE"
    CUR=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
    [ "$CUR" = "$VERSION" ] || die "Info.plist is at $CUR, not $VERSION — resume the version you uploaded."
    if [ "${NO_PUBLISH:-}" != 1 ]; then
        BUILT=$(cat "$BUILD_DIR/commit" 2>/dev/null || true)
        # HEAD may also be the release commit itself, if publishing failed halfway.
        [ "$BUILT" = "$(git rev-parse HEAD)" ] || [ "$BUILT" = "$(git rev-parse -q --verify HEAD^ || true)" ] \
            && git diff --quiet "$BUILT" HEAD -- . ':!Info.plist' ':!MyNotch.xcodeproj' \
            || die "The code has changed since this build. Cut it again without RESUME."
    fi
    say "Resuming $VERSION: waiting on the upload already with Apple…"
else
say "Bumping to $VERSION…"
SAVED_PLIST=$(mktemp)
cp Info.plist "$SAVED_PLIST"
trap 'cp "$SAVED_PLIST" Info.plist; rm -f "$SAVED_PLIST"' EXIT      # a failed build keeps the old version
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" Info.plist
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Info.plist)
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $((BUILD + 1))" Info.plist

say "Archiving…"
xcodegen generate >/dev/null
rm -rf "$BUILD_DIR"; mkdir -p "$BUILD_DIR"
git rev-parse HEAD > "$BUILD_DIR/commit"
if [ -n "$USE_KEY" ]; then
    # Signed for Developer ID right in the archive: no Apple account involved.
    # (None of the entitlements needs a provisioning profile.)
    SIGNING=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$SIGN_IDENTITY" "DEVELOPMENT_TEAM=$TEAM_ID"
             PROVISIONING_PROFILE_SPECIFIER= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp)
else
    SIGNING=(-allowProvisioningUpdates)
fi
xcodebuild -project MyNotch.xcodeproj -scheme MyNotch -configuration Release \
    -archivePath "$ARCHIVE" -derivedDataPath "$BUILD_DIR/dd" "${SIGNING[@]}" archive \
    > "$BUILD_DIR/archive.log" 2>&1 \
    || { grep -E "error:" "$BUILD_DIR/archive.log" | sort -u | head -20; die "Archive failed. Log: $BUILD_DIR/archive.log"; }

if [ -z "$USE_KEY" ]; then
say "Signing with Developer ID and submitting to Apple for notarization…"
cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>upload</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$TEAM_ID</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist" \
    -exportPath "$BUILD_DIR/upload-receipt" -allowProvisioningUpdates > "$BUILD_DIR/export.log" 2>&1 \
    || { grep -iE "error" "$BUILD_DIR/export.log" | sort -u | head -20; die "Export/upload failed. Log: $BUILD_DIR/export.log"; }
echo "  uploaded; waiting for Apple (usually a few minutes, first ones can take hours)"
fi
trap - EXIT; rm -f "$SAVED_PLIST"
fi

if [ -n "$USE_KEY" ]; then
APP="$ARCHIVE/Products/Applications/$APP_NAME.app"
[ -d "$APP" ] || die "No app in the archive at $APP"
if ! xcrun stapler validate "$APP" >/dev/null 2>&1; then      # a resumed run may have done this already
    say "Notarizing the app…"
    codesign --verify --deep --strict "$APP" || die "The app's signature is broken."
    ditto -c -k --keepParent "$APP" "$BUILD_DIR/app.zip"
    notarize "$BUILD_DIR/app.zip" "$BUILD_DIR/app.id"
    xcrun stapler staple "$APP" >/dev/null || die "Couldn't staple the ticket to the app."
fi
else

NOTARIZED="$BUILD_DIR/notarized"
rm -rf "$NOTARIZED"      # a previous (resumed) run may have exported it already
TRIES=$(( WAIT_MIN * 60 / 25 ))
for attempt in $(seq 1 "$TRIES"); do    # every 25s for WAIT_MIN minutes
    if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$NOTARIZED" \
            > "$BUILD_DIR/notarize.log" 2>&1; then
        echo "  notarized after ~$((attempt * 25))s"
        break
    fi
    if grep -q "No Accounts" "$BUILD_DIR/notarize.log"; then
        die "Xcode is signed out, so it can't ask Apple for the result.
  Sign in: Xcode → Settings → Accounts → + → Apple ID (team $TEAM_ID), then:
  RESUME=1 ./release.sh $VERSION \"notes\""
    fi
    if grep -qiE "invalid|rejected|not accepted" "$BUILD_DIR/notarize.log"; then
        grep -iE "error|invalid|reject" "$BUILD_DIR/notarize.log" | head -10
        die "Apple rejected the submission. Details: Xcode → Window → Organizer → this archive."
    fi
    [ "$attempt" -eq "$TRIES" ] && die "Still not notarized after $WAIT_MIN minutes. Apple is still processing it.
  Resume (same upload, nothing re-sent): RESUME=1 ./release.sh $VERSION \"notes\""
    sleep 25
done

APP="$NOTARIZED/$APP_NAME.app"
fi
[ -d "$APP" ] || die "Notarized app not found at $APP"
xcrun stapler validate "$APP" >/dev/null 2>&1 || die "No notarization ticket stapled to the app."
ASSESS=$(spctl -a -t exec -vv "$APP" 2>&1 || true)
echo "$ASSESS" | grep -q "source=Notarized Developer ID" \
    || { echo "$ASSESS"; die "Gatekeeper doesn't accept this as a notarized Developer ID app."; }
echo "  Gatekeeper: accepted (Notarized Developer ID)"

say "Packaging the DMG…"
mkdir -p dist
DMG="dist/MyNotch.dmg"
rm -f "$DMG"
# The styled install window (dark background, app → Applications arrow) is
# laid out by dmgbuild from dmg/settings.py + dmg/background.tiff — no Finder
# scripting, so it's identical every release.
if [ ! -x .dmgvenv/bin/dmgbuild ]; then
    python3 -m venv .dmgvenv && .dmgvenv/bin/pip install -q dmgbuild || die "Couldn't install dmgbuild."
fi
.dmgvenv/bin/dmgbuild -s dmg/settings.py -D app="$APP" "My Notch" "$DMG" >/dev/null 2>&1 \
    || die "dmgbuild failed."
# Signed so the download itself is attributable; the app inside carries its
# own stapled notarization ticket, which is what Gatekeeper checks.
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG" || die "Couldn't sign the DMG."
if [ -n "$USE_KEY" ]; then
    say "Notarizing the DMG…"
    rm -f "$BUILD_DIR/dmg.id"       # the DMG was just rebuilt, so it's a new upload
    notarize "$DMG" "$BUILD_DIR/dmg.id"
    xcrun stapler staple "$DMG" >/dev/null || die "Couldn't staple the ticket to the DMG."
fi
ls -lh "$DMG"

if [ "${NO_PUBLISH:-}" = 1 ]; then
    echo "✓ Built, notarized and packaged $VERSION — NOT published (NO_PUBLISH=1)."
    echo "  Test it: rm -rf /Applications/MyNotch.app && cp -R \"$APP\" /Applications/"
    echo "  Publish: RESUME=1 ./release.sh $VERSION \"notes\""
    exit 0
fi

say "Committing + tagging…"
publish_checks          # again: the build took a while
git add Info.plist MyNotch.xcodeproj
git diff --cached --quiet || git commit -m "Release v$VERSION"
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || git tag "v$VERSION"
git push origin main "v$VERSION"

say "Publishing release…"
if gh release view "v$VERSION" >/dev/null 2>&1; then
    gh release upload "v$VERSION" "$DMG" --clobber
else
    gh release create "v$VERSION" "$DMG" \
        --title "MyNotch $VERSION" \
        --notes "${NOTES:-See the commit history for what changed.}"
fi

echo "✓ Released v$VERSION — signed, notarized, and live. Existing installs pick it up at launch or within 6 hours."
echo "  Install locally with: rm -rf /Applications/MyNotch.app && cp -R \"$APP\" /Applications/"
