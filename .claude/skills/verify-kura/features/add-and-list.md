# Add and list images

An image is its SHA-256 hash, so adding the same bytes twice is caught.

Preconditions: `$KV up a`, `$KV doctor a` exits 0, `E=/tmp/kura-verify/$KV_RUN/add-and-list; mkdir -p $E`.

- **Add.** `$KV png $E/one.png one; $KV cli a add $E/one.png -n alpha -t cat` prints `Added: alpha (<64 hex>)`.
- **Second view.** `ls "$(. /tmp/kv-$KV_RUN/a/env; echo $KV_LIBRARY)/pictures"` holds one file, `<that hash>.png`.
- **Duplicate.** The same `add` with `-n other` prints `Already stored as 'alpha' (<same hash>)`, and `list` still shows one image.
- **List and filter.** Add `two.png` as `-n beta -t dog`. `$KV cli a list` prints `beta  [dog]` above `alpha  [cat]`. `list -t cat` prints only `alpha  [cat]`.
- **Tags.** `$KV cli a tags` prints `cat (1)` and `dog (1)`.
- **Tag, rename.** `tag alpha bird` prints `Tagged alpha with bird`, `rename alpha gamma` prints `Renamed to gamma`, and `list` shows `gamma  [bird, cat]`.
- **Remove.** `remove gamma` prints `Removed: gamma (<hash>)`, and `list` shows only `beta`.
- **Check.** `$KV cli a doctor` prints `Library is healthy.`
- **Proof.** The transcript, plus `curl -s "$KV_URL/images" | jq .` in `$E/images.json`.
