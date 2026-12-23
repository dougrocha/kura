---
name: verify-kura
description: Drive the real Kura (the kura command line, search, the HTTP API and change feed, sync between two instances, the terminal UI and the Windows app) in throwaway instances, and keep proof. Use to show that a Kura change works in the real program rather than only in tests, to reproduce a bug, or to take before and after pictures of the Windows app for a pull request. Works on Windows, macOS and Linux; the Mac and iPhone apps are not driven.
---

# Verify Kura

One script does it all, from the repo root: `python .claude/skills/verify-kura/kura.py`. Without arguments it lists its commands. `prove FEATURE` builds, drives, checks and cleans up; `prove all` does every feature this system can run. For anything else, `up`, drive by hand, then always `down`.

`prove` shows that the app works. `just check` runs the tests and decides whether a change is ready; on Windows it also plays every script of `prove windows-app`, so don't run that again after it.

## The user's own Kura runs on this machine

- Run `kura` only through the script. A bare `kura` opens the user's real library.
- Stop only what the script started, with `down`. Never stop a process by its name: the user's has the same one.
- The script refuses what reaches outside its instances. Don't work around it.
- Don't prove the Windows app from two checkouts at once: they share one server file.

## What counts as proof

- After an action, look a second time from another side: after an upload, `cli a list`.
- When a feature changes on purpose, change its check in `kura.py` in the same commit, and see the check fail on the old behaviour. A new feature gets a check there.
- `prove` names what it didn't drive. Report that as not verified. Nothing here covers the Mac and iPhone apps, Tailscale, finding devices nearby, links from the internet, or the real clipboard, tray and global shortcut.

## Pictures

Only when a pull request needs a before and after for a visible change. Never commit them.

1. On the unchanged code: `pictures before`. With the change: `pictures after`, which writes what differs to `windows/build/shots/changed`.
2. Look at every picture there and tell the user what you saw.
3. Attach the ones that show the change: `gh pr create ... --attach 'windows/build/shots/changed/NAME.png#Before and after: settings page'`.
