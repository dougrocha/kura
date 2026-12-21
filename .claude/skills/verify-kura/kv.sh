#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
KURA="${KURA_BIN:-$REPO/target/debug/kura}"
REAL_SYNC_PORT=7879
REAL_HTTP_PORT=7878
SOCK_MAX=100 # a Unix socket path must fit in 104 bytes on macOS, 108 on Linux

die() { echo "kv: $*" >&2; exit 1; }
need_run() { [[ -n "${KV_RUN:-}" ]] || die "set KV_RUN=<id> (run 'kv.sh up' without it to get one)"; }
scratch() { echo "/tmp/kv-$KV_RUN"; }
evidence() { echo "/tmp/kura-verify/$KV_RUN"; }
dir_of() { echo "$(scratch)/${1:-a}"; }

alive() { [[ -f "$1/pid" ]] && kill -0 "$(<"$1/pid")" 2>/dev/null; }
cmdline() { ps -ww -o command= -p "$1" 2>/dev/null; }

ours() {
  local d="$1"
  alive "$d" && cmdline "$(<"$d/pid")" | grep -qF -- "--library $d/library"
}

listeners() {
  if command -v lsof >/dev/null; then lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null || true
  else ss -ltnpH "sport = :$1" 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 || true; fi
}

stragglers() {
  ps -axww -o pid=,command= | awk -v f=--library -v s="$(scratch)/" -v me="$$" -v up="$PPID" 'index($0, f " " s) && $1 != me && $1 != up'
}

load() {
  [[ -f "$1/env" ]] || die "no instance at $1 (run 'up' first)"
  # shellcheck disable=SC1091
  source "$1/env"
  KURA="${KV_BIN:-$KURA}"
}

cmd_build() {
  export DATABASE_URL="sqlite://$REPO/dev.db"
  (cd "$REPO" && cargo build -p kura)
}

