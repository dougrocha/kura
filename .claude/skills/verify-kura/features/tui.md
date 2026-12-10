# Terminal UI

`kura tui` shows the image list, a preview, the selected image's tags and a footer with sync and unread status. Keys are in `src/tui.rs` (`handle_event`). It runs in a new Rex tab, the multiplexer the user works in, so the check matches what they see.

Preconditions: `$KV up t` (not `--sync`), two or three images added as in [add-and-list.md](./add-and-list.md), `$KV doctor t` exits 0, `E=/tmp/kura-verify/$KV_RUN/tui; mkdir -p $E`.

- **Launch.** `$KV tui t`.
- **Render.** `until $KV screen t | rg -q 'Images'; do sleep 1; done`, then `$KV screen t | cut -c1-40` shows the title `Images  [/] search  [r]...`, one row per image, newest first, with `>` on the first, and the footer. Cut off the preview pane: it is image glyphs.
- **Move.** `$KV keys t down`. The `>` moves to the second row.
- **Search.** `$KV keys t /`, then `$KV type t cat`. The title reads `Images 1/2  /cat  [Esc] clear` and only matching images stay. `$KV keys t esc` clears it.
- **Quit.** `$KV keys t q`, or `$KV down`.
- **Proof.** `$KV screen t > $E/<step>.txt` after each step, with the keys you sent.

Don't press Enter on the list or `o`: Enter copies the image to the user's real clipboard, and `o` opens it on their screen. Enter inside the search box only closes the box.

Footer messages depend on the state folder. An instance with paired devices may show `can't reach <device>`, which is correct and not a failure.
