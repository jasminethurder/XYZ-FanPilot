#!/bin/bash
# Builds "XYZ FanPilot.app" into ./build (release, ad-hoc signed).
#   scripts/build-app.sh            release build
#   scripts/build-app.sh debug      debug build
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
APP="$ROOT/build/XYZ FanPilot.app"

cd "$ROOT"
echo "==> swift build ($CONFIG)"
swift build -c "$CONFIG" --product FanPilot
swift build -c "$CONFIG" --product fanpilot-helper
swift build -c "$CONFIG" --product smctool
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/FanPilot" "$APP/Contents/MacOS/FanPilot"
cp "$BIN/fanpilot-helper" "$APP/Contents/MacOS/fanpilot-helper"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$BIN/smctool" "$ROOT/build/smctool"

ICON_PNG="$ROOT/build/icon_1024.png"
if [ ! -f "$ROOT/Resources/AppIcon.icns" ]; then
    echo "==> rendering icon"
    swift "$ROOT/scripts/make-icon.swift" "$ICON_PNG"
    ICONSET="$ROOT/build/AppIcon.iconset"
    rm -rf "$ICONSET" && mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        d=$((s * 2))
        sips -z $d $d "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$ROOT/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
fi
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

echo "==> ad-hoc signing"
codesign --force --sign - --options runtime "$APP/Contents/MacOS/fanpilot-helper"
codesign --force --sign - "$APP"

echo "==> done: $APP"
