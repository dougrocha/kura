# Search

`GET /search` and the TUI share one engine: `kura-core/src/search.rs`, rules in `docs/search.md`.

Preconditions: `$KV up t`, `$KV doctor t` exits 0, `. /tmp/kv-$KV_RUN/t/env`, `E=/tmp/kura-verify/$KV_RUN/search; mkdir -p $E`. Add `alpha` (tag `cat`) and `beta` (tag `dog`) as in [add-and-list.md](./add-and-list.md), and save the name-to-hash table from `curl -s $KV_URL/images | jq -r '.[]|"\(.name) \(.hash)"'`, since hits carry hashes only.

- **Name.** `curl -s "$KV_URL/search?q=alph" | jq -c .` is `{"seq":N,"hits":[{"hash":"<alpha>"}],"images":2,"unread":2}`.
- **Tag.** `curl -s "$KV_URL/search" --get --data-urlencode 'q=#dog' | jq -c .hits` is one hit, beta. Without `--data-urlencode`, `#` starts a URL fragment.
- **Miss.** `curl -s "$KV_URL/search?q=volcano" | jq -c .hits` prints `[]`.
- **Caption.** `$KV cli t caption alpha volcano` prints `Updated the caption of alpha`. The miss query now returns alpha, with a `snippet` whose segment `volcano` has `"matched":true`, and `unread` drops by one (only the Mac app reads text, so nothing else is read).
- **TUI.** In a fresh `$KV tui t` (see [tui.md](./tui.md)), `$KV keys t /` then `$KV type t alph`. The list title reads `Images 1/2  /alph  [Esc] clear`.
- **Proof.** Each query, its JSON and the hash-to-name table in `$E/`.
