#!/usr/bin/env bash
#   scripts/sample-library.sh <library>      makes it a Kura library of drawn sample images
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KURA_CONFIG="$work/config.toml" KURA_STATE="$work/state"
printf '[sync]\ntailscale = false\n' >"$KURA_CONFIG"
cargo build -q --bin kura
kura="${CARGO_TARGET_DIR:-target}/debug/kura"
swift scripts/sample-images.swift "$work/samples"
n=0
for file in "$work"/samples/*.png "$work"/samples/*.gif; do
    n=$((n + 1))
    label=$(basename "${file%.*}" | tr - ' ')
    label=$(tr '[:lower:]' '[:upper:]' <<<"${label:0:1}")${label:1}
    "$kura" --library "$1" add "$file" -n "$label" -t sample --created-at "2026-12-01T10:00:$(printf %02d $n)Z" >/dev/null
done
"$kura" --library "$1" caption "This is fine" "This is fine." >/dev/null
cp "$KURA_CONFIG" "$1/config.toml"
