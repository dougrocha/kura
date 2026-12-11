#!/usr/bin/env bash
# Screenshots of every main screen of the Mac and iPhone apps, light and dark, for design review.
#   scripts/screens.sh <out-folder> [mac|ios]      writes <out>/mac/*.png and <out>/ios/*.png, and lists them
# Mac: the real views, rendered by mac/Tests/KuraTests/Snapshots.swift with sample data.
# iPhone: the real app in an iOS simulator, driven by ios/UITests/ScreenshotTests.swift. Sample
# pictures are added to the simulator app's own library with the `kura` CLI. Nothing touches your
# Kura app, library, config or devices.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
[[ $# -ge 1 && ${2:-all} =~ ^(all|mac|ios)$ ]] || { echo "usage: scripts/screens.sh <out-folder> [mac|ios]" >&2; exit 2; }
only=${2:-all}
mkdir -p "$1"
out=$(cd "$1" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/kura-screens.XXXXXX")
started=$SECONDS

if [[ $only != ios ]]; then
echo "== Mac"
rm -rf "$out/mac" && mkdir -p "$out/mac"
KURA_SNAPSHOTS="$out/mac" swift test --package-path mac --filter Snapshots 2>&1 | grep -E "error|failed|Test run" || true
rm -rf "$out/mac/sample-library" "$out"/mac/swatch-*.png
ls "$out"/mac/*.png >/dev/null 2>&1 || { echo "error: the Mac snapshots wrote nothing" >&2; exit 1; }
fi

if [[ $only != mac ]]; then
echo "== iPhone"
rm -rf "$out/ios" && mkdir -p "$out/ios"
python3 ios/genproj.py
device=$(xcrun simctl list devices available | sed -n 's/^ *\(iPhone[^(]*\) (\([0-9A-F-]*\)) .*/\2/p' | head -1)
[[ -n $device ]] || { echo "error: no iPhone simulator is installed" >&2; exit 1; }
booted_here=0
if ! xcrun simctl list devices | grep "$device" | grep -q Booted; then
    xcrun simctl boot "$device"
    booted_here=1
fi
cleanup() {
    xcrun simctl status_bar "$device" clear >/dev/null 2>&1 || true
    [[ $booted_here == 1 ]] && xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
xcrun simctl bootstatus "$device" >/dev/null
xcrun simctl status_bar "$device" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3

derived=ios/build/screens
xcodebuild -project ios/Kura.xcodeproj -scheme KuraScreens -destination "id=$device" -derivedDataPath "$derived" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet build-for-testing
bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$derived/Build/Products/Debug-iphonesimulator/Kura.app/Info.plist")

cargo build -q --release --bin kura
export KURA_CONFIG="$work/config.toml" KURA_STATE="$work/state"
swift scripts/sample-images.swift "$work/samples"

run_tests() { # <test> <result bundle>
    xcodebuild -project ios/Kura.xcodeproj -scheme KuraScreens -destination "id=$device" -derivedDataPath "$derived" \
        -only-testing "KuraUITests/ScreenshotTests/$1" -resultBundlePath "$2" test-without-building >"$work/$1.log" 2>&1 \
        || { export_shots "$2" "$mode" >/dev/null 2>&1 || true; cp "$work/$1.log" "$out/ios/$1.log"; echo "error: $1 failed; log in $out/ios/$1.log" >&2; grep -E "error:" "$work/$1.log" | cut -c1-400 >&2; exit 1; }
}

export_shots() { # <result bundle> <mode>
    xcrun xcresulttool export attachments --path "$1" --output-path "$work/export"
    python3 - "$work/export" "$out/ios" "$2" <<'PY'
import json, os, re, shutil, sys
src, dst, mode = sys.argv[1:]
for test in json.load(open(os.path.join(src, "manifest.json"))):
    for item in test["attachments"]:
        name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(\.\w+)?$", "", item["suggestedHumanReadableName"])
        if item["exportedFileName"].endswith(".png"):
            shutil.copy(os.path.join(src, item["exportedFileName"]), os.path.join(dst, f"{name}-{mode}.png"))
PY
    rm -rf "$work/export"
}

for mode in light dark; do
    xcrun simctl ui "$device" appearance "$mode"
    xcrun simctl uninstall "$device" "$bundle" >/dev/null 2>&1 || true
    run_tests testEmptyLibrary "$work/empty-$mode.xcresult"
    export_shots "$work/empty-$mode.xcresult" "$mode"
    # The app made its library folder; fill it with pictures while the app isn't running.
    xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
    library="$(xcrun simctl get_app_container "$device" "$bundle" data)/Library/Application Support/Kura"
    mkdir -p "$library"
    # Stills first, then the GIFs, with set dates, so the newest, at the top of the grid, is a GIF.
    n=0
    for file in "$work"/samples/*.png "$work"/samples/*.gif; do
        n=$((n + 1))
        base=$(basename "${file%.*}")
        label=$(echo "${base//-/ }" | python3 -c 'import sys; t = sys.stdin.read().strip(); print(t[:1].upper() + t[1:])')
        "$root/target/release/kura" --library "$library" add "$file" -n "$label" -t sample --created-at "2026-12-01T10:00:$(printf %02d $n)Z" >/dev/null
    done
    echo "seeded $("$root/target/release/kura" --library "$library" list | wc -l | tr -d ' ') pictures ($mode)"
    run_tests testScreens "$work/full-$mode.xcresult"
    export_shots "$work/full-$mode.xcresult" "$mode"
    xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
done
xcrun simctl ui "$device" appearance light
fi

echo "== Screenshots"
find "$out" -name '*.png' | sort
echo "done in $((SECONDS - started))s"
