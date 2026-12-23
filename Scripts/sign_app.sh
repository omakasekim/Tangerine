#!/usr/bin/env bash
# Signs an app bundle ad hoc: sign_app.sh <Tangerine.app> [entitlements file of the app]
#
# ffmpeg and cwebp must be signed for what the app really is. "app-sandbox" with "inherit" is
# required inside a sandboxed app, and stops the helper at launch (signal 5) in any other.
set -euo pipefail

APP="$1"
ENTITLEMENTS="${2:-}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SANDBOXED=false
if [ -n "$ENTITLEMENTS" ]; then
    SANDBOXED="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$ENTITLEMENTS" 2>/dev/null || echo false)"
fi

for TOOL in "$APP/Contents/Resources/Tools/ffmpeg" "$APP/Contents/Resources/Tools/cwebp"; do
    if [ "$SANDBOXED" = true ]; then
        /usr/libexec/PlistBuddy -c 'Clear dict' -c 'Add :com.apple.security.app-sandbox bool true' \
            -c 'Add :com.apple.security.inherit bool true' "$WORK/helper.entitlements" > /dev/null
        codesign --force --sign - --entitlements "$WORK/helper.entitlements" "$TOOL"
    else
        codesign --force --sign - "$TOOL"
    fi
done

# The command line tool is signed on its own: "--deep" would give it the requirement of the app below,
# which its own identifier does not meet, and the check of the app would fail.
if [ -f "$APP/Contents/MacOS/tangerine-cli" ]; then
    codesign --force --sign - --identifier com.tangerine.cli "$APP/Contents/MacOS/tangerine-cli"
fi
codesign --force --sign - ${ENTITLEMENTS:+--entitlements "$ENTITLEMENTS"} \
    --requirements '=designated => identifier "com.tangerine.app"' "$APP"
codesign --verify --deep --strict "$APP"

# An Intel Mac cannot run the Apple silicon helpers; Tangerine says so when they are needed.
if [ "$SANDBOXED" != true ] && [ "$(uname -m)" = arm64 ]; then
    for TOOL in ffmpeg cwebp; do
        if ! "$APP/Contents/Resources/Tools/$TOOL" -version > /dev/null; then
            echo "error: the bundled $TOOL does not start after signing" >&2
            exit 1
        fi
    done
fi
