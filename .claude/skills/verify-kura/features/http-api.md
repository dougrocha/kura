# HTTP API and change feed

The Mac app and other clients use this API. Routes are in `kura-server/src/routes.rs`. The sync routes are on the control socket instead (see [sync.md](./sync.md)).

Preconditions: `$KV up t`, `$KV doctor t` exits 0, `. /tmp/kv-$KV_RUN/t/env`, `E=/tmp/kura-verify/$KV_RUN/http-api; mkdir -p $E`.

- **Health.** `curl -sS -w ' %{http_code}\n' $KV_URL/health` prints `ok 200`.
- **Upload.** `$KV png $E/one.png one; curl -sS -w '\n%{http_code}\n' -X POST "$KV_URL/images?name=alpha&tags=cat&file_name=one.png" --data-binary @$E/one.png`. Status 201 and a JSON image (`name`, `hash`, `tags:["cat"]`, `file_url`). Repeating it answers 200 with the same hash.
- **List.** `curl -s $KV_URL/images | jq -c '.[]|{name,tags}'` shows `{"name":"alpha","tags":["cat"]}`. `curl -s "$KV_URL/images?tag=dog"` is `[]`.
- **Feed.** `GET /events` never ends, so bound it: `curl -sN --max-time 6 $KV_URL/events > $E/events.txt &`, wait a second, change something (`$KV cli t add $E/two.png -n beta -t dog`), then `wait`. The file holds `id: <n>`, `event: added` and `data:` JSON with `seq`, `kind`, `hash`, `detail:"beta"`, `at`. A tag gives `tagged` (`detail` is the tag), a caption `captioned` (`detail:"manual"`). A second connection with `-H 'Last-Event-ID: <n>'` replays only later changes.
- **Edit.** `curl -s -X PATCH $KV_URL/images/<hash> -H 'content-type: application/json' -d '{"name":"gamma"}'` returns the image renamed. `POST /images/<hash>/tags` with `{"tag":"bird"}` adds a tag. `$KV cli t list` shows both edits.
- **File.** `curl -sI $KV_URL/images/<hash>/file` shows `etag: "<hash>"` and `cache-control: public, max-age=31536000, immutable`. With `-H 'Range: bytes=0-7'` the body is `89 50 4e 47 0d 0a 1a 0a` (`od -An -tx1`) and the status 206.
- **Error.** `curl -s -w ' %{http_code}\n' $KV_URL/images/nope` prints `{"code":"not_found","message":"no image matches 'nope'"} 404`.
- **Delete.** `curl -s -o /dev/null -w '%{http_code}\n' -X DELETE $KV_URL/images/<hash>` prints `204`, and the list no longer has it.
- **Proof.** Requests, responses with status, and `events.txt` in `$E/`.

Not covered: `/config` (needs `--config-api`) and `/imports` (fetches from the network).
