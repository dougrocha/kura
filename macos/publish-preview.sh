#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

commit=$(git rev-parse HEAD)
build=$(git rev-list --count --first-parent HEAD)
version=$(sed -n 's/^version = "\([0-9]*\.[0-9]*\)\..*"/\1/p' Cargo.toml | head -1).$build
app=kura-macos-arm64.dmg

unchanged() {
    local edits
    edits=$(git status --porcelain) || exit 1
    [ -z "$edits" ] && [ "$(git rev-parse HEAD)" = "$commit" ] || { echo "There are uncommitted files, or the commit changed." >&2; exit 1; }
}
unchanged

if [ "${1-}" != "$build" ]; then
    echo "Nothing was published. To add $app to Kura $version: just publish-preview $build"
    exit
fi

./check.sh passed
target=$(gh release view "v$version" --json targetCommitish --jq .targetCommitish) ||
    { echo "Kura $version isn't out on GitHub yet, so there's nothing to add the Mac app to." >&2; exit 1; }
[ "$target" = "$commit" ] || { echo "Kura $version on GitHub is a different commit than this one." >&2; exit 1; }

macos/dmg.sh "$build"
unchanged
gh release upload "v$version" "macos/build/$app" --clobber
