#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 ios/genproj.py

if [[ ${1:-} == --phone* ]]; then
    app=ios/build/xcode/Build/Products/Release-iphoneos/Kura.app
    if [[ $1 != --phone-install ]]; then
        team=${KURA_TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null | sed -n 's/.*teamID = \([A-Z0-9]*\);/\1/p' | head -1)}
        [[ -n $team ]] || { echo "error: add your Apple ID in Xcode's Settings, Accounts (or set KURA_TEAM)" >&2; exit 1; }
        xcodebuild -project ios/Kura.xcodeproj -scheme Kura -configuration Release -destination "generic/platform=iOS" \
            -derivedDataPath ios/build/xcode -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" -quiet build
    fi
    [[ $1 != --phone-build ]] || { echo "built $app"; exit 0; }
    phone=$(xcrun devicectl list devices 2>/dev/null | awk '/physical/ && / (connected|available) / {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) print $i}' | head -1)
    [[ -n $phone ]] || { echo "error: no iPhone is connected; plug it in and unlock it" >&2; exit 1; }
    xcrun devicectl device install app --device "$phone" "$app" >/dev/null
    xcrun devicectl device process launch --device "$phone" \
        "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")" >/dev/null
    echo "installed and opened Kura on the phone"
    exit 0
fi

xcodebuild -project ios/Kura.xcodeproj -scheme Kura -configuration Release \
    -sdk iphonesimulator -derivedDataPath ios/build/xcode CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet build
app=ios/build/xcode/Build/Products/Release-iphonesimulator/Kura.app
echo "built $app ($(du -sh "$app" | cut -f1))"

if [[ ${1:-} == --run ]]; then
    if ! xcrun simctl list devices booted | grep -q Booted; then
        device=$(xcrun simctl list devices available | sed -n 's/^ *\(iPhone[^(]*\) (\([0-9A-F-]*\)) .*/\2/p' | head -1)
        xcrun simctl boot "$device"
    fi
    xcrun simctl install booted "$app"
    SIMCTL_CHILD_KURA_SYNC_BIND=${KURA_SYNC_BIND:-0.0.0.0:7891} xcrun simctl launch booted "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")"
fi
