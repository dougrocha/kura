# Sync between two devices

Two throwaway instances stand in for two devices. They pair with a 6-digit code over mutual TLS on loopback sync ports, then pull each other's edits. Routes: `kura-server/src/sync.rs` and `kura-server/src/control.rs`.

Preconditions: `$KV up a --sync` (export the `KV_RUN` it prints), `$KV up b --sync`, both `doctor`s exit 0, `E=/tmp/kura-verify/$KV_RUN/sync; mkdir -p $E`, and `A=$(. /tmp/kv-$KV_RUN/a/env; echo $KV_SYNC); B=$(. /tmp/kv-$KV_RUN/b/env; echo $KV_SYNC)`.

- **Seed each side differently.** `$KV png $E/one.png one; $KV png $E/two.png two; $KV cli a add $E/one.png -n alpha -t cat; $KV cli b add $E/two.png -n beta -t dog`.
- **Open a window on a.** `CODE=$($KV ctl a POST /sync/pairing | jq -r .code)`. The body is `{"code":"665 993","seconds":120}`.
- **b types it.** `$KV cli b sync pair "$A" --code "$CODE"` prints `Paired with <host name> (xxxx xxxx xxxx).`
- **Pairing is mutual.** `$KV ctl a GET /sync/devices | jq .`, and the same on b, each list one device with `"trust":["code"]`, `"blocked":false`, `"last_synced":null` and the other's `KV_SYNC` as `address`. `$KV doctor a` still exits 0.
- **b pulls a.** `$KV cli b sync pull "$A"` prints `Pulled from <A>: 1 edit(s) applied, 1 file(s) fetched`, and `$KV cli b list` shows `alpha  [cat]` and `beta  [dog]`.
- **a pulls b.** `$KV cli a sync pull "$B"`, same output, and a lists both.
- **Converged.** `for n in a b; do . /tmp/kv-$KV_RUN/$n/env; curl -s $KV_URL/images | jq -S '[.[]|{hash,name,tags}]|sort_by(.hash)' > $E/$n-images.json; done; cmp $E/a-images.json $E/b-images.json && echo identical` prints `identical`. `$KV cli a sync status` and the same on b list both origins `up to #1` and end with `2 edit(s) kept to pass on, 1 device(s) known`.
- **A later edit travels.** `$KV cli b tag beta bird`, then `$KV cli a sync pull "$B"` prints `1 edit(s) applied, 0 file(s) fetched`, and a lists `beta  [bird, dog]`.
- **Round through the socket.** `$KV ctl b POST /sync/now | jq -c '.paired[0]|{last_synced,last_error}'` prints a timestamp and `null`. Only a round run by the server fills `last_synced`: after a CLI `sync pull`, that side's list still shows `null`.
- **Proof.** Both sides' `list` before pairing and after each pull, the two JSON files, the `/sync/devices` bodies and both `sync status` outputs. The pairing code is single use, so the transcript may keep it. Never copy `device.pem` or other key files.

Not covered: Tailscale trust (no code, `sync.tailscale`). Two instances on one machine are one tailnet node, and `kv.sh` turns it off so they cannot reach the user's real devices.
