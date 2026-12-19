#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product PlumePilot
bin="$(swift build -c release --show-bin-path)/PlumePilot"
mkdir -p dist
stage="$(mktemp -d .build/pack.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/PlumePilot.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$stage/PlumePilot.iconset"
cp "$bin" "$bundle/Contents/MacOS/"
cp Resources/Info.plist "$bundle/Contents/"
plutil -lint "$bundle/Contents/Info.plist"
swift scripts/icon.swift "$stage/PlumePilot.iconset"
iconutil -c icns "$stage/PlumePilot.iconset" -o "$bundle/Contents/Resources/PlumePilot.icns"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$bundle"
codesign --verify --strict "$bundle"
if [ -d dist/PlumePilot.app ]; then
    if [ "$(plutil -extract CFBundleIdentifier raw dist/PlumePilot.app/Contents/Info.plist)" != "dev.plumepilot.mac" ]; then
        echo "目标应用标识不匹配，已停止。" >&2
        exit 1
    fi
    mv dist/PlumePilot.app "$stage/previous.app"
fi
mv "$bundle" dist/
echo "$PWD/dist/PlumePilot.app"
