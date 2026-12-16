#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
sdk=$(xcrun --sdk macosx --show-sdk-path)
arch=$(uname -m)
mkdir -p build
xcrun --sdk macosx swiftc -swift-version 5 -sdk "$sdk" -target "$arch-apple-macos13.0" \
    Sources/Schedule.swift Tests/ScheduleTests.swift -o build/ScheduleTests
build/ScheduleTests
stage=$(mktemp -d "$PWD/build/.stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle="$stage/小歇.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
iconset="$stage/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    /usr/bin/sips -z "$size" "$size" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    pixels=$((size * 2))
    /usr/bin/sips -z "$pixels" "$pixels" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/AppIcon.icns"
/usr/bin/sips -z 128 128 Assets/AppIcon.png --out "$bundle/Contents/Resources/NotificationIcon.png" >/dev/null
cp Info.plist "$bundle/Contents/Info.plist"
xcrun --sdk macosx swiftc -swift-version 5 -sdk "$sdk" -target "$arch-apple-macos13.0" -O \
    Sources/Schedule.swift Sources/App.swift -o "$bundle/Contents/MacOS/Xiaoxie"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
app="${APP_OUTPUT:-build/小歇.app}"
mkdir -p "$(dirname "$app")"
if [[ -d "$app" ]]; then
    mv "$app" "$stage/previous.app"
fi
if ! mv "$bundle" "$app"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
printf '\nBuilt: %s/%s\n' "$PWD" "$app"
