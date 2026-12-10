# Terminal UI

Preconditions: `$KV up t`, two or three images added as in [add-and-list.md](./add-and-list.md), `$KV doctor t` exits 0, `E=/tmp/kura-verify/$KV_RUN/tui; mkdir -p $E`.

- **Launch.** `$KV tui t`.
- **Render.** `until $KV screen t | rg -q 'Images'; do sleep 1; done`, then `$KV screen t | cut -c1-40` shows the title `Images  [/] search  [r]...`, one row per image, newest first, with `>` on the first, and the footer. Cut off the preview pane: it is image glyphs.
- **Move.** `$KV keys t down`. The `>` moves to the second row.
- **Search.** `$KV keys t /`, then `$KV type t cat`. The title reads `Images 1/2  /cat  [Esc] clear` and only matching images stay. `$KV keys t esc` clears it.
- **Quit.** `$KV keys t q`, or `$KV down`.
- **Proof.** `$KV screen t > $E/<step>.txt` after each step, with the keys you sent.

`$KV type` only after `/`: on the list, letters are commands (`o` opens the image on the user's screen).

A footer `can't reach <device>` on an instance with paired devices is correct, not a failure.
