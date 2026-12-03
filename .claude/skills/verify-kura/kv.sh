#!/usr/bin/env bash
# kv.sh: launch, check and tear down isolated Kura instances for verification.
# Read SKILL.md first. Every instance gets its own library, state, config and
# control socket under /tmp/kv-$KV_RUN/<name>/, and never touches the user's real Kura.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
KURA="${KURA_BIN:-$REPO/target/debug/kura}"
REAL_SYNC_PORT=7879

die() { echo "kv: $*" >&2; exit 1; }
need_run() { [[ -n "${KV_RUN:-}" ]] || die "set KV_RUN=<id> (run 'kv.sh up' without it to get one)"; }
scratch() { echo "/tmp/kv-$KV_RUN"; }
evidence() { echo "/tmp/kura-verify/$KV_RUN"; }
dir_of() { echo "$(scratch)/${1:-a}"; }

alive() { [[ -f "$1/pid" ]] && kill -0 "$(<"$1/pid")" 2>/dev/null; }

# Only trust a pid that is still the server this run started: its cmdline names our scratch folder.
ours() {
  local d="$1"
  alive "$d" && tr '\0' ' ' <"/proc/$(<"$d/pid")/cmdline" | grep -qF -- "--library $d/library"
}

load() { # load <dir>: source the instance's env file
  [[ -f "$1/env" ]] || die "no instance at $1 (run 'up' first)"
  # shellcheck disable=SC1091
  source "$1/env"
}

cmd_build() {
  export DATABASE_URL="sqlite://$REPO/dev.db"
  (cd "$REPO" && cargo build -p kura -p kura-server)
}

cmd_up() { # up [name] [--sync]
  local name="a" sync=0
  for arg in "$@"; do
    case "$arg" in --sync) sync=1 ;; *) name="$arg" ;; esac
  done
  [[ -x "$KURA" ]] || die "$KURA is missing: run 'kv.sh build'"
  [[ -n "${KV_RUN:-}" ]] || KV_RUN="r$RANDOM"
  local d; d="$(dir_of "$name")"
  [[ ! -e "$d" ]] || die "$d already exists: pick another name or run 'down'"
  mkdir -p "$d/library" "$d/state" "$(evidence)"
  # Tailscale trust off: a throwaway server must never join the user's real tailnet devices.
  printf '[sync]\ntailscale = false\n' >"$d/config.toml"
  local args=(serve --library "$d/library" --state "$d/state" --bind 127.0.0.1:0)
  # A loopback sync bind is never announced on the LAN. Port 0 picks a free port. The long --sync-every keeps the
  # background pull loop from dialing the address a code pairing records for the other side (the default port, 7879).
  ((sync)) && args+=(--sync --sync-bind 127.0.0.1:0 --sync-every 86400)
  KURA_CONFIG="$d/config.toml" KURA_STATE="$d/state" setsid "$KURA" "${args[@]}" \
    >"$d/server.log" 2>&1 </dev/null &
  echo $! >"$d/pid"
  local i line
  for i in $(seq 1 100); do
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
    echo "KV_URL=$url"
    echo "KV_SOCK=$sock"
    echo "KV_SYNC=$syncaddr"
    echo "KV_LIBRARY=$d/library"
    echo "KV_STATE=$d/state"
    echo "KV_CONFIG=$d/config.toml"
  } >"$d/env"
  cat "$d/env"
}

