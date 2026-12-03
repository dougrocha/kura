# Terminal UI

`kura tui` browses the library: an image list on the left, a preview and the selected image's tags on the right, and a footer with sync and unread status. Keys: `j`/`k` move, `/` searches, `Enter` copies, `o` opens, `t` adds a tag, `u` removes one, `r` renames, `q` quits.

## Sub-features

- `tui-render` the list shows every image, newest first, with the selected one marked `>`, and the Tags pane shows its tags.
- `tui-search` `/`, a query and Enter filter the list and the title shows `Images N/M  /query`.
- `tui-tag` `t` opens an `Add tag` box, Enter adds it.
- `tui-sync-footer` the footer shows sync status (`sync is off: ...`, `can't reach <device>`, `synced with <device>`).

## How to get to it (user POV)

- Run `kura tui` in a terminal. `kura pick` is the one-shot picker, which never syncs.

## Driving it with Rex

The TUI runs in a new Rex tab, the multiplexer the user works in, so the check matches what they see. Rex's CLI types into the tab and reads its screen.

Preconditions: `$KV up t` has run, the library holds two or three images (see [add-and-list.md](./add-and-list.md)), `$KV doctor t` exits 0, `E=/tmp/kura-verify/$KV_RUN/tui; mkdir -p $E`.

- **Launch.** `$KV tui t`. It opens a Rex tab without taking focus, runs `kura tui --sync-bind 127.0.0.1:0` there, so sync listens on a free loopback port, never the user's 7879, and isn't announced on the LAN, and keeps the tab's block id in `/tmp/kv-<run>/t/tui-block`.
- **Render.** `until $KV screen t | rg -q 'Images'; do sleep 1; done`, then `$KV screen t | cut -c1-36` shows the title `Images  [/] search  [r] rename`, one row per image with `>` on the newest, and the footer.
- **Move.** `$KV keys t down`. The `>` moves to the second row.
- **Search.** `$KV keys t /`, then `$KV type t cat`. The title reads `Images 1/2  /cat` and only matching images stay. Verified in run `rtui60586`, with the evidence in `/tmp/kura-verify/rtui60586/tui/`.
- **Quit.** `$KV keys t esc q`. `$KV down` also closes the tab.
- **Proof.** Save `$KV screen t > $E/<step>.txt` after each step, with the keys you sent. The preview pane is image glyphs. Cut it off (`cut -c1-36`) when you read.

## Gotchas

- Without `--sync-bind`, `kura tui` listens on `0.0.0.0:7879` and announces itself on the LAN. `$KV tui` always passes `--sync-bind 127.0.0.1:0`. Never start a test TUI without it.
- Key names are Rex's (`rex send-key --help`): `down`, `enter`, `esc`, `ctrl+c`. Type text with `$KV type`, not one key at a time.
- Drive only the block in `tui-block`. Never send keys to a block you didn't open, because the user's own tabs live in the same Rex session.
- An earlier version drove the TUI in tmux, where the first keypress froze the screen. That was tmux, not Kura. Rex doesn't do it.
- In the TUI, a lone `Escape` right before another key is read as Alt+key. Wait a second between them.
- `/` opens an input with the previous query still in it. Start a fresh `$KV tui` for each independent search.
- Footer messages depend on the state folder. A state that has paired devices (an instance used for sync) may show `can't reach <device>`, which is correct and not a failure.
