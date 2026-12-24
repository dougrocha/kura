#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

release=${1-}
[[ $release =~ ^[0-9]*$ ]] || { echo "usage: macos/bundle.sh [build number]" >&2; exit 2; }
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
[ -z "$release" ] || version=$(sed -n 's/^version = "\([0-9]*\.[0-9]*\)\..*"/\1/p' Cargo.toml | head -1).$release
CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=~" CFLAGS="${CFLAGS:-} -ffile-prefix-map=$HOME=~" \
    cargo build --release -p kura --bin kura
swift build -c release --package-path macos

app=macos/build/Kura.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "macos/.build/release/Kura" "$app/Contents/MacOS/Kura"
# Not named `kura`: it would overwrite `Kura`, since the filesystem ignores case.
cp target/release/kura "$app/Contents/MacOS/kura-server"
strip -S "$app/Contents/MacOS/Kura"
# Kura is for Apple silicon only, so a binary with any other architecture in it is a mistake.
for binary in "$app/Contents/MacOS/Kura" "$app/Contents/MacOS/kura-server"; do
    architectures=$(lipo -archs "$binary")
    [ "$architectures" = arm64 ] || { echo "error: $binary is built for $architectures, not arm64 alone" >&2; exit 1; }
done
# The app must run on any Mac and be signed with the hardened runtime, which
# refuses dylibs with a different Team ID (Homebrew's).
if bad=$(otool -L "$app/Contents/MacOS/kura-server" | tail -n +2 | grep -E '^[[:space:]]*(/opt/homebrew|/usr/local)/'); then
    echo "error: kura-server links non-system libraries; it would crash on launch:" >&2
    echo "$bad" >&2
    exit 1
fi
if grep -qrF "$HOME/" "$app"; then
    echo "error: $app contains the path of your home folder" >&2
    exit 1
fi
xcrun actool macos/Resources/AppIcon.icon --compile "$app/Contents/Resources" \
    --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist /dev/null --output-format human-readable-text >/dev/null
build=${release:-$(date +%Y%m%d%H%M%S)}
sed -e "s/__VERSION__/$version/g" -e "s/__BUILD__/$build/g" macos/Info.plist > "$app/Contents/Info.plist"
# Only a build made for a release carries its build number, and only those ask GitHub for an update.
[ -z "$release" ] || /usr/libexec/PlistBuddy -c "Add :KuraBuild string $release" "$app/Contents/Info.plist" >/dev/null

identity=-
if security find-certificate -c "Kura Local Signing" >/dev/null 2>&1; then
    identity="Kura Local Signing"
fi
if [ -n "$release" ] && [ "$identity" = - ]; then
    echo "error: a release has to be signed with the same certificate every time, or updates can't replace it." >&2
    echo "Run: just signing-identity" >&2
    exit 1
fi
codesign --force --options runtime --timestamp=none --sign "$identity" "$app/Contents/MacOS/kura-server"
codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
codesign --verify --strict --verbose=1 "$app"
echo "built $app ($version)"
