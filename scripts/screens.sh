#!/usr/bin/env bash
#   Pictures for a pull request that needs a before and after. Not a test: nothing checks them.
#   scripts/screens.sh <out-folder> [mac|ios] [iPhone picture test...]      writes <out>/mac/*.png and <out>/ios/*.png, and lists them
#   KURA_SCREENS_LIBRARY=<folder> scripts/screens.sh <out-folder> mac   uses a copy of that library instead of sample images
#   KURA_SIGN_IDENTITY=<identity> signs the Mac app with it, so macOS keeps its Local Network answer between runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
[[ $# -ge 1 && ${2:-all} =~ ^(all|mac|ios)$ ]] || { echo "usage: scripts/screens.sh <out-folder> [mac|ios]" >&2; exit 2; }
only=${2:-all}
ios_tests=("${@:3}")
[[ ${#ios_tests[@]} -gt 0 ]] || ios_tests=(testScreens testSmallGrid testEmptyLibrary)
mkdir -p "$1"
out=$(cd "$1" && pwd)
# /tmp, not $TMPDIR: the sync socket lives under here, and a Unix socket path must stay under 104 bytes.
work=$(mktemp -d /tmp/kura-screens.XXXXXX)
started=$SECONDS
cleanups=("rm -rf '$work'")
trap 'for c in "${cleanups[@]}"; do eval "$c" || true; done' EXIT

if [[ $only != ios ]]; then
    echo "== Mac"
    cargo build -q --bin kura
    kura="${CARGO_TARGET_DIR:-$root/target}/debug/kura"
    export KURA_CONFIG="$work/config.toml" KURA_STATE="$work/state"
    printf '[sync]\ntailscale = false\n' >"$KURA_CONFIG"
    rm -rf "$out/mac" && mkdir -p "$out/mac"
    swift build -q --package-path macos
    app="$work/Kura Screens.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp macos/.build/debug/Kura "$app/Contents/MacOS/Kura"
    cp "$kura" "$app/Contents/MacOS/kura-server"
    xcrun actool macos/Resources/AppIcon.icon --compile "$app/Contents/Resources" --app-icon AppIcon --platform macosx \
        --minimum-deployment-target 26.0 --output-partial-info-plist /dev/null --output-format human-readable-text >/dev/null
    version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
    sed -e "s/__VERSION__/$version/; s/__BUILD__/1/; s/>com.kura.mac</>com.kura.mac.screens</" macos/Info.plist >"$app/Contents/Info.plist"
    codesign --force --deep --sign "${KURA_SIGN_IDENTITY:--}" "$app" 2>/dev/null
    cleanups+=("defaults delete com.kura.mac.screens >/dev/null 2>&1; rm -rf ~/Library/Caches/com.kura.mac.screens")
    if [[ -n ${KURA_SCREENS_LIBRARY:-} ]]; then
        cp -Rc "$KURA_SCREENS_LIBRARY" "$work/mac-library"
        cp "$KURA_CONFIG" "$work/mac-library/config.toml"
    else
        scripts/sample-library.sh "$work/mac-library"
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
    KURA_STATUS_BAR=9:41 scripts/ios-ui.sh "$work" "${ios_tests[@]/#/PictureTour/}" || {
        cp "$work/tests.log" "$out/ios/tests.log" 2>/dev/null || true
        echo "error: the iPhone picture tour stopped; log: $out/ios/tests.log" >&2
        exit 1
    }
    xcrun xcresulttool export attachments --path "$work/tests.xcresult" --output-path "$work/export" >/dev/null
    python3 - "$work/export" "$out/ios" <<'PY'
import json, os, re, shutil, sys
src, dst = sys.argv[1:]
for test in json.load(open(os.path.join(src, "manifest.json"))):
    for item in test["attachments"]:
        name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(\.\w+)?$", "", item["suggestedHumanReadableName"])
        if item["exportedFileName"].endswith(".png"):
            shutil.copy(os.path.join(src, item["exportedFileName"]), os.path.join(dst, f"{name}.png"))
PY
fi

echo "== Pictures"
find "$out" -name '*.png' | sort
echo "done in $((SECONDS - started))s"
