# Search

A user finds images by name, tag or the text written inside an image, with a ranked list. `GET /search` and the TUI use the same engine (`kura-core/src/search.rs`, rules in `docs/search.md`). The CLI has no search command.

## Sub-features

- `search-name` a fuzzy name match returns the image.
- `search-tag` `#word` keeps images whose tag starts with `word`.
- `search-miss` a query with no match returns no hits.
- `search-caption` a manual caption makes the image findable by its text.
- `search-tui` the TUI's `/` box filters the list.

## How to get to it (user POV)

- `GET /search?q=<query>` on a running server.
- Press `/` in `kura tui` and type, then Enter.
- The Mac app's search field (not driven here).

## Driving it with kv.sh

Preconditions: `$KV up t`, `$KV doctor t` exits 0, `. /tmp/kv-$KV_RUN/t/env`, `E=/tmp/kura-verify/$KV_RUN/search; mkdir -p $E`. Add `alpha` (tag `cat`) and `beta` (tag `dog`) as in [add-and-list.md](./add-and-list.md) and note their hashes from `curl -s $KV_URL/images | jq -r '.[]|"\(.name) \(.hash)"'`.

- **Name.** `curl -s "$KV_URL/search?q=alph" | jq -c .`. The body is `{"seq":N,"hits":[{"hash":"<alpha hash>"}],"images":2,"unread":2}`: one hit, and it is alpha.
- **Tag.** `curl -s "$KV_URL/search" --get --data-urlencode 'q=#dog' | jq -c '.hits'`. One hit, beta.
- **Miss.** `curl -s "$KV_URL/search?q=volcano" | jq -c '.hits'` prints `[]`.
- **Caption.** `$KV cli t caption alpha volcano` prints `Updated the caption of alpha`. Repeat the miss query: alpha is now the one hit, and the hit carries a `snippet` whose segment `volcano` has `"matched":true`. `unread` drops by one.
- **TUI.** After the TUI recipe in [tui.md](./tui.md), press `/`, type `alph`, press Enter. The list title reads `Images 1/2  /alph  [Esc] clear`.
- **Proof.** Save each query, its JSON and the hash-to-name table to `$E/`.

## Gotchas

- `hits` holds hashes only, best first. Map them to names with `GET /images`.
- `unread` counts images whose caption has not been read yet. On Linux nothing reads text (Apple Vision is Mac only), so it equals the image count until a manual caption is set.
- Smart case: a lowercase query ignores case, an uppercase letter makes that atom case sensitive (names and tags only).
- Searching a literal `#` in a URL needs `--data-urlencode`, or it is read as a fragment.
- Setting a caption also writes a `captioned` event to the change feed (`detail:"manual"`).