cmd_up() {
  local name="a" sync=0
  for arg in "$@"; do
    case "$arg" in --sync) sync=1 ;; *) name="$arg" ;; esac
  done
  [[ -x "$KURA" ]] || die "$KURA is missing: run 'kv.sh build'"
  [[ -n "${KV_RUN:-}" ]] || KV_RUN="r$RANDOM"
  local d; d="$(dir_of "$name")"
  [[ ! -e "$d" ]] || die "$d already exists: pick another name or run 'down'"
  local sock="$d/state/device/sync.sock"
  ((${#sock} <= SOCK_MAX)) || die "control socket path $sock is ${#sock} bytes, over $SOCK_MAX: use a shorter name or KV_RUN"
  mkdir -p "$d/library" "$d/state" "$(evidence)"
  printf '[sync]\ntailscale = false\n' >"$d/config.toml"
  local args=(serve --library "$d/library" --state "$d/state" --bind 127.0.0.1:0)
  ((sync)) && args+=(--sync --sync-bind 127.0.0.1:0)
  # python3 because macOS has no setsid.
  KURA_CONFIG="$d/config.toml" KURA_STATE="$d/state" \
    python3 -I -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$KURA" "${args[@]}" \
    >"$d/server.log" 2>&1 </dev/null &
  echo $! >"$d/pid"
  local line
  for _ in $(seq 1 100); do
    line="$(grep -m1 '^kura-server ready ' "$d/server.log" 2>/dev/null || true)"
    [[ -n "$line" ]] && break
    alive "$d" || { cat "$d/server.log" >&2; die "server exited before ready (log above)"; }
    sleep 0.2
  done
  [[ -n "$line" ]] || die "no ready line after 20 s; see $d/server.log"
  local json="${line#kura-server ready }" url sock="" syncaddr=""
  url="$(jq -r .url <<<"$json")"
  ((sync)) && sock="$(jq -r '.sync.control // empty' <<<"$json")"
  ((sync)) && syncaddr="$(sed -n 's/^kura-server: sync on \([^ ]*\) .*/\1/p' "$d/server.log" | head -1)"
  ((sync)) && [[ -z "$sock" ]] && die "sync did not start: $(jq -c .sync <<<"$json")"
  {
    echo "KV_RUN=$KV_RUN"
    echo "KV_NAME=$name"
    echo "KV_DIR=$d"
    echo "KV_PID=$(<"$d/pid")"
    echo "KV_BIN=$KURA"
    echo "KV_URL=$url"
    echo "KV_SOCK=$sock"
    echo "KV_SYNC=$syncaddr"
    echo "KV_LIBRARY=$d/library"
    echo "KV_STATE=$d/state"
    echo "KV_CONFIG=$d/config.toml"
  } >"$d/env"
  cat "$d/env"
}

cmd_bundle() {
  [[ "$(uname)" == Darwin ]] || die "bundle needs macOS: the app bundle is only built there"
  (cd "$REPO" && just bundle) >&2 || die "just bundle failed"
  KURA="$REPO/mac/build/Kura.app/Contents/MacOS/kura-server"
  cmd_up "${1:-app}" --sync
}

cmd_doctor() {
  need_run
  local d; d="$(dir_of "${1:-a}")" bad=0
  ok() { echo "ok    $*"; }
  no() { echo "FAIL  $*"; bad=1; }
  load "$d"
  ours "$d" && ok "pid $KV_PID is this run's server" || no "pid $KV_PID is gone or not started by this run"
  local port="${KV_URL##*:}"
  [[ "$port" != "$REAL_SYNC_PORT" && "$port" != "$REAL_HTTP_PORT" ]] && ok "HTTP port $port is not the user's" || no "HTTP port $port is the user's"
  [[ "$KV_URL" == http://127.0.0.1:* ]] && ok "bound to loopback" || no "not loopback: $KV_URL"
  [[ "$(curl -fsS --max-time 3 "$KV_URL/health" 2>&1)" == ok ]] && ok "GET /health answers ok" || no "GET /health failed"
  listeners "$port" | grep -qx "$KV_PID" && ok "port $port is owned by pid $KV_PID" || no "port $port is not owned by our pid"
  if [[ -n "$KV_SOCK" ]]; then
    [[ "$KV_SOCK" == "$d"/* ]] && ok "control socket is under the scratch folder" || no "control socket outside scratch: $KV_SOCK"
    local dev; dev="$(curl -fsS --max-time 3 --unix-socket "$KV_SOCK" http://localhost/sync/device 2>&1 || true)"
    jq -e '.fingerprint' >/dev/null 2>&1 <<<"$dev" \
      && ok "control socket answers: $(jq -r '"\(.name) \(.short) sync port \(.port) tailscale.enabled=\(.tailscale.enabled)"' <<<"$dev")" \
      || no "control socket does not answer: $dev"
    [[ "$(jq -r '.tailscale.enabled' <<<"$dev" 2>/dev/null)" == false ]] && ok "Tailscale trust is off" || no "Tailscale trust is on or unknown"
    [[ "$KV_SYNC" == 127.0.0.1:* && "$KV_SYNC" != *":$REAL_SYNC_PORT" ]] && ok "sync address $KV_SYNC is loopback, not the user's" || no "sync address $KV_SYNC is not a loopback throwaway port"
    local addrs; addrs="$(curl -fsS --max-time 3 --unix-socket "$KV_SOCK" http://localhost/sync/devices 2>/dev/null \
      | jq -r '.paired[]? | "\(.name) \(.address)"' || true)"
    if grep -qE ":$REAL_SYNC_PORT\$|[^ ]+ null\$" <<<"$addrs"; then
      no "a paired device is at the user's port or has no address (pair again with that device's server up): $(tr '\n' ';' <<<"$addrs")"
    else ok "paired devices are at throwaway ports: ${addrs:-none}"; fi
  fi
  [[ "$KV_CONFIG" == "$d"/* && "$KV_LIBRARY" == "$d"/* ]] && ok "library, state and config are under $d" || no "paths escape the scratch folder"
  local newer; newer="$(find "$REPO/src" "$REPO/kura-core/src" "$REPO/kura-core/migrations" "$REPO/kura-server/src" \
    -type f -newer "$KURA" 2>/dev/null | head -1)"
  [[ -z "$newer" ]] && ok "binary is newer than the sources ($("$KURA" --version))" \
    || no "binary is older than $newer: run 'kv.sh build'"
  KURA_CONFIG="$KV_CONFIG" KURA_STATE="$KV_STATE" "$KURA" --library "$KV_LIBRARY" doctor >/dev/null 2>&1 \
    && ok "library and files agree (kura doctor)" || no "kura doctor reports a problem"
  exit "$bad"
}

real_paths=("$HOME/Pictures/kura" "$HOME/.config/kura" "$HOME/Library/Application Support/com.kura"
  "$HOME/Library/Preferences/com.kura" "$HOME/Library/Caches/com.kura" "$HOME/.local/share/kura"
  "$HOME/.local/state/kura" "$HOME/.cache/kura")
refuse_real() {
  local a p
  for a in "$@"; do
    for p in "${real_paths[@]}"; do
      [[ "$a" != *"$p"* ]] || die "'$a' is in the user's real Kura ($p): use a file made by 'kv.sh png' under /tmp/kura-verify/\$KV_RUN"
    done
  done
}

sync_target() {
  local a
  for a in "$@"; do
    case "$a" in -*) ;; *) echo "$a"; return ;; esac
  done
}

cmd_cli() {
  need_run; local name="$1"; shift
  local d a; d="$(dir_of "$name")"; load "$d"
  refuse_real "$@"
  for a in "$@"; do
    case "$a" in
      --library | --library=* | --state | --state=*) die "'$a' would replace $name's throwaway library or state with another: kv.sh cli already passes them" ;;
    esac
  done
  case "${1:-} ${2:-}" in
    "add http://"* | "add https://"*) die "kura add <url> fetches from the network: add a file made by 'kv.sh png'" ;;
    "pick "*) die "kura pick copies to the user's real clipboard: it is not verifiable here" ;;
    "tui "*) die "kura tui needs a terminal: run 'kv.sh tui $name'" ;;
    "sync pair" | "sync pull" | "sync repair")
      local target link='^kura://pair\?address=([^&]+)&key=[A-Za-z0-9_-]+$'
      target="$(sync_target "${@:3}")"
      if [[ "$2" == pair && "$target" =~ $link ]]; then target="${BASH_REMATCH[1]}"; fi
      [[ -z "$target" && "$2" == pair ]] \
        || [[ "$target" =~ ^127\.0\.0\.1:[0-9]+$ && "$target" != *":$REAL_SYNC_PORT" ]] \
        || die "sync $2 '$target': name the other instance by its KV_SYNC address (127.0.0.1:<port>), or pair by the link its 'sync pair' shows, never a name or $REAL_SYNC_PORT"
      [[ "$2" != pair ]] || { [[ -n "$KV_SOCK" ]] && ours "$d"; } \
        || die "sync pair needs $name's server running with sync: 'kv.sh up $name --sync'" ;;
  esac
  KURA_CONFIG="$KV_CONFIG" KURA_STATE="$KV_STATE" exec "$KURA" --library "$KV_LIBRARY" "$@"
}

proof() {
  echo "\$ cargo $*"
  cargo "$@" 2>&1
}

cmd_prove() {
  local feature="${1:-}" out
  KV_RUN="${KV_RUN:-r$RANDOM}"
  out="$(evidence)/$feature/transcript.txt"
  cd "$REPO"
  case "$feature" in
    add-and-list | search | http-api | sync | tui) mkdir -p "$(dirname "$out")" ;;
    *) die "prove what? add-and-list, search, http-api, sync or tui, not '$feature'" ;;
  esac
  case "$feature" in
    add-and-list) proof test --test cli ;;
    search) proof nextest run -p kura-server --test api search_answers && proof nextest run --test cli_caption ;;
    http-api) proof nextest run -p kura-server --test api ;;
    sync) proof test --test cli_sync ;;
    tui) proof nextest run --workspace tui:: ;;
  esac | tee "$out" || die "$feature is not proven (see $out)"
  echo "$feature proven; evidence in $out"
}

cmd_ctl() {
  need_run; local name="$1" method="$2" path="$3" body="${4:-}"
  local d; d="$(dir_of "$name")"; load "$d"
  [[ -n "$KV_SOCK" ]] || die "instance $name was started without --sync"
  local args=(-sS --max-time 40 --unix-socket "$KV_SOCK" -X "$method" "http://localhost$path")
  [[ -n "$body" ]] && args+=(-H 'content-type: application/json' -d "$body")
  curl "${args[@]}"; echo
}

cmd_png() {
  local path="$1" seed="${2:?seed}"
  refuse_real "$path"
  python3 -I - "$path" "$seed" <<'PY'
import struct, sys, zlib, hashlib
path, seed = sys.argv[1], sys.argv[2]
h = hashlib.sha256(seed.encode()).digest()
w = hh = 32
rows = b"".join(b"\x00" + bytes(h[(x + y) % 32] ^ (x * 7 + y * 3) & 255 for x in range(w) for _ in range(3)) for y in range(hh))
def chunk(t, d):
    c = struct.pack(">I", len(d)) + t + d
    return c + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, hh, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
open(path, "wb").write(png)
PY
  echo "$path"
}

cmd_tui() {
  need_run; local name="${1:-a}" d block; d="$(dir_of "$name")"; load "$d"
  [[ -z "$KV_SOCK" ]] || die "instance $name runs sync; start a plain one for the TUI ('kv.sh up <name>' without --sync)"
  [[ ! -f "$d/tui-block" ]] || ! rex capture -b "$(<"$d/tui-block")" >/dev/null 2>&1 \
    || die "instance $name already has a TUI in Rex $(<"$d/tui-block")"
  block="$(rex run --focus=false --shell=none -- env KURA_CONFIG="$KV_CONFIG" KURA_STATE="$KV_STATE" \
    "$KURA" --library "$KV_LIBRARY" tui --sync-bind 127.0.0.1:0)"
  echo "$block" > "$d/tui-block"
  local i
  for ((i = 0; i < 75; i++)); do rex capture -b "$block" --trim 2>/dev/null | grep -q Images && break; sleep 0.2; done
  ((i < 75)) || die "the TUI in Rex $block did not draw its image list in 15 s: see 'kv.sh screen $name'"
  echo "TUI up in Rex $block. Keys: kv.sh keys $name <key>...   Screen: kv.sh screen $name"
}

cmd_keys() {
  need_run; local name="${1:-a}" d k; d="$(dir_of "$name")"; shift
  for k in "$@"; do
    case "$k" in
      [Ee][Nn][Tt][Ee][Rr] | [Rr][Ee][Tt][Uu][Rr][Nn] | ctrl+[mjMJ] | o)
        die "refusing key '$k': on the list, Enter copies to the user's real clipboard and o opens the image on their screen. Leave the search box with esc." ;;
    esac
  done
  [[ -f "$d/tui-block" ]] || die "instance $name has no TUI: run 'kv.sh tui $name'"
  rex send-key -b "$(<"$d/tui-block")" "$@"
}

text_box_open() { grep -qE '┌(Search|Rename|Add tag|Remove tag)' <<<"$(rex capture -b "$1" --trim)"; }

cmd_type() {
  need_run; local name="${1:-a}" d blk i; d="$(dir_of "$name")"; shift
  [[ -f "$d/tui-block" ]] || die "instance $name has no TUI: run 'kv.sh tui $name'"
  blk="$(<"$d/tui-block")"
  local tries="${KV_TYPE_TRIES:-20}"
  [[ "$tries" =~ ^[1-9][0-9]{0,2}$ ]] || die "KV_TYPE_TRIES must be a number from 1 to 999, not '$tries'"
  for ((i = 1; ; i++)); do
    text_box_open "$blk" && break
    ((i < tries)) || die "no text box is open in $name's TUI, and on the list letters are commands (o opens the image on the user's screen): press / first, 'kv.sh keys $name /'"
    sleep 0.1
  done
  rex send -b "$blk" "$*"
}

cmd_screen() {
  need_run; local name="${1:-a}" d; d="$(dir_of "$name")"
  [[ -f "$d/tui-block" ]] || die "instance $name has no TUI: run 'kv.sh tui $name'"
  rex capture -b "$(<"$d/tui-block")" --trim
}

cmd_down() {
  need_run
  local d left=0
  for d in "$(scratch)"/*/; do
    [[ -d "$d" ]] || continue
    d="${d%/}"
    if ours "$d"; then
      local pid; pid="$(<"$d/pid")"
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
      kill -0 "$pid" 2>/dev/null && { kill -9 "$pid" 2>/dev/null || true; }
      echo "stopped $(basename "$d") (pid $pid)"
    elif alive "$d"; then
      echo "kv: pid $(<"$d/pid") in $d is not this run's server; leaving it alone" >&2
    fi
  done
  local blk
  for blk in "$(scratch)"/*/tui-block; do
    [[ -f "$blk" ]] || continue
    rex block close "$(<"$blk")" >/dev/null 2>&1 && echo "closed Rex tab $(<"$blk")" || true
  done
  local s; for _ in $(seq 1 50); do s="$(stragglers)"; [[ -z "$s" ]] && break; sleep 0.1; done
  [[ -z "$s" ]] || { echo "kv: still running on this run's scratch folder; stop them by pid:" >&2; echo "$s" >&2; left=1; }
  case "$(scratch)" in /tmp/kv-?*) rm -rf "$(scratch)" ;; *) die "refusing to remove $(scratch)" ;; esac
  [[ ! -e "$(scratch)" ]] || { echo "kv: $(scratch) is still there" >&2; left=1; }
  [[ -d "$(evidence)" ]] || { echo "kv: evidence folder $(evidence) is missing" >&2; left=1; }
  local keys; keys="$(grep -rl -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' "$(evidence)" 2>/dev/null || true)"
  [[ -z "$keys" ]] || { echo "kv: evidence holds a private key (never copy device.pem); delete it:" >&2; echo "$keys" >&2; left=1; }
  ((left)) && exit 1
  echo "removed $(scratch); no process of this run is left; evidence kept in $(evidence)"
}

usage() {
  cat <<'EOF'
usage:
  kv.sh build                              build the debug kura binary
  kv.sh up [name] [--sync]                 start an isolated instance and print its env
  kv.sh bundle [name]                      macOS: build Kura.app, start its bundled server (--sync) as an instance
  kv.sh doctor [name]                      read-only health and isolation check
  kv.sh prove <feature>                    run the tests that drive add-and-list, search, http-api, sync or tui; keep the output
  kv.sh cli <name> <kura args>             run kura on that instance's library, state and config
  kv.sh ctl <name> <METHOD> <path> [json]  call that instance's sync control socket
  kv.sh tui <name>                         kura tui in a new Rex tab
  kv.sh keys <name> <key>...               press keys in that TUI (rex send-key names: down, esc, /, q)
  kv.sh type <name> <text>                 type into that TUI's open text box
  kv.sh screen <name>                      print that TUI's screen
  kv.sh png <path> <seed>                  write a small PNG unique to the seed
  kv.sh down                               stop this run, close its TUIs, remove scratch, keep evidence
EOF
  exit 2
}

case "${1:-}" in
  build) cmd_build ;;
  up) shift; cmd_up "$@" ;;
  bundle) shift; cmd_bundle "$@" ;;
  doctor) shift; cmd_doctor "$@" ;;
  cli) shift; cmd_cli "$@" ;;
  prove) shift; cmd_prove "$@" ;;
  ctl) shift; cmd_ctl "$@" ;;
  tui) shift; cmd_tui "$@" ;;
  keys) shift; cmd_keys "$@" ;;
  type) shift; cmd_type "$@" ;;
  screen) shift; cmd_screen "$@" ;;
  png) shift; cmd_png "$@" ;;
  down) cmd_down ;;
  *) usage ;;
esac
