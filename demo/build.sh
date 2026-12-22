#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

# MediaRemote per-client now-playing bridge (loaded inside /usr/bin/perl via DynaLoader)
clang -fblocks -dynamiclib -framework Foundation -o tools/np_bridge/np_bridge.dylib tools/np_bridge/NPBridge.m
cp tools/np_bridge/np_bridge.dylib "$BIN_DIR/np_bridge.dylib" 2>/dev/null || true

APP="build/TrackTone.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/TrackTone" "$APP/Contents/MacOS/TrackTone"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp tools/np_bridge/np_bridge.dylib "$APP/Contents/Resources/np_bridge.dylib"

cp "$BIN_DIR/OutputSwitch" build/OutputSwitch

codesign --force --sign - --entitlements EqDemo.entitlements "$APP" >/dev/null
echo "built: $APP"
echo "built: build/OutputSwitch"