cmd_doctor() { # doctor [name]: read-only; exit 0 only when the instance is worth driving
  need_run
  local d; d="$(dir_of "${1:-a}")" bad=0
  ok() { echo "ok    $*"; }
  no() { echo "FAIL  $*"; bad=1; }
  load "$d"
  ours "$d" && ok "pid $KV_PID is this run's server" || no "pid $KV_PID is gone or not started by this run"
  local port="${KV_URL##*:}"
  [[ "$port" != "$REAL_SYNC_PORT" && "$port" != 7878 ]] && ok "HTTP port $port is not the user's" || no "HTTP port $port is the user's"
  [[ "$KV_URL" == http://127.0.0.1:* ]] && ok "bound to loopback" || no "not loopback: $KV_URL"
  [[ "$(curl -fsS --max-time 3 "$KV_URL/health" 2>&1)" == ok ]] && ok "GET /health answers ok" || no "GET /health failed"
  local owner; owner="$(ss -ltnpH "sport = :$port" 2>/dev/null | grep -o "pid=$KV_PID" | head -1 || true)"
  [[ -n "$owner" ]] && ok "port $port is owned by pid $KV_PID" || no "port $port is not owned by our pid"
  if [[ -n "$KV_SOCK" ]]; then
    [[ "$KV_SOCK" == "$d"/* ]] && ok "control socket is under the scratch folder" || no "control socket outside scratch: $KV_SOCK"
    local dev; dev="$(curl -fsS --max-time 3 --unix-socket "$KV_SOCK" http://localhost/sync/device 2>&1 || true)"
    jq -e '.fingerprint' >/dev/null 2>&1 <<<"$dev" \
      && ok "control socket answers: $(jq -r '"\(.name) \(.short) sync port \(.port) tailscale.enabled=\(.tailscale.enabled)"' <<<"$dev")" \
      || no "control socket does not answer: $dev"
    [[ "$(jq -r '.tailscale.enabled' <<<"$dev" 2>/dev/null)" == false ]] && ok "Tailscale trust is off" || no "Tailscale trust is on or unknown"
    [[ "$KV_SYNC" != *":$REAL_SYNC_PORT" ]] && ok "sync address $KV_SYNC is not the user's" || no "sync address is the user's port"
  fi
  [[ "$KV_CONFIG" == "$d"/* && "$KV_LIBRARY" == "$d"/* ]] && ok "library, state and config are under $d" || no "paths escape the scratch folder"
  if [[ "$KURA" -ot "$(fd -e rs -t f . "$REPO/src" "$REPO/kura-core/src" "$REPO/kura-server/src" -X ls -t 2>/dev/null | head -1)" ]]; then
    no "binary is older than the newest source: run 'kv.sh build'"
  else ok "binary is newer than the sources ($("$KURA" --version))"; fi
  KURA_CONFIG="$KV_CONFIG" KURA_STATE="$KV_STATE" "$KURA" --library "$KV_LIBRARY" doctor >/dev/null 2>&1 \
    && ok "library and files agree (kura doctor)" || no "kura doctor reports a problem"
  exit "$bad"
}

cmd_cli() { # cli <name> <kura args...>: run the kura CLI against one instance
  need_run; local name="$1"; shift
  local d; d="$(dir_of "$name")"; load "$d"
  KURA_CONFIG="$KV_CONFIG" KURA_STATE="$KV_STATE" exec "$KURA" --library "$KV_LIBRARY" "$@"
}

cmd_ctl() { # ctl <name> <METHOD> <path> [json body]: call the control socket
  need_run; local name="$1" method="$2" path="$3" body="${4:-}"
  local d; d="$(dir_of "$name")"; load "$d"
  [[ -n "$KV_SOCK" ]] || die "instance $name was started without --sync"
  local args=(-sS --max-time 40 --unix-socket "$KV_SOCK" -X "$method" "http://localhost$path")
  [[ -n "$body" ]] && args+=(-H 'content-type: application/json' -d "$body")
  curl "${args[@]}"; echo
}

cmd_png() { # png <path> <seed>: write a small valid PNG whose bytes (so hash) depend on the seed
  local path="$1" seed="${2:?seed}"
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

cmd_tui() { # tui <name>: run `kura tui` on an instance's library in a new Rex tab, in its own network namespace
  need_run; local name="${1:-a}" d block; d="$(dir_of "$name")"; load "$d"
  # The TUI always starts sync on 0.0.0.0:7879 (the user's real port) and, with the config's default, may use
  # Tailscale. An unshared network namespace has only its own loopback, so it can reach neither.
  block="$(rex run --focus=false --shell=none -- unshare -Un --map-user="$(id -u)" --map-group="$(id -g)" \
    sh -c "ip link set lo up; exec env KURA_CONFIG='$KV_CONFIG' KURA_STATE='$KV_STATE' '$KURA' --library '$KV_LIBRARY' tui")"
  echo "$block" > "$d/tui-block"
  echo "TUI up in Rex $block. Keys: kv.sh keys $name <key>...   Screen: kv.sh screen $name"
}

cmd_keys() { # keys <name> <key>...: press keys in an instance's TUI (rex send-key names: down, enter, esc, ctrl+c, /, q)
  need_run; local name="${1:-a}" d; d="$(dir_of "$name")"; shift
  rex send-key -b "$(<"$d/tui-block")" "$@"
}

cmd_type() { # type <name> <text>: type text into an instance's TUI
  need_run; local name="${1:-a}" d; d="$(dir_of "$name")"; shift
  rex send -b "$(<"$d/tui-block")" "$*"
}

cmd_screen() { # screen <name>: print an instance's TUI screen
  need_run; local name="${1:-a}" d; d="$(dir_of "$name")"
  rex capture -b "$(<"$d/tui-block")" --trim
}

cmd_down() { # down: stop every instance of this run, remove scratch, keep evidence
  need_run
  local d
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
  case "$(scratch)" in /tmp/kv-?*) rm -rf "$(scratch)" ;; *) die "refusing to remove $(scratch)" ;; esac
  echo "removed $(scratch); evidence kept in $(evidence)"
}

case "${1:-}" in
  build) cmd_build ;;
  up) shift; cmd_up "$@" ;;
  doctor) shift; cmd_doctor "$@" ;;
  cli) shift; cmd_cli "$@" ;;
  ctl) shift; cmd_ctl "$@" ;;
  tui) shift; cmd_tui "$@" ;;
  keys) shift; cmd_keys "$@" ;;
  type) shift; cmd_type "$@" ;;
  screen) shift; cmd_screen "$@" ;;
  png) shift; cmd_png "$@" ;;
  down) cmd_down ;;
  *) sed -n '2,4p' "$0"; echo "usage: kv.sh build | up [name] [--sync] | doctor [name] | cli <name> <kura args> | ctl <name> <METHOD> <path> [json] | tui <name> | keys <name> <key>... | type <name> <text> | screen <name> | png <path> <seed> | down"; exit 2 ;;
esac
