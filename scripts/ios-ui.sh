#!/usr/bin/env bash
#   scripts/ios-ui.sh <work-folder> <test>...      builds the iPhone app and runs these UI tests in the simulator
#   KURA_SIMULATOR=<id> picks the simulator. Leaves tests.log and tests.xcresult in the work folder.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$1
tests=("${@:2}")
device=${KURA_SIMULATOR:-$(xcrun simctl list devices available | sed -n 's/^ *\(iPhone[^(]*\) (\([0-9A-F-]*\)) .*/\2/p' | head -1)}
[[ -n $device ]] || { echo "error: no iPhone simulator is installed" >&2; exit 1; }
derived=ios/build/ui-$device
app_id=com.dougrocha.kura.phone.screens
booted_here=0

timed() { # <part> <command>...
    local began=$SECONDS
    "${@:2}" || { echo "error: $1 failed" >&2; return 1; }
    echo "$1: $((SECONDS - began))s"
}

boot() {
    xcrun simctl bootstatus "$device" -b >/dev/null || return 1
    xcrun simctl uninstall "$device" "$app_id" >/dev/null 2>&1 || true
    [[ -z ${KURA_STATUS_BAR:-} ]] ||
        xcrun simctl status_bar "$device" override --time "$KURA_STATUS_BAR" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3
}

build() {
    python3 ios/genproj.py &&
        xcodebuild -project ios/Kura.xcodeproj -scheme KuraUITests -destination "id=$device" -derivedDataPath "$derived" KURA_APP_ID=$app_id \
            CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet build-for-testing
}

run() {
    TEST_RUNNER_KURA_SAMPLE_LIBRARY="$work/ios-library" TEST_RUNNER_KURA_EMPTY_LIBRARY="$work/ios-empty" \
        xcodebuild -xctestrun "$(ls "$derived"/Build/Products/*.xctestrun)" -destination "id=$device" \
        "${tests[@]/#/-only-testing:KuraUITests/}" -collect-test-diagnostics never \
        -resultBundlePath "$work/tests.xcresult" test-without-building >"$work/tests.log" 2>&1
}

leave() {
    [[ -z ${KURA_STATUS_BAR:-} ]] || xcrun simctl status_bar "$device" clear >/dev/null 2>&1 || true
    [[ $booted_here == 0 ]] || xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
}

xcrun simctl list devices booted | grep -q "$device" || booted_here=1
trap leave EXIT
mkdir -p "$work/ios-empty"
timed "sample library" scripts/sample-library.sh "$work/ios-library" & seeding=$!
timed "simulator" boot & booting=$!
timed "build" build & building=$!
failed=0
for part in $seeding $booting $building; do wait "$part" || failed=1; done
[[ $failed == 0 ]] || exit 1
timed "tests" run || failed=1
sed -nE "s/^Test Case '-\[KuraUITests\.([A-Za-z]+) ([A-Za-z]+)\]' (passed|failed) \(([0-9.]+) seconds\)\.$/  \3 \1.\2 \4s/p" "$work/tests.log"
grep -E "error: " "$work/tests.log" | cut -c1-400 >&2 || true
exit $failed
