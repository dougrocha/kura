# Terminal UI

Preconditions: `$KV up t`, `$KV doctor t` exits 0, `E=/tmp/kura-verify/$KV_RUN/tui; mkdir -p $E`, and two images added with `$KV png $E/one.png one; $KV png $E/two.png two; $KV cli t add $E/one.png -n alpha -t cat; $KV cli t add $E/two.png -n beta -t dog`.

- **Launch.** `$KV tui t`.
- **Render.** `until $KV screen t | rg -q 'Images'; do sleep 1; done`, then `$KV screen t | cut -c1-40` shows the title `Images  [/] search  [r]...`, one row per image, newest first, with `>` on the first, and the footer.
- **Move.** `$KV keys t down`. The `>` moves to the second row.
- **Search.** `$KV keys t /`, then `$KV type t cat`. The title reads `Images 1/2  /cat  [Esc] clear` and only matching images stay. `$KV keys t esc` clears it.
- **Proof.** `$KV screen t > $E/<step>.txt` after each step, with the keys you sent.
