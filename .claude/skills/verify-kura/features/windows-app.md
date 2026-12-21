# Windows app

The app shows the library in a window, copies and drags pictures into other apps, and offers Quick Pick from anywhere.

## Sub-features

One script each in `windows/tests/ui`, named after what it plays: adding (`add-*`), copying (`copy*`), searching (`library-search`), editing (`edit-*`), text in pictures (`captions*`), GIFs (`gif*`), Quick Pick (`quickpick*`), settings (`settings*`), devices (`devices*`), working without a server (`offline`).

## How to get to it (user POV)

- Kura in the Start menu, its tray icon, or the Quick Pick shortcut.

## Driving it with kura.py

Preconditions: Windows, Odin, a veil checkout beside kura, and the Vulkan validation layer. The runner says which is missing.

- **All of it.** `python .claude/skills/verify-kura/kura.py prove windows-app`.
- **One script.** `python .claude/skills/verify-kura/kura.py app copy`.
- **Something new.** Write a script in `windows/tests/ui`; its README explains the steps. Run it with `app NAME`, and keep it: it is the check for that behaviour.

## Gotchas

- The app is driven off-screen, with a fake clipboard and a fixed clock. The real clipboard, dragging into another app, the tray and the global shortcut need a person.
- The scripts measure frame times, so other work on the PC can fail them. The runner tries those again alone. Don't run two of these at once.
- The app is built with the veil commit named in `windows/build.odin`, not with your veil checkout. Set `KURA_VEIL` to use yours.
- `kura.py` builds the server from the checkout it is in, also in a git worktree, and puts it at the main checkout's `target/debug/kura.exe`, the only server the runner starts. Run by itself, the runner uses whatever is there, which can come from another branch. Don't run this feature from two checkouts at once.
