#!/bin/bash
# Builds build/PRPro.app with SwiftPM.
# Usage: ./build.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-debug}"
APP="build/PRPro.app"
IDENTITY="PRPro Local Signing"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swift build -c "$CONFIG" --product PRPro
cp "$(swift build -c "$CONFIG" --show-bin-path)/PRPro" "$APP/Contents/MacOS/PRPro"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
touch "$APP" # so Finder picks up a changed icon

# A stable identity lets the keychain keep trusting the app across builds.
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
    codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1
else
    echo "warning: no \"$IDENTITY\" identity; signing ad hoc. Run scripts/make-signing-identity.sh to stop keychain prompts after each build." >&2
    codesign --force --sign - "$APP" >/dev/null 2>&1
fi
echo "Built $APP"
