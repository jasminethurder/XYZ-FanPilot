#!/bin/bash
# Builds "XYZ FanPilot.app" into ./build (release, ad-hoc signed).
#   scripts/build-app.sh            release build, this Mac's architecture
#   scripts/build-app.sh debug      debug build
#   scripts/build-app.sh universal  release build for Apple silicon + Intel (for GitHub Releases)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-release}"
APP="$ROOT/build/XYZ FanPilot.app"

cd "$ROOT"
if [ "$MODE" = "universal" ]; then
    # One scratch directory per architecture, so the two builds don't overwrite each other.
    for arch in arm64 x86_64; do
        echo "==> swift build (release, $arch)"
        for product in FanPilot fanpilot-helper; do
            swift build -c release --product "$product" --triple "$arch-apple-macosx14.0" --scratch-path "$ROOT/.build/$arch"
        done
    done
    ARM_BIN="$(swift build -c release --triple arm64-apple-macosx14.0 --scratch-path "$ROOT/.build/arm64" --show-bin-path)"
    X86_BIN="$(swift build -c release --triple x86_64-apple-macosx14.0 --scratch-path "$ROOT/.build/x86_64" --show-bin-path)"
else
    CONFIG="$MODE"
    echo "==> swift build ($CONFIG)"
    swift build -c "$CONFIG" --product FanPilot
    swift build -c "$CONFIG" --product fanpilot-helper
    swift build -c "$CONFIG" --product smctool
    BIN="$(swift build -c "$CONFIG" --show-bin-path)"
fi

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for exe in FanPilot fanpilot-helper; do
    if [ "$MODE" = "universal" ]; then
        lipo -create "$ARM_BIN/$exe" "$X86_BIN/$exe" -output "$APP/Contents/MacOS/$exe"
    else
        cp "$BIN/$exe" "$APP/Contents/MacOS/$exe"
    fi
done
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
[ "$MODE" = "universal" ] || cp "$BIN/smctool" "$ROOT/build/smctool"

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
