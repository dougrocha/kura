# Kura verification map

This directory is the maintained source for verifying the user-facing behavior of Kura on Linux. Read the index, then use the matching feature file as the recipe. Launch, doctor, evidence and cleanup rules are in `../SKILL.md`.

## Baseline preconditions

- Build once: `.claude/skills/verify-kura/kv.sh build`.
- `KV=.claude/skills/verify-kura/kv.sh`, and `export KV_RUN=<id>` printed by the first `$KV up`.
- Every instance comes from `$KV up`, which uses a throwaway library, state folder and config under `/tmp/kv-$KV_RUN/<name>/`, with Tailscale trust off. Run `$KV doctor <name>` and require exit 0.
- Start from an empty library. Test images come from `$KV png <path> <seed>`, never from `~/Pictures`.
- Never drive an instance this run did not start, and never touch port 7879 or the user's Kura folders.

## Driving conventions

- Run the CLI as `$KV cli <name> <args>`. A bare `kura` command reads the user's real library.
- Read the HTTP API with `curl` against `$KV_URL` (`source /tmp/kv-$KV_RUN/<name>/env`). Prefer `jq` over eyeballing JSON.
- Sync recipes need `up <name> --sync`. Sync pulls are explicit (`kura sync pull <address>`), so a recipe never waits for a background loop.
- Quote the pairing code: it has a space (`"665 993"`).
- Save evidence under `/tmp/kura-verify/$KV_RUN/<feature-id>/` and finish with `$KV down`.

## Proof and skip reporting

- Capture the action and the resulting state, from the user path: command, output, exit code, plus a second read-only view of the stored result.
- Report an unreachable path with the attempted command and the unmet precondition.
- Do not report a skipped entry point as verified through a different path. Tailscale sync and the Mac app are not verified here.

## Features

- [Add and list images](./add-and-list.md) covers `kura add`, `list`, `tags`, `tag`, `rename`, `remove` and duplicate detection.
- [Search](./search.md) covers `GET /search`, tag filters, `#tag` and the TUI search box.
- [HTTP API and change feed](./http-api.md) covers upload, list, rename, tag, delete, errors and `GET /events`.
- [Sync between two devices](./sync.md) covers code pairing, pulls both ways, convergence and the device list.
- [Terminal UI](./tui.md) covers launching `kura tui`, what it shows and its keys, with a known input problem.
