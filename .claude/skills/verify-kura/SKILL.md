---
name: verify-kura
description: Drive the real Kura app (the `kura` CLI, the HTTP API and its change feed, device sync between two instances, and the terminal UI) in isolated throwaway instances on this machine, macOS or Linux, and capture proof. Use when you need to show a Kura change works in the real binary rather than in unit tests, or to check sync, search, the API or the TUI. On Windows it also takes before and after pictures of the app. The Mac and iPhone apps are not driven.
---

# Verify Kura

`.claude/skills/verify-kura/kv.sh` with no arguments prints its usage.

- **A feature with tests** (add-and-list, search, http-api, sync, tui): `kv.sh prove <feature>`.
- **Anything else:** `kv.sh up`, export the `KV_RUN` it prints, then `kv.sh doctor` until it exits 0. Drive it with `cli`, `ctl`, `tui`, or `curl` on the `KV_URL` in `/tmp/kv-$KV_RUN/<name>/env`. Run `kv.sh down` after every attempt, including failed ones.
- **The Mac app's bundled server:** `kv.sh bundle`, then `kv.sh doctor app`.

## Never touch the user's real Kura

It runs on this machine, on port 7879, with its own library.

- Run the CLI only through `kv.sh cli`. A bare `kura` reads and writes the real library.
- Stop only what this run started. Never `pkill -f` or `pgrep -f` a pattern: it matches your own shell and the user's processes.
- Never write the database directly, and never call `POST /imports`: it fetches from the network.

## Evidence

- Save each command you drive by hand, with its output and exit code, under `/tmp/kura-verify/$KV_RUN/<feature>/`.
- For an effect, add a second, read-only view of the stored result, such as the same data over HTTP or the file in `$KV_LIBRARY/pictures`.
- If you can't reach a precondition, report a failure with the command you tried. Never report one entry point as verified through another.

Not covered: the SwiftUI apps, `/config`, and Tailscale trust, because two instances on one machine are one tailnet node.

## The Windows app

`kv.sh` needs macOS or Linux. On Windows, from `windows`, in Git Bash:

- Server: `cargo build -p kura`, in the main checkout, once and again after any Rust change. Tests and pictures need it. A git worktree uses that server and refuses one built in the worktree, so test Rust changes in the main checkout.
- Tests: `odin run build.odin -file -- check`
- Pictures: `odin run build.odin -file -- verify -- --screens` writes them to `build/screens`. Run it before editing, keep that set with `rm -rf build/before && cp -r build/screens build/before`, then run it again after.
- Compare: `python ../.claude/skills/verify-kura/before_after.py build/before build/screens build/changed` (needs Pillow)

After any visual change, read every picture in `build/changed` and tell the user which screens you looked at and what you saw. No test judges looks.

## In a pull request

The agent that opens the pull request adds the pictures itself. Attach the side-by-side files from `build/changed`, only the ones that show the change:

`gh pr create --title "..." --body-file body.md --attach 'build/changed/NAME.png#Before and after: settings page'`

For an open pull request use `gh pr comment NUMBER --attach ...`. GitHub hosts the files, so nothing is committed. Up to 50 per command. If nothing visible changed, write `No visible change: <reason>` instead. Only push or open a pull request when the user asked for it.
