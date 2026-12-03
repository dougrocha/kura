---
name: verify-kura
description: Drive the real Kura app (the `kura` CLI, the `kura-server` HTTP API with its change feed, device sync between two instances, and the terminal UI) in isolated throwaway instances and capture proof. Use when you need to show a Kura change works in the real binary rather than in unit tests, or to check sync, search, the API or the TUI on this Linux box. The SwiftUI Mac app is noted, not driven.
---

# Verify Kura

Kura is a meme library. A user touches it through the `kura` CLI, a terminal UI (`kura tui`), an HTTP API (`kura serve`, which the SwiftUI Mac app also uses) and sync between their devices. This skill launches isolated instances of the real debug binary, drives them the way a user would, and keeps evidence. Read the feature map in `features/README.md`, then the file for the feature you are proving.

## Never touch the user's real Kura

The user runs their real Kura on this machine, usually on port 7879, with their real library. Treat all of these as off limits: port 7879, `~/Pictures/kura`, `~/.local/share/kura`, `~/.local/state/kura`, `~/.config/kura`, `~/.cache/kura`, and any process you did not start (including a `kura tui` in another terminal tab).

- Every command takes `--library <tmp>`, `--state <tmp>` and `KURA_CONFIG=<tmp>/config.toml`. `kv.sh` does this for you, and `kv.sh cli` is the only way this skill runs the CLI. A bare `kura list` reads the real library.
- `~/.cargo/bin/kura` is an installed release build. Use `target/debug/kura` (what `kv.sh` runs), so you test this checkout.
- Every instance gets `sync.tailscale = false`. Without it a throwaway server on this machine could pull from, or be pulled by, the user's real devices over Tailscale.
- Sync binds `127.0.0.1:0`, so it is never announced on the LAN and never takes 7879. `kura tui` cannot be told that: it always binds `0.0.0.0:7879` and announces itself, so `kv.sh tui` runs it in its own network namespace.
- Kill only the PIDs your run started (`kv.sh down` does this and checks each pid's command line). Never `pkill -f` or `pgrep -f` a pattern: it matches your own shell and the user's processes.

## Launch

Build once (the checkout needs `dev.db` in the repo root for sqlx):

```sh
.claude/skills/verify-kura/kv.sh build        # DATABASE_URL=sqlite://$PWD/dev.db cargo build -p kura -p kura-server
```

Start instances. Each call prints the instance's env (`KV_URL`, `KV_SOCK`, `KV_SYNC`, ...) and writes it to `/tmp/kv-<run>/<name>/env`. The first `up` invents the run id and prints `KV_RUN=...`. Export it, because every later call needs it:

```sh
KV=.claude/skills/verify-kura/kv.sh
$KV up a --sync          # prints KV_RUN=r1234; then: export KV_RUN=r1234
export KV_RUN=r1234
$KV up b --sync          # a second device
$KV up t                 # a plain instance (HTTP only), for the API or the TUI
```

Ready means the server printed `kura-server ready {"url":...,"sync":{"control":<socket>}}`, which `up` waits for (20 s). An empty library, its migrations and the device key are created on first start, so nothing needs seeding by hand. `up --sync` also reads `kura-server: sync on <addr>` from the log, which is the instance's sync address (`KV_SYNC`). Names are free-form short words (`a`, `b`, `t`). Everything lives under `/tmp/kv-<run>/<name>/` (short on purpose: the control socket is a Unix socket, and its path limit is about 100 characters).

Test images: `$KV png <path> <seed>` writes a small valid PNG whose bytes, and so whose hash, depend on the seed.

## Doctor

Run before driving, and whenever a result looks off. Read-only, exit 0 only when the instance is worth driving:

```sh
$KV doctor a
```

It checks: the pid is the server this run started, the HTTP port is not the user's, the bind is loopback, `/health` answers `ok`, our pid owns the port, the control socket is under scratch and answers `GET /sync/device`, Tailscale trust is off, the sync address is not 7879, all paths are under the scratch folder, the binary is newer than the sources, and `kura doctor` finds the library and files agreeing.

## Drive

- CLI: `$KV cli <name> <kura args>`, for example `$KV cli a add pic.png -n alpha -t cat`, `$KV cli a list`, `$KV cli a sync pull <addr>`.
- HTTP: `curl -s "$KV_URL/images"` after `source /tmp/kv-$KV_RUN/<name>/env`. Routes: `/health`, `/images`, `/images/{id}`, `/search?q=`, `/tags`, `/events` (see `kura-server/src/routes.rs`).
- Control socket: `$KV ctl <name> <METHOD> <path> [json]`, for example `$KV ctl a POST /sync/pairing`. Routes are in `kura-server/src/control.rs`.
- TUI: `$KV tui <name>` opens it in a new Rex tab without taking focus. Then `$KV keys <name> down`, `$KV type <name> cat` and `$KV screen <name>`. See features/tui.md.

The per-feature recipes, with real commands and expected output, are in `features/`:

| Feature | File |
| --- | --- |
| Add, list, tag, rename from the CLI | `features/add-and-list.md` |
| Search (HTTP and TUI) | `features/search.md` |
| HTTP API and its change feed | `features/http-api.md` |
| Sync between two devices | `features/sync.md` |
| Terminal UI | `features/tui.md` |

The SwiftUI Mac app (`mac/`) only runs on the user's Mac. It starts its own `kura-server` from the app bundle. Its unit tests run there with `just mac-test`, which builds `kura-server` and runs `swift test --package-path mac`. This skill does not drive it. From this Linux box, reach a Mac command through whatever Rex helper the session has (a small script that runs a shell command on the user's Mac through the `rex` CLI and returns its output), and report anything you could not run as unverified.

