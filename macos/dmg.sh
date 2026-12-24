#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

macos/bundle.sh "$@"

app=macos/build/Kura.app
image=macos/build/kura-macos-arm64.dmg
room=$(mktemp -d /tmp/kura-dmg.XXXXXX)
trap 'rm -rf "$room"' EXIT

ditto "$app" "$room/Kura.app"
ln -s /Applications "$room/Applications"
cat >"$room/Open Anyway.txt" <<'TEXT'
If macOS won't open Kura

1. Open System Settings
2. Go to Privacy & Security
3. Next to "Kura was blocked", click Open Anyway
4. Open Kura again, then click Open Anyway

You only do this once.
TEXT

rm -f "$image"
hdiutil create -quiet -fs HFS+ -volname Kura -srcfolder "$room" -format UDZO -imagekey zlib-level=9 "$image"
hdiutil verify -quiet "$image"
echo "built $image"
