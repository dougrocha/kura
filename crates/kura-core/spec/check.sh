#!/usr/bin/env bash
# Model-checks CopySync.tla with TLC: the current rule must hold, and each old rule must still break.
set -uo pipefail
cd "$(dirname "$0")"

jar="$(mise where github:tlaplus/tlaplus)/tla2tools.jar"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

run() {
    mise exec -- java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -metadir "$work/$1" \
        -config "CopySync-$1.cfg" CopySync.tla >"$work/$1.log" 2>&1
}

run value
if grep -q "Model checking completed. No error has been found." "$work/value.log"; then
    echo "spec: value holds ($(grep -oE "[0-9]+ distinct states found" "$work/value.log" | tail -1))"
else
    echo "spec: FAIL: rule \"value\" should satisfy Agree and NoEditVanishes"
    grep -E "^Error:|is violated|rror" "$work/value.log" | head -5
    failed=1
fi

for rule in stamp valueOrBase; do
    run "$rule"
    if grep -qE "Invariant (Agree|NoEditVanishes) is violated" "$work/$rule.log"; then
        echo "spec: $rule breaks $(grep -oE 'Invariant [A-Za-z]+ is violated' "$work/$rule.log" | head -1 | cut -d' ' -f2), as expected"
    else
        echo "spec: FAIL: old rule \"$rule\" should break Agree or NoEditVanishes; the model no longer finds its bug"
        tail -5 "$work/$rule.log"
        failed=1
    fi
done
exit $failed
