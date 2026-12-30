#!/usr/bin/env bash
# Model-checks the sync models with TLC: the current rules must hold, and each old rule must still break.
set -uo pipefail
cd "$(dirname "$0")"

jar="$(mise where github:tlaplus/tlaplus)/tla2tools.jar"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

run() {
    mise exec -- java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -metadir "$work/$1-$2" \
        -config "$1-$2.cfg" "$1.tla" >"$work/$1-$2.log" 2>&1
}

holds() {
    run "$1" "$2"
    if grep -q "Model checking completed. No error has been found." "$work/$1-$2.log"; then
        echo "spec: $1 $2 holds ($(grep -oE "[0-9]+ distinct states found" "$work/$1-$2.log" | tail -1))"
    else
        echo "spec: FAIL: $1 rule \"$2\" should satisfy every invariant"
        grep -E "^Error:|is violated|rror" "$work/$1-$2.log" | head -5
        failed=1
    fi
}

breaks() {
    run "$1" "$2"
    if grep -qE "Invariant [A-Za-z]+ is violated" "$work/$1-$2.log"; then
        echo "spec: $1 $2 breaks $(grep -oE 'Invariant [A-Za-z]+ is violated' "$work/$1-$2.log" | head -1 | cut -d' ' -f2), as expected"
    else
        echo "spec: FAIL: $1 old rule \"$2\" should break an invariant; the model no longer finds its bug"
        tail -5 "$work/$1-$2.log"
        failed=1
    fi
}

holds CopySync value
breaks CopySync stamp
breaks CopySync valueOrBase
breaks CopySync bump
holds HiddenSplit missing
breaks HiddenSplit newer
exit $failed
