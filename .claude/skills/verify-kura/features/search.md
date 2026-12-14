# Search

Preconditions: `$KV up t`, `$KV doctor t` exits 0, `. /tmp/kv-$KV_RUN/t/env`, `E=/tmp/kura-verify/$KV_RUN/search; mkdir -p $E`. Add `alpha` (tag `cat`) and `beta` (tag `dog`) with `$KV png $E/one.png one; $KV png $E/two.png two; $KV cli t add $E/one.png -n alpha -t cat; $KV cli t add $E/two.png -n beta -t dog`, and save the name-to-hash table from `curl -s $KV_URL/images | jq -r '.[]|"\(.name) \(.hash)"'`.

- **Name.** `curl -s "$KV_URL/search?q=alph" | jq -c .` is `{"seq":N,"hits":[{"hash":"<alpha>"}],"images":2,"unread":2}`.
- **Tag.** `curl -s "$KV_URL/search" --get --data-urlencode 'q=#dog' | jq -c .hits` is one hit, beta.
- **Miss.** `curl -s "$KV_URL/search?q=volcano" | jq -c .hits` prints `[]`.
- **Caption.** `$KV cli t caption alpha volcano` prints `Updated the caption of alpha`. The miss query now returns alpha, with a `snippet` whose segment `volcano` has `"matched":true`, and `unread` drops by one.
- **TUI.** In a fresh `$KV tui t` (see [tui.md](./tui.md)), `$KV keys t /` then `$KV type t alph`. The list title reads `Images 1/2  /alph  [Esc] clear`.
- **Proof.** Each query, its JSON and the hash-to-name table in `$E/`.
