---
name: verify-kura
description: Drive the real Kura (the kura command line, search, the HTTP API and change feed, sync between two instances, the terminal UI and the Windows app) in throwaway instances, and keep proof. Use to show that a Kura change works in the real program rather than only in tests, to reproduce a bug, or to take before and after pictures of the Windows app for a pull request. Works on Windows, macOS and Linux; the Mac and iPhone apps are not driven.
---

# Verify Kura

Run everything from the repo root through one script, `python .claude/skills/verify-kura/kura.py`. Without arguments it lists its commands.

```sh
python .claude/skills/verify-kura/kura.py doctor            # is this PC ready, and is a started run healthy?
python .claude/skills/verify-kura/kura.py prove sync        # build, drive the feature, check it, clean up
python .claude/skills/verify-kura/kura.py prove all         # every feature this system can run
```

Pick the feature from [features/README.md](features/README.md). `prove` exits 0 only when every check held. Read its `FAIL` lines: each says what should have been true and what it got.

`prove` shows that the app works; it doesn't replace the tests. `just check` runs those, and decides whether a change is ready (AGENTS.md). On Windows it also plays every script that `prove windows-app` plays, so after a `just check` that printed `ready`, don't run that feature again.

After changing `kura-core/src/sync/session.rs` or `kura-core/src/sync/doc.rs`, also run `just spec`. If the change alters how sync works, update `kura-core/spec/CopySync.tla` to match. It needs `mise`: `mise: command not found` means that nothing was checked, although the lines after it say FAIL.

## Drive it by hand

For a change that no feature covers:

```sh
python .claude/skills/verify-kura/kura.py up a b                       # two instances with sync on
python .claude/skills/verify-kura/kura.py png target/one.png 1         # a picture to add; each seed gives another one
python .claude/skills/verify-kura/kura.py cli a add target/one.png -n alpha -t cat
python .claude/skills/verify-kura/kura.py http a GET '/search?q=alph'
python .claude/skills/verify-kura/kura.py pair a b
python .claude/skills/verify-kura/kura.py doctor                       # when anything looks off
python .claude/skills/verify-kura/kura.py down                         # always, also after a failure
```

`up` is done when it prints the addresses: the server has answered by then. In Git Bash, put `MSYS_NO_PATHCONV=1` before an `http` command, or it turns `/search` into a Windows path.

Save what you drive by hand, commands and output, in `target/verify/`. Show the action and a second look at the result: after an upload, `cli a list` or the file in the instance's library.

## Never touch the user's own Kura

It runs on this machine at ports 7878 and 7879, with the user's real library.

- Run `kura` only through this script. A bare `kura` opens the real library.
- Stop only what the script started, with `down`. Never stop a process by its name: the user's has the same one.
- The script refuses what reaches outside its instances: `kura pick` and Enter on the terminal UI's list (the user's clipboard), `add <url>` (the internet), and the user's ports. Don't work around it.

## Evidence

`prove` keeps a transcript, the server logs and the terminal screens in `target/verify/<run>/<time>/<feature>/`. `down` never removes them.

## Pictures for a pull request

Pictures are never a test and never committed. Take them only when a pull request needs a before and after for a visible change; otherwise skip them.

1. Before editing, or with the change stashed: `python .claude/skills/verify-kura/kura.py pictures before`
2. With the change: `python .claude/skills/verify-kura/kura.py pictures after`. It lists what changed and writes each side by side into `windows/build/shots/changed`.
3. Look at every picture in `changed`, and tell the user which screens you looked at and what you saw.
4. The agent that opens the pull request attaches the ones that show the change: `gh pr create ... --attach 'windows/build/shots/changed/NAME.png#Before and after: settings page'`, or `gh pr comment NUMBER --attach ...` on an open one. If nothing visible changed, write `No visible change: <reason>` instead.

Push or open a pull request only when the user asked for it. It works on Windows only.

## Not covered

The Mac and iPhone apps, reading text out of pictures on them, Tailscale, finding devices on the network, and adding a link from the internet.
