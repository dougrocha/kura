#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

git fetch -q origin main
commit=$(git rev-parse HEAD)
build=$(git rev-list --count --first-parent HEAD)
setup=Kura-Setup-$build.exe
notes="The newest build of \`main\` for Windows: build $build, from $commit."

[ "$commit" = "$(git rev-parse origin/main)" ] || { echo "This isn't the newest commit on GitHub's main." >&2; exit 1; }
unchanged() {
    local edits
    edits=$(git status --porcelain) || exit 1
    [ -z "$edits" ] && [ "$(git rev-parse HEAD)" = "$commit" ] || { echo "There are uncommitted files, or the commit changed." >&2; exit 1; }
}
unchanged
./check.sh passed

tags=$(gh release list --limit 100 --json tagName --jq '.[].tagName')
files= live=0
if grep -qx preview <<<"$tags"; then
    files=$(gh release view preview --json assets --jq '.assets[].name')
    if grep -qx Kura-Preview.json <<<"$files"; then
        live=$(gh release download preview --pattern Kura-Preview.json --output - | sed -n 's/.*"build": *\([0-9]*\).*/\1/p')
        [ -n "$live" ] || { echo "Couldn't read which build is out now." >&2; exit 1; }
    fi
fi
[ "$build" -gt "$live" ] || { echo "Build $live is already out, and $build isn't newer." >&2; exit 1; }

if [ "${1-}" != "$build" ]; then
    echo "Nothing was published. To replace build $live with build $build: just publish-preview $build"
    exit
fi

(cd windows && odin run build.odin -file -- package "-build:$build" "-commit:$commit")
unchanged
cd windows/build
grep -q "\"$setup\"" Kura-Preview.json

grep -qx preview <<<"$tags" || gh release create preview --prerelease --target "$commit" --title "Kura preview" --notes "$notes"
gh release upload preview "$setup" --clobber
cp "$setup" Kura-Setup.exe
gh release upload preview Kura-Setup.exe --clobber
gh release edit preview --notes "$notes"
gh api --silent --method PATCH "repos/{owner}/{repo}/git/refs/tags/preview" -f "sha=$commit" -F force=true
gh release upload preview Kura-Preview.json --clobber
for old in $(grep -E '^Kura-Setup-[0-9]+\.exe$' <<<"$files" | grep -vx "$setup" || true); do
    gh release delete-asset preview "$old" --yes
done
