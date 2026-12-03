#!/usr/bin/env bash
# Rebuild mac/Resources/AppIcon.icns from AppIcon.svg. Needs a Mac (iconutil)
# and rsvg-convert (`brew install librsvg`).
set -euo pipefail
cd "$(dirname "$0")/Resources"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
iconset="$work/AppIcon.iconset"
mkdir "$iconset"

# Each standard size at 1x, plus the next size up named as its @2x.
for size in 16 32 128 256 512; do
    rsvg-convert -w "$size" -h "$size" AppIcon.svg -o "$iconset/icon_${size}x${size}.png"
    rsvg-convert -w $((size * 2)) -h $((size * 2)) AppIcon.svg -o "$iconset/icon_${size}x${size}@2x.png"
done

iconutil -c icns "$iconset" -o AppIcon.icns
echo "built mac/Resources/AppIcon.icns"
