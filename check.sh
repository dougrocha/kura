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

# The files a part can read. A folder counts for every part until it is ruled out here.
read_by() {
    case $1-$system in
    lint-* | server-* | queries-*) awk -F'\t' '$2 == "ios/Info.plist" || $2 !~ /^(windows|macos|ios|scripts|hooks|\.claude)\//' ;;
    app-windows) awk -F'\t' '$2 !~ /^(macos|ios|scripts|hooks|\.claude)\//' ;;
    app-mac | iphone-mac) awk -F'\t' '$2 !~ /^(windows|hooks|\.claude)\//' ;;
    *) cat ;;
    esac
}

# A part's pass can outlive many commits, so it must not outlive the compilers.
toolchain() {
    rustc --version
    case $system in
    windows) odin version ;;
    mac) xcodebuild -version ;;
    esac
}

# Pipes, not <<<: Git Bash hangs on a here-string of just over 64 KB, which is how long this list is.
pass_for() {
    local key
    key=$({ git ls-tree -r "$1" | grep -v '\.md$' | read_by "$2" && echo "$tools"; } | git hash-object --stdin) || return
    echo "$passes/$system-$2-$key"
}

tools=$(toolchain)
parts=(${stages[@]})

if [ "${1-}" = passed ]; then
    missing=
    for part in "${parts[@]}"; do
        pass=$(pass_for "${2:-HEAD}" "$part")
        [ -e "$pass" ] || missing+=" $part"
    done
    [ -n "$missing" ] || exit 0
    echo "$(git rev-parse --short "${2:-HEAD}") has not passed on this computer:$missing. Run: just check" >&2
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
todo=
for part in "${parts[@]}"; do
    pass=$(pass_for "$tree" "$part")
    echo "$pass" >"$tmp/$part.pass"
    if [ -e "$pass" ]; then
        echo "pass $part, already passed on what it reads"
    else
        todo+=" $part"
    fi
done
if [ -z "$todo" ]; then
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
        [[ " $todo " == *" $part "* ]] || continue
        (
            started=$SECONDS
            "$part" >"$logs/$part.log" 2>&1 &
            if wait $!; then
                echo "pass $part $((SECONDS - started))s"
                : >"$tmp/$part.passed"
            else
                tail -n 30 "$logs/$part.log"
                echo "FAIL $part $((SECONDS - started))s, full log: $logs/$part.log"
                exit 1
            fi
        ) &
        running+=($!)
    done
    [ ${#running[@]} = 0 ] || for job in "${running[@]}"; do wait "$job" || failed=1; done
done

# What passed is kept even when another part failed, so the next run repeats only the failed one.
tree=$(files_now)
changed=0
for part in $todo; do
    pass=$(cat "$tmp/$part.pass")
    if [ "$(pass_for "$tree" "$part")" != "$pass" ]; then
        changed=1
    elif [ -e "$tmp/$part.passed" ]; then
        date >"$pass"
    fi
done
[ $failed = 0 ] || exit 1
[ $changed = 0 ] || { echo "FAIL: files changed during the check, run it again"; exit 1; }
echo "ready in ${SECONDS}s$skipped"
