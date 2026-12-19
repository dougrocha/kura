#!/usr/bin/env bash
#   scripts/screens.sh <out-folder> [mac|ios] [iPhone test...]      writes <out>/mac/*.png and <out>/ios/*.png, and lists them
#   KURA_SCREENS_LIBRARY=<folder> scripts/screens.sh <out-folder> mac   uses a copy of that library instead of sample images
#   KURA_SIGN_IDENTITY=<identity> signs the Mac app with it, so macOS keeps its Local Network answer between runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
[[ $# -ge 1 && ${2:-all} =~ ^(all|mac|ios)$ ]] || { echo "usage: scripts/screens.sh <out-folder> [mac|ios]" >&2; exit 2; }
only=${2:-all}
ios_tests=("${@:3}")
every_ios_test=$((${#ios_tests[@]} == 0))
[[ $every_ios_test == 0 ]] ||
    ios_tests=(testEmptyLibrary testSmallGrid testScreens testEditor testRenameDevice testCameraOffHelp testCameraBlockedHelp)
mkdir -p "$1"
out=$(cd "$1" && pwd)
# /tmp, not $TMPDIR: the sync socket lives under here, and a Unix socket path must stay under 104 bytes.
work=$(mktemp -d /tmp/kura-screens.XXXXXX)
started=$SECONDS
cleanups=("rm -rf '$work'")
trap 'for c in "${cleanups[@]}"; do eval "$c" || true; done' EXIT

cargo build -q --bin kura
kura="${CARGO_TARGET_DIR:-$root/target}/debug/kura"
export KURA_CONFIG="$work/config.toml" KURA_STATE="$work/state"
printf '[sync]\ntailscale = false\n' >"$KURA_CONFIG"

seed() { # <library>
    [[ -d $work/samples ]] || swift scripts/sample-images.swift "$work/samples"
    local n=0 file base label
    for file in "$work"/samples/*.png "$work"/samples/*.gif; do
        n=$((n + 1))
        base=$(basename "${file%.*}")
        label=$(echo "${base//-/ }" | python3 -c 'import sys; t = sys.stdin.read().strip(); print(t[:1].upper() + t[1:])')
        "$kura" --library "$1" add "$file" -n "$label" -t sample --created-at "2026-12-01T10:00:$(printf %02d $n)Z" >/dev/null
    done
    "$kura" --library "$1" caption "This is fine" "This is fine." >/dev/null
    cp "$KURA_CONFIG" "$1/config.toml"
}

if [[ $only != ios ]]; then
    echo "== Mac"
    rm -rf "$out/mac" && mkdir -p "$out/mac"
    swift build -q --package-path mac
    app="$work/Kura Screens.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp mac/.build/debug/Kura "$app/Contents/MacOS/Kura"
    cp "$kura" "$app/Contents/MacOS/kura-server"
    xcrun actool mac/Resources/AppIcon.icon --compile "$app/Contents/Resources" --app-icon AppIcon --platform macosx \
        --minimum-deployment-target 26.0 --output-partial-info-plist /dev/null --output-format human-readable-text >/dev/null
    version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
    sed -e "s/__VERSION__/$version/; s/__BUILD__/1/; s/>com.kura.mac</>com.kura.mac.screens</" mac/Info.plist >"$app/Contents/Info.plist"
    codesign --force --deep --sign "${KURA_SIGN_IDENTITY:--}" "$app" 2>/dev/null
    cleanups+=("defaults delete com.kura.mac.screens >/dev/null 2>&1; rm -rf ~/Library/Caches/com.kura.mac.screens")
    if [[ -n ${KURA_SCREENS_LIBRARY:-} ]]; then
        cp -Rc "$KURA_SCREENS_LIBRARY" "$work/mac-library"
        cp "$KURA_CONFIG" "$work/mac-library/config.toml"
    else
        seed "$work/mac-library"
    fi

    swiftc -o "$work/window-image" scripts/window-image.swift
    # No window can be captured while the display sleeps.
    caffeinate -du -w $$ &
    mkfifo "$work/said" "$work/answer"
    open -g -n -W --stdin "$work/answer" --stdout "$work/said" --stderr "$work/mac.err" \
        --env KURA_SCREEN_TOUR=1 --env KURA_SAMPLE_DEVICES=1 --env KURA_LIBRARY="$work/mac-library" --env KURA_SYNC_BIND=127.0.0.1:0 \
        --env KURA_CONFIG="$KURA_CONFIG" --env KURA_STATE="$KURA_STATE" "$app" &
    pid=$!
    cleanups+=("pkill -f '$app/Contents/MacOS/' 2>/dev/null")
    exec 3>"$work/answer" 4<"$work/said"
    result=""
    while IFS= read -r -t 60 line <&4; do
        echo "$line" >>"$work/mac.log"
        case $line in
        "kura-tour shot "*)
            read -r _ _ window name <<<"$line"
            "$work/window-image" "$window" "$out/mac/$name.png" || { result="couldn't capture $name"; break; }
            echo >&3
            ;;
        "kura-tour done" | "kura-tour failed"*) result=$line; break ;;
        esac
    done
    exec 3>&- 4<&-
    if [[ $result != "kura-tour done" ]]; then
        cp "$work/mac.log" "$out/mac/tour.log"
        [[ ! -s $work/mac.err ]] || { echo "-- the app's errors:"; cat "$work/mac.err"; } >>"$out/mac/tour.log"
        echo "error: the Mac tour stopped (${result:-no answer for 60 s}); log: $out/mac/tour.log" >&2
        exit 1
    fi
    wait "$pid" 2>/dev/null || true
fi

if [[ $only != mac ]]; then
    echo "== iPhone"
    rm -rf "$out/ios" && mkdir -p "$out/ios"
    python3 ios/genproj.py
    device=${KURA_SIMULATOR:-$(xcrun simctl list devices available | sed -n 's/^ *\(iPhone[^(]*\) (\([0-9A-F-]*\)) .*/\2/p' | head -1)}
    [[ -n $device ]] || { echo "error: no iPhone simulator is installed" >&2; exit 1; }
    if ! xcrun simctl list devices | grep "$device" | grep -q Booted; then
        xcrun simctl boot "$device"
        cleanups+=("xcrun simctl shutdown '$device' >/dev/null 2>&1")
    fi
    cleanups+=("xcrun simctl status_bar '$device' clear >/dev/null 2>&1")
    xcrun simctl bootstatus "$device" >/dev/null
    xcrun simctl status_bar "$device" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3

    derived=ios/build/screens-$device
    app_id=com.dougrocha.kura.phone.screens
    xcodebuild -project ios/Kura.xcodeproj -scheme KuraScreens -destination "id=$device" -derivedDataPath "$derived" KURA_APP_ID=$app_id \
        CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet build-for-testing
    seed "$work/ios-library"
    mkdir -p "$work/ios-empty"
    xcrun simctl uninstall "$device" "$app_id" >/dev/null 2>&1 || true

    result="$work/ios.xcresult"
    TEST_RUNNER_KURA_SAMPLE_LIBRARY="$work/ios-library" TEST_RUNNER_KURA_EMPTY_LIBRARY="$work/ios-empty" \
        xcodebuild -project ios/Kura.xcodeproj -scheme KuraScreens -destination "id=$device" -derivedDataPath "$derived" KURA_APP_ID=$app_id \
        "${ios_tests[@]/#/-only-testing:KuraUITests/ScreenshotTests/}" \
        -resultBundlePath "$result" test-without-building >"$out/ios/tests.log" 2>&1 || failed=1
    xcrun xcresulttool export attachments --path "$result" --output-path "$work/export" >>"$out/ios/tests.log" 2>&1 ||
        { echo "error: couldn't export the attachments from $result" >&2; failed=1; }
    python3 - "$work/export" "$out/ios" <<'PY' || { echo "error: couldn't export the iPhone screenshots" >&2; failed=1; }
import json, os, re, shutil, sys
src, dst = sys.argv[1:]
manifest = os.path.join(src, "manifest.json")
for test in json.load(open(manifest)) if os.path.exists(manifest) else []:
    for item in test["attachments"]:
        name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(\.\w+)?$", "", item["suggestedHumanReadableName"])
        if item["exportedFileName"].endswith(".png"):
            shutil.copy(os.path.join(src, item["exportedFileName"]), os.path.join(dst, f"{name}.png"))
PY
    for shot in library library-empty library-small image-editor image-editor-scrolled settings devices add-device device-page; do
        for look in light dark; do
            [[ $every_ios_test == 0 || -f "$out/ios/ios-$shot-$look.png" ]] || { echo "error: ios-$shot-$look.png is missing" >&2; failed=1; }
        done
    done
    if [[ ${failed:-0} == 1 ]]; then
        echo "error: the iPhone screenshot tests failed; log: $out/ios/tests.log" >&2
        grep -E "error:" "$out/ios/tests.log" | cut -c1-400 >&2 || true
        exit 1
    fi
fi

echo "== Screenshots"
find "$out" -name '*.png' | sort
echo "done in $((SECONDS - started))s"
