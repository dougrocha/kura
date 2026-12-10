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
cp mac/Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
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
