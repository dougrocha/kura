# HTTP API and change feed

`kura serve` exposes the library over HTTP, which the Mac app and other clients use. Every error is a JSON `{"code","message"}`. `GET /events` is a live change feed (server-sent events).

## Sub-features

- `api-health` `GET /health` answers `ok`.
- `api-upload` `POST /images?name=&tags=a,b&file_name=` with the raw bytes stores an image, 201 first and 200 for the same bytes again.
- `api-list` `GET /images` and `GET /images?tag=x` return the images as JSON.
- `api-edit` `PATCH /images/{id}` renames, `POST /images/{id}/tags` adds a tag, `DELETE /images/{id}/tags/{tag}` removes one, `DELETE /images/{id}` deletes.
- `api-file` `GET /images/{id}/file` returns the bytes with an `ETag`, and honors `Range`.
- `api-error` an unknown id answers 404 `not_found`.
- `api-events` `GET /events` streams one `added`, `tagged`, `captioned` or similar event per change, with an increasing `id`.

## How to get to it (user POV)

- `curl` against the URL on the `kura-server ready` line. A script, the Mac app and `just events` (`curl -sN http://<bind>/events`) are the other users.

## Driving it with kv.sh

Preconditions: `$KV up t`, `$KV doctor t` exits 0, `. /tmp/kv-$KV_RUN/t/env`, `E=/tmp/kura-verify/$KV_RUN/http-api; mkdir -p $E`.

- **Health.** `curl -sS -w ' %{http_code}\n' $KV_URL/health` prints `ok 200`.
- **Upload.** `$KV png $E/one.png one; curl -sS -w '\n%{http_code}\n' -X POST "$KV_URL/images?name=alpha&tags=cat&file_name=one.png" --data-binary @$E/one.png`. Status 201 and a JSON body with `name`, `hash`, `tags:["cat"]`, `file_url`. Repeating it answers 200 with the same hash.
- **List.** `curl -s $KV_URL/images | jq -c '.[]|{name,tags}'` shows `{"name":"alpha","tags":["cat"]}`. `curl -s "$KV_URL/images?tag=dog"` is `[]`.
- **Feed.** In one call start `curl -sN --max-time 6 $KV_URL/events > $E/events.txt &`, wait a second, then make a change (`$KV cli t add $E/two.png -n beta -t dog`), then `wait`. The file holds `id: <n>`, `event: added` and a `data:` JSON with `seq`, `kind`, `hash`, `detail:"beta"`, `at`. Other kinds seen: `tagged` (`detail` is the tag) and `captioned` (`detail:"manual"`). A second connection with `-H 'Last-Event-ID: <n>'` replays only the later changes.
- **Edit.** `curl -s -X PATCH $KV_URL/images/<hash> -H 'content-type: application/json' -d '{"name":"gamma"}'` returns the image renamed. `POST /images/<hash>/tags` with `{"tag":"bird"}` adds a tag. `$KV cli t list` (a second, CLI view) shows both edits.
- **File.** `curl -sI $KV_URL/images/<hash>/file` shows `etag: "<hash>"` and `cache-control: public, max-age=31536000, immutable`. `curl -s -H 'Range: bytes=0-7' $KV_URL/images/<hash>/file | od -An -tx1` prints `89 50 4e 47 0d 0a 1a 0a` (the PNG signature), and `-o /dev/null -w '%{http_code}'` on the same request prints 206.
- **Error.** `curl -s -w ' %{http_code}\n' $KV_URL/images/nope` prints `{"code":"not_found","message":"no image matches 'nope'"} 404`.
- **Delete.** `curl -s -o /dev/null -w '%{http_code}\n' -X DELETE $KV_URL/images/<hash>` prints `204`, and the list no longer has it.
- **Proof.** Save the requests, responses with status, and `events.txt` to `$E/`.

## Gotchas

- Each instance listens on a random loopback port (`127.0.0.1:0`). Read it from `KV_URL`, never assume 7878, the default of `kura serve` and the user's other dev server.
- `GET /events` never ends. Always bound it with `--max-time` or run it in the background and kill that pid.
- The CLI and the server share one database file, so a CLI write shows up in the feed.
- The routes `/config` and `/imports` need flags or the network (`--config-api`, an `http(s)` source). They are not covered.
- The sync routes are not on this API. They are on the control socket (see [sync.md](./sync.md)).
