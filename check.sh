#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

case $(uname -s) in
MINGW* | MSYS*) system=windows stages=("lint server" app) not_here="the Mac and iPhone apps" ;;
Darwin) system=mac stages=("lint server queries" "app iphone") not_here="the Windows app" ;;
*) system=linux stages=("lint server") not_here="the Windows, Mac and iPhone apps" ;;
esac

lint() {
    cargo fmt --all --check
    CARGO_TARGET_DIR=$main/target/lint cargo clippy --workspace --all-targets --locked -- -D warnings
}

server() {
    CARGO_TARGET_DIR=$main/target cargo test --workspace --locked
}

queries() {
    CARGO_TARGET_DIR=$main/target/queries DATABASE_URL=sqlite://$tmp/queries.db cargo sqlx database setup --source crates/kura-core/migrations
    CARGO_TARGET_DIR=$main/target/queries DATABASE_URL=sqlite://$tmp/queries.db cargo sqlx prepare --workspace --check
}

app() {
    if [ $system = mac ]; then
        swift test --package-path macos
        return
    fi
    # --workspace picks the features `server` built with, so cargo reuses its crates. `-p kura` compiles four again.
    CARGO_TARGET_DIR=$main/target cargo build --workspace --bin kura --locked
    cd windows
    mkdir -p build
    odin build build.odin -file -out:build/build_tool.exe
    KURA_BIN=$(cygpath -w "$main/target/debug/kura.exe") ./build/build_tool.exe check
}

iphone() {
    just ios-test
}

forget_worktree() {
    local target
    for target in "$main/target" "$main/target/lint" "$main/target/queries"; do
        [ ! -d "$target" ] || CARGO_TARGET_DIR=$target cargo clean --quiet --workspace
    done
}

common=$(git rev-parse --path-format=absolute --git-common-dir)
main=$(dirname "$common")
passes=$common/passed
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$passes"

files_now() {
    cp "$(git rev-parse --path-format=absolute --git-path index)" "$tmp/index" &&
        GIT_INDEX_FILE=$tmp/index git add -A &&
        GIT_INDEX_FILE=$tmp/index git write-tree
}

pass_for() {
    local files
    files=$(git ls-tree -r "$1") || return
    echo "$passes/$system-$(grep -v '\.md$' <<<"$files" | git hash-object --stdin)"
}

if [ "${1-}" = passed ]; then
    pass=$(pass_for "${2:-HEAD}")
    [ -e "$pass" ] && exit
    echo "$(git rev-parse --short "${2:-HEAD}") has not passed on this computer. Run: just check" >&2
    exit 1
fi

git config core.hooksPath hooks

lock=${TMPDIR:-/tmp}/just-check.lock
until mkdir "$lock" 2>/dev/null; do
    holder=$(cat "$lock/pid" 2>/dev/null || { sleep 2; cat "$lock/pid" 2>/dev/null; } || echo gone)
    if ! kill -0 "$holder" 2>/dev/null; then
        rm -rf "$lock"
    else
        echo "waiting for another check on this computer"
        sleep 5
    fi
done
echo $$ >"$lock/pid"
trap 'rm -rf "$tmp" "$lock"' EXIT

skipped=${not_here:+. Not checked here: $not_here}
tree=$(files_now)
pass=$(pass_for "$tree")
if [ -e "$pass" ]; then
    echo "ready: these files already passed on this computer$skipped"
    exit
fi

if [ "$(git rev-parse --path-format=absolute --git-dir)" != "$common" ]; then
    forget_worktree
    trap 'forget_worktree; rm -rf "$tmp" "$lock"' EXIT
fi

logs=$passes/logs
mkdir -p "$logs"
failed=0
for stage in "${stages[@]}"; do
    running=()
    for part in $stage; do
        (
            started=$SECONDS
            "$part" >"$logs/$part.log" 2>&1 &
            if wait $!; then
                echo "pass $part $((SECONDS - started))s"
            else
                tail -n 30 "$logs/$part.log"
                echo "FAIL $part $((SECONDS - started))s, full log: $logs/$part.log"
                exit 1
            fi
        ) &
        running+=($!)
    done
    for job in "${running[@]}"; do wait "$job" || failed=1; done
done
[ $failed = 0 ] || exit 1

tree=$(files_now)
after=$(pass_for "$tree")
[ "$after" = "$pass" ] || { echo "FAIL: files changed during the check, run it again"; exit 1; }
date >"$pass"
echo "ready in ${SECONDS}s$skipped"
