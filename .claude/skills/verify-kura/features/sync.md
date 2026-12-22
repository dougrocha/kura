# Sync

Two of the user's devices pair once, and from then on hold the same pictures, names and tags.

## Sub-features

- `pair`: one device shows a link or QR code, the other opens it.
- `refuse`: a device that isn't paired gets nothing.
- `live`: an edit reaches the other device by itself.
- `apart`: edits made on both while one is off are both kept.

## How to get to it (user POV)

- `kura sync pair` on one device, `kura sync pair '<link>'` on the other, then `kura sync pull`, or `kura serve --sync` on both.
- Settings, Devices in the apps.

## Driving it with kura.py

Preconditions: none. Both instances run on this PC.

- **All of it.** `python .claude/skills/verify-kura/kura.py prove sync`. It compares both libraries and their files.
- **By hand.** `up a b`, `pair a b`, then edit one and list the other.
- **In the Windows app.** `python .claude/skills/verify-kura/kura.py app devices`.
- **The merge rules.** `just spec` after changing `session.rs` or `doc.rs`: see SKILL.md.

## Gotchas

- `kura sync pair` without a link never returns by itself: it shows the link until it is stopped. The script refuses it through `cli`; use `pair`.
- The link stops working when the command that shows it stops.
- Two instances on one PC can't show Tailscale, finding devices nearby, or a firewall. Say so.
- Running servers pull from each other after every edit, so a `sync pull` by hand may find nothing new. To test a pull, edit while one is stopped.
