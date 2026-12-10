---
name: verify-kura
description: Drive the real Kura app (the `kura` CLI, the HTTP API and its change feed, device sync between two instances, and the terminal UI) in isolated throwaway instances on this machine, macOS or Linux, and capture proof. Use when you need to show a Kura change works in the real binary rather than in unit tests, or to check sync, search, the API or the TUI. The SwiftUI Mac app is not driven.
---

# Verify Kura

`kv.sh` (in this folder, prints its usage with no arguments) builds the debug binary, starts throwaway instances under `/tmp/kv-<run>/`, checks their isolation, drives them, and tears them down. Pick the recipe for the feature you are proving:

| Feature | File |
| --- | --- |
| Add, list, tag, rename from the CLI | `features/add-and-list.md` |
| Search (HTTP and TUI) | `features/search.md` |
| HTTP API and its change feed | `features/http-api.md` |
| Sync between two devices | `features/sync.md` |
| Terminal UI | `features/tui.md` |
| Mac app's bundled server (signing, linked libraries, startup) | `$KV bundle`, then `$KV doctor app` |

## Never touch the user's real Kura

The user's own Kura runs on this machine: the Mac app's `kura serve --sync` (sync on port 7879), sometimes a `kura tui` in another tab, and their library in `~/Pictures/kura`, `~/.config/kura`, and `~/Library/{Application Support,Preferences,Caches}/com.kura` (macOS) or `~/.local/{share,state}/kura` (Linux).

- Run the CLI only as `$KV cli <name> ...`. A bare `kura` command, or `~/.cargo/bin/kura`, reads and writes the real library.
- Drive and stop only what this run started. Never `pkill -f` or `pgrep -f` a pattern: it matches your own shell and the user's processes.

## Launch and drive

```sh
KV=.claude/skills/verify-kura/kv.sh
$KV build
$KV up a --sync          # prints KV_RUN=r1234 first: export it, every later call needs it
export KV_RUN=r1234
$KV doctor a             # require exit 0 before driving, and again whenever a result looks off
```

For HTTP, `source /tmp/kv-$KV_RUN/<name>/env` and `curl "$KV_URL/..."`, with `jq` rather than eyeballing JSON. Test images come from `$KV png`, never from `~/Pictures`.

## Evidence

Save evidence under `/tmp/kura-verify/$KV_RUN/<feature>/`. `down` keeps it.

- Save each command with its output and exit code, e.g. `{ echo '$ kura list'; $KV cli a list; echo "exit=$?"; } | tee -a "$E/transcript.txt"`.
- For an effect, add a second, read-only view of the stored result: the same data over HTTP, the file in `$KV_LIBRARY/pictures`, or `kura sync status`.
- Never use test-only endpoints or write the database directly. Don't call `POST /imports`: it fetches from the network.
- A recipe that cannot reach its precondition is reported as failed, with the command tried and the unmet precondition. Never weaken it to pass, and never report an entry point as verified through a different one.

## Cleanup

Run `$KV down` after every attempt, including failed ones. It exits 1, naming what is left, if any process of the run survives.

## Not covered

- The SwiftUI Mac app's UI and Apple Vision text reading (`mac/`). Its unit tests are `just mac-test`; `$KV bundle` covers its bundled server.
- `kura pick`, and Enter in the TUI's list: they copy to the user's real clipboard.
- Tailscale trust: see `features/sync.md`.
