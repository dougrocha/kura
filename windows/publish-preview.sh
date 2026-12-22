#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

git fetch -q origin main
commit=$(git rev-parse HEAD)
build=$(git rev-list --count --first-parent HEAD)
version=$(sed -n 's/^version = "\([0-9]*\.[0-9]*\)\..*"/\1/p' Cargo.toml | head -1).$build
app=kura-windows-x86_64.exe

[ "$commit" = "$(git rev-parse origin/main)" ] || { echo "This isn't the newest commit on GitHub's main." >&2; exit 1; }
unchanged() {
    local edits
    edits=$(git status --porcelain) || exit 1
    [ -z "$edits" ] && [ "$(git rev-parse HEAD)" = "$commit" ] || { echo "There are uncommitted files, or the commit changed." >&2; exit 1; }
}
unchanged
./check.sh passed

live=$(gh release list --exclude-drafts --exclude-pre-releases --limit 100 --json tagName --jq '.[].tagName' | sed -n 's/^v[0-9]*\.[0-9]*\.\([0-9]*\)$/\1/p' | sort -n | tail -1)
[ "$build" -gt "${live:-0}" ] || { echo "Build $live is already out, and $build isn't newer." >&2; exit 1; }

if [ "${1-}" != "$build" ]; then
    echo "Nothing was published. To put out Kura $version: just publish-preview $build"
    exit
fi

(cd windows && odin run build.odin -file -- package "-build:$build")
unchanged
gh release create "v$version" "windows/build/$app" --target "$commit" --latest --title "Kura $version" --notes "Windows 11: download \`$app\` and open it."
