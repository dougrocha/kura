# HTTP API and change feed

`kura-server/tests/api.rs` drives the real router and checks health, upload (201 then 200 with the same hash), list and the tag filter, PATCH rename, POST tags, the `not_found` 404 body, DELETE 204, the file's `etag`, `cache-control` and Range 206 PNG header bytes, and the event feed's `id`/`event`/`data` format, each kind's `detail`, and `Last-Event-ID` replay. Run it and keep its output as the proof:

```sh
E=/tmp/kura-verify/$KV_RUN/http-api; mkdir -p $E
cargo nextest run -p kura-server --test api 2>&1 | tee $E/transcript.txt
```

Sync routes are on the control socket: [sync.md](./sync.md).

Not covered: `/config` (needs `--config-api`).
