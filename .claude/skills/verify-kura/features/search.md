# Search

Two tests drive the real code and check every claim exactly. Run them and keep their output as the proof:

- `kura-server/tests/api.rs` `search_answers_name_tag_miss_and_caption_in_the_shape_the_verify_kura_recipe_expects` checks the `/search` reply shape `{seq, hits:[{hash}], images, unread}`, a name prefix, a `#tag`, a miss returning `[]`, and a caption making the miss match with a `"matched":true` snippet segment while `unread` drops by one.
- `tests/cli_caption.rs` drives the `kura` binary and checks that `kura caption` prints `Updated the caption of alpha`.

```sh
E=/tmp/kura-verify/$KV_RUN/search; mkdir -p $E
cargo nextest run -p kura-server --test api search_answers 2>&1 | tee $E/http.txt
cargo nextest run --test cli_caption 2>&1 | tee $E/cli.txt
```

The TUI's search title and filter are checked by `tui::tests::searching_titles_the_list_with_the_match_count_keeps_only_matches_and_esc_clears_it`; see [tui.md](./tui.md).