## Evidence

Evidence goes to `/tmp/kura-verify/<run>/<feature-id>/` (same `KV_RUN`). `kv.sh up` creates `/tmp/kura-verify/<run>/`. It lives outside the scratch folder on purpose: `down` deletes `/tmp/kv-<run>/` and never touches it.

A proof is the action and the resulting state, from the real user path:

- Save each command with its output and exit code, for example `{ echo '$ kura list'; $KV cli a list; echo "exit=$?"; } | tee -a "$E/transcript.txt"`.
- For an effect, add a second, read-only view of the stored result: the same data over HTTP (`curl "$KV_URL/images"`), the library's file on disk (`ls "$KV_LIBRARY"/pictures`), or `kura sync status`.
- For sync, show both sides before, after the pull, and equal at the end.
- For the TUI, save `$KV screen <name>` output (text) after each step, not only the last screen.
- Do not use test-only endpoints or write the database directly. Mocks are not needed: nothing here talks to an outside service, except `kura add <url>` and `POST /imports`, which fetch from the network (use file paths instead).
- A recipe that cannot reach its precondition is reported as failed with the reason. Never weaken it to pass.

## Cleanup

```sh
$KV down      # stops this run's servers, closes its Rex TUI tabs, removes /tmp/kv-<run>/, keeps /tmp/kura-verify/<run>/
```

Run it after every attempt, including failed ones, so no instance or port is stranded. Afterwards confirm: the evidence folder still exists (`eza -la /tmp/kura-verify/$KV_RUN`), `/tmp/kv-$KV_RUN` is gone, and `ss -ltnp` shows no listener owned by a pid from your run. `down` leaves a pid alone, with a message, if its command line is not this run's server.

## Helpers

`kv.sh` is the only helper (executable, in this folder). `kv.sh` with no arguments prints its usage.

| Command | Does |
| --- | --- |
| `build` | `cargo build -p kura -p kura-server` with the right `DATABASE_URL` |
| `up [name] [--sync]` | start an isolated instance; print URL, socket, sync address |
| `doctor [name]` | read-only health and isolation check, exit 0 only when OK |
| `cli <name> <args>` | run `kura` against that instance's library, state and config |
| `ctl <name> <METHOD> <path> [json]` | call that instance's sync control socket |
| `tui <name>` | `kura tui` in a new Rex tab, in an isolated network namespace |
| `keys <name> <key>...` / `type <name> <text>` / `screen <name>` | press keys in, type into, or read that TUI |
| `png <path> <seed>` | write a unique test PNG |
| `down` | stop what this run started, remove scratch, keep evidence |

## What this skill does not cover

- Tailscale trust (two devices of one user on one tailnet, no code). Two instances on this machine are one tailnet node, so it cannot be shown here, and the throwaway config turns it off on purpose. Code pairing can be shown.
- The Mac app: its UI, its bundled server, Apple Vision text reading, and `just mac-test` all need the user's Mac.
- `kura pick` (copies to the clipboard through `wl-copy` and needs a Wayland session).
