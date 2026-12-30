#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${COLADECK_BUILD_DIR:-$HOME/Library/Caches/ColaDeck/SwiftPM}"
# "Developer ID Application: ..." enables the D200 guard. It refuses to work in ad hoc builds.
identity="${COLADECK_SIGN_IDENTITY:--}"
guard="com.github.colaH16.ColaDeck.Guard"
swift build -c release --scratch-path "$scratch" --product ColaDeck
swift build -c release --scratch-path "$scratch" --product DeckGuard
bin="$(swift build -c release --scratch-path "$scratch" --show-bin-path)"
# File providers may attach FinderInfo to .app folders and invalidate signing.
output="$HOME/Library/Developer/ColaDeck/Builds"
mkdir -p "$output"
app="$(mktemp -d "$output/build.XXXXXXXX")/ColaDeck.app"
helper="$app/Contents/Library/LaunchServices/ColaDeck Guard.app"
daemon="$app/Contents/Library/LaunchDaemons/$guard.plist"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$helper/Contents/MacOS" "$(dirname "$daemon")"
install -m 755 "$bin/ColaDeck" "$app/Contents/MacOS/ColaDeck"
install -m 755 "$bin/DeckGuard" "$helper/Contents/MacOS/ColaDeck Guard"
install -m 644 "Resources/$guard.plist" "$daemon"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/Guard-Info.plist "$helper/Contents/Info.plist"
install -m 644 Resources/ColaDeck.icns Resources/ColaDeckTemplate.png \
    Resources/ColaDeckTemplate@2x.png "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist" "$helper/Contents/Info.plist" "$daemon"
for key in CFBundleShortVersionString CFBundleVersion; do
    main_version="$(plutil -extract "$key" raw -o - "$app/Contents/Info.plist")"
    guard_version="$(plutil -extract "$key" raw -o - "$helper/Contents/Info.plist")"
    if [[ "$main_version" != "$guard_version" ]]; then
        printf '%s differs: ColaDeck %s, Guard %s\n' "$key" "$main_version" "$guard_version" >&2
        exit 1
    fi
done
program="$(plutil -extract BundleProgram raw -o - "$daemon")"
if [[ ! -f "$app/$program" || ! -x "$app/$program" ]]; then
    printf 'BundleProgram not found: %s\n' "$program" >&2
    exit 1
fi
sign=(--force --sign "$identity")
if [[ "$identity" != "-" ]]; then sign+=(--options runtime --timestamp); fi
# Nested app first: the outer signature seals it. Both are verified on their own below.
codesign "${sign[@]}" --identifier "$guard" "$helper"
codesign "${sign[@]}" "$app"
codesign --verify --strict "$helper"
codesign --verify --strict --deep "$app"
if [[ "$identity" != "-" ]]; then
    # The same Developer ID markers that both XPC sides require.
    developer_id='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    codesign --verify --test-requirement "=identifier \"$guard\" and $developer_id" "$helper"
    codesign --verify --test-requirement "=identifier \"com.github.colaH16.ColaDeck\" and $developer_id" "$app"
fi
printf '%s\n' "$app"
