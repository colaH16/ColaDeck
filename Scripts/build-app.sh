#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${COLADECK_BUILD_DIR:-$HOME/Library/Caches/ColaDeck/SwiftPM}"
swift build -c release --scratch-path "$scratch" --product ColaDeck
bin="$(swift build -c release --scratch-path "$scratch" --show-bin-path)"
# File providers may attach FinderInfo to .app folders and invalidate signing.
output="$HOME/Library/Developer/ColaDeck/Builds"
mkdir -p "$output"
app="$(mktemp -d "$output/build.XXXXXXXX")/ColaDeck.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/ColaDeck" "$app/Contents/MacOS/ColaDeck"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/ColaDeck.icns Resources/ColaDeckTemplate.png \
    Resources/ColaDeckTemplate@2x.png "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
