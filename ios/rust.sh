#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

case "${PLATFORM_NAME:-iphonesimulator}" in
    iphoneos) target=aarch64-apple-ios ;;
    iphonesimulator) target=aarch64-apple-ios-sim ;;
    *) echo "error: kura-ios doesn't build for $PLATFORM_NAME" >&2; exit 1 ;;
esac
# Without it, cc builds the C dependencies (aws-lc, SQLite) for the newest iOS.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}"
# Xcode's environment points cc at the app's SDK; cargo's build scripts run on the Mac.
unset SDKROOT
cargo build --release -p kura-ios --target "$target"
