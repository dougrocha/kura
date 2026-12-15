# Terminal UI

The `tui::tests` in `src/tui.rs` render the real view to a `TestBackend` over a throwaway library with two images and send keys through the app's own handler. They check the title, the rows newest first, the `>` marker and its move, the footer, the search title `Images 1/2  /cat  [Esc] clear`, the filtered rows and the clear. Run them and keep the output as proof:

```sh
E=/tmp/kura-verify/$KV_RUN/tui; mkdir -p $E
cargo nextest run --workspace tui:: 2>&1 | tee $E/transcript.txt
```

What no test can check is that the real terminal launches. Preconditions: `$KV up t`, `$KV doctor t` exits 0, and two images added with `$KV png $E/one.png one; $KV png $E/two.png two; $KV cli t add $E/one.png -n alpha -t cat; $KV cli t add $E/two.png -n beta -t dog`.

- **Launch.** `$KV tui t`, then `until $KV screen t | rg -q 'Images'; do sleep 1; done`.
- **Keys.** `$KV keys t down`, then `$KV keys t /` and `$KV type t cat` reach the app, and `$KV keys t esc` clears. Judge the screen by the tests above, not by prose.
- **Proof.** `$KV screen t > $E/<step>.txt` after each step, with the keys you sent.
