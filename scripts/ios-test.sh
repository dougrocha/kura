#!/usr/bin/env bash
#   scripts/ios-test.sh [test...]      runs the iPhone app's checks in the simulator, e.g. scripts/ios-test.sh testUsingTheApp
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /tmp/kura-ios.XXXXXX)
tests=("${@/#/AppTests/}")
[[ $# -gt 0 ]] || tests=(AppTests)
started=$SECONDS
if scripts/ios-ui.sh "$work" "${tests[@]}"; then
    rm -rf "$work"
    echo "passed in $((SECONDS - started))s"
else
    echo "error: the iPhone checks failed; log: $work/tests.log" >&2
    exit 1
fi
