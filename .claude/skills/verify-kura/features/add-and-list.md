# Add and list images

A user adds an image from a file, gives it a name and tags, and sees it listed newest first. Adding the same bytes twice is caught, because an image is its SHA-256 hash.

## Sub-features

- `add-file` adds a file with `-n` and `-t`, and prints `Added: <name> (<hash>)`.
- `add-duplicate` adding the same bytes again prints `Already stored as '<name>' (<hash>)`.
- `list` lists images newest first, each with its tags in brackets.
- `list-tag` filters the list with `-t <tag>`.
- `tags` lists every tag with its image count.
- `tag-rename-remove` tags, renames and removes an image by name or hash.

## How to get to it (user POV)

- Run `kura add <file|url> [-n name] [-t tag]...`, `kura list [-t tag]`, `kura tags`, `kura tag <image> <tag>`, `kura untag`, `kura rename <image> <new name>`, `kura remove <image>`.
- The same operations over HTTP are in [http-api.md](./http-api.md), and in the TUI in [tui.md](./tui.md).

## Driving it with kv.sh

Preconditions: `$KV up a` has run, `$KV doctor a` exits 0, and `E=/tmp/kura-verify/$KV_RUN/add-and-list; mkdir -p $E`.

- **Add.** `$KV png $E/one.png one; $KV cli a add $E/one.png -n alpha -t cat`. Exit 0, stdout `Added: alpha (<64 hex>)`.
- **Second view.** `ls "$(. /tmp/kv-$KV_RUN/a/env; echo $KV_LIBRARY)/pictures"`. It holds one file named `<hash>.png`, the hash the `add` printed. `data/kura.db` is the database.
- **Duplicate.** Run the same `add` again with `-n other`. Stdout `Already stored as 'alpha' (<same hash>)`: the name is ignored, and `$KV cli a list` still shows one image.
- **List and filter.** Add `two.png` with `-n beta -t dog`. `$KV cli a list` prints `beta  [dog]` above `alpha  [cat]`. `$KV cli a list -t cat` prints only `alpha  [cat]`.
- **Tags.** `$KV cli a tags` prints `cat (1)` and `dog (1)`.
- **Tag, rename.** `$KV cli a tag alpha bird` prints `Tagged alpha with bird`, then `$KV cli a rename alpha gamma` prints `Renamed to gamma`. `$KV cli a list` shows `gamma  [bird, cat]` (tags sorted).
- **Remove.** `$KV cli a remove gamma`, then `list` shows only `beta`.
- **Check.** `$KV cli a doctor` exits 0 (library and files agree).
- **Proof.** Save every command with its output and exit code to `$E/transcript.txt`, and `curl -s "$KV_URL/images" | jq .` to `$E/images.json`.

## Gotchas

- `kura add` with an `http(s)` URL fetches from the network. Use files in a run.
- `kura list` prints names and tags, not hashes. Use `curl $KV_URL/images` when a hash matters.
- A name that another image already has is refused, so give each image its own `-n`. Not exercised in the proof run.
- The CLI writes the database directly while the instance's server runs. That is supported, and the server's change feed shows the edit.
- `kura nuke` deletes a whole library. Run it only through `$KV cli <name> nuke` on a throwaway instance, never bare.
