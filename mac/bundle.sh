#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
cargo build --release -p kura --bin kura
swift build -c release --package-path mac

app=mac/build/Kura.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "mac/.build/release/Kura" "$app/Contents/MacOS/Kura"
# The `kura` CLI, which the app runs as `kura serve`. Not named `kura`: it
# would overwrite `Kura`, since the filesystem ignores case.
cp target/release/kura "$app/Contents/MacOS/kura-server"
# The app must run on any Mac and be signed with the hardened runtime, which
# refuses dylibs with a different Team ID (Homebrew's). Fail if one is linked.
if bad=$(otool -L "$app/Contents/MacOS/kura-server" | tail -n +2 | grep -E '^[[:space:]]*(/opt/homebrew|/usr/local)/'); then
    echo "error: kura-server links non-system libraries; it would crash on launch:" >&2
    echo "$bad" >&2
    exit 1
fi
# The Liquid Glass icon: actool compiles the Icon Composer file into
# Assets.car (read through CFBundleIconName) and an AppIcon.icns fallback.
xcrun actool mac/Resources/AppIcon.icon --compile "$app/Contents/Resources" \
    --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist /dev/null --output-format human-readable-text >/dev/null
build=$(date +%Y%m%d%H%M%S)
sed -e "s/__VERSION__/$version/g" -e "s/__BUILD__/$build/g" mac/Info.plist > "$app/Contents/Info.plist"

# A stable identity keeps the firewall and Local Network permissions across
# builds; `just signing-identity` makes one. Without it, sign ad hoc.
identity=-
if security find-certificate -c "Kura Local Signing" >/dev/null 2>&1; then
    identity="Kura Local Signing"
fi
# Inside out: the nested binary first, then the app.
codesign --force --options runtime --timestamp=none --sign "$identity" "$app/Contents/MacOS/kura-server"
codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
codesign --verify --strict --verbose=1 "$app"
echo "built $app ($version)"
