# Sync between two devices

Two Kura devices that trust each other swap what changed and end up with the same library. On this machine two throwaway instances stand in for two devices. They pair with a 6-digit code over mutual TLS on a loopback sync port. The control socket (`<state>/device/sync.sock`) opens the pairing window and lists devices. Design and routes: `docs/sync.md`, `kura-server/src/control.rs`.

## Sub-features

- `sync-pair` one device shows a code, the other types it, and each lists the other as paired (`trust:["code"]`).
- `sync-pull` `kura sync pull <address>` brings over the images, names and tags the other side has.
- `sync-two-way` pulling on both sides leaves both libraries identical.
- `sync-edit` a tag or rename made after the first pull arrives on the next pull.
- `sync-devices` the control socket's `GET /sync/devices` lists each paired peer with its trust, address and `last_synced`.
- `sync-now` `POST /sync/now` on the control socket runs a round and answers with the devices, `last_synced` set.

## How to get to it (user POV)

- `kura serve --sync` on each device, `kura sync pair` (shows a code) on one and `kura sync pair <address>` on the other, then `kura sync pull <device or address>`. The TUI and the Mac app run the same sync while open.
- Tailscale devices need no code. That path cannot be shown on this machine: see Gotchas.

## Driving it with kv.sh

Preconditions: `$KV up a --sync` and `$KV up b --sync` have run (a prints `KV_RUN`, so export it first), `$KV doctor a` and `$KV doctor b` exit 0, `E=/tmp/kura-verify/$KV_RUN/sync; mkdir -p $E`. Read both sync addresses: `A=$(. /tmp/kv-$KV_RUN/a/env; echo $KV_SYNC); B=$(. /tmp/kv-$KV_RUN/b/env; echo $KV_SYNC)`.

- **Seed each side differently.** `$KV png $E/one.png one; $KV png $E/two.png two; $KV cli a add $E/one.png -n alpha -t cat; $KV cli b add $E/two.png -n beta -t dog`. Each `list` shows one image.
- **Open a window on a.** `CODE=$($KV ctl a POST /sync/pairing | jq -r .code)` gives `{"code":"665 993","seconds":120}` and `CODE=665 993`. The code works once, for two minutes and three tries.
- **b types it.** `$KV cli b sync pair "$A" --code "$CODE"`. Exit 0, stdout `Paired with arsene (xxxx xxxx xxxx).`. Quote `"$CODE"`.
- **Pairing is mutual.** `$KV ctl a GET /sync/devices | jq .` and the same on `b` each list one device with `"trust":["code"]`, `"blocked":false` and `"last_synced":null`.
- **b pulls a.** `$KV cli b sync pull "$A"`. Stdout `Pulled from <A>: 1 edit(s) applied, 1 file(s) fetched`. `$KV cli b list` now shows `beta  [dog]` and `alpha  [cat]`.
- **a pulls b.** `$KV cli a sync pull "$B"`. Stdout `Pulled from <B>: 1 edit(s) applied, 1 file(s) fetched`. `$KV cli a list` shows both.
- **Converged.** `for n in a b; do . /tmp/kv-$KV_RUN/$n/env; curl -s $KV_URL/images | jq -S '[.[]|{hash,name,tags}]|sort_by(.hash)' > $E/$n-images.json; done; cmp $E/a-images.json $E/b-images.json && echo identical`. It prints `identical`, and the files hold two images. `$KV cli a sync status` and `$KV cli b sync status` each list both origins at `up to #1` and end with `2 edit(s) kept to pass on, 1 device(s) known`.
- **A later edit travels.** `$KV cli b tag beta bird`, then `$KV cli a sync pull "$B"`, then `$KV cli a list` shows `beta  [bird, dog]`, and stdout of the pull is `1 edit(s) applied, 0 file(s) fetched`.
- **Round through the socket.** `$KV ctl b POST /sync/now | jq -c '.paired[0]|{last_synced,last_error}'` prints a timestamp and `null`. Only a round run by the server fills `last_synced`: after a CLI `sync pull`, the socket's list still shows `null` on that side.
- **Proof.** Save the `list` of both sides before pairing, after each pull, the two JSON files, the `/sync/devices` bodies and both `sync status` outputs to `$E/`. The pairing code is single use and expires in two minutes, so the transcript may keep it. Never copy `device.pem` or other key files.

## Gotchas

- Tailscale trust (no code, `sync.tailscale`) is not shown here. Two instances on one machine are one tailnet node, and the throwaway config turns it off on purpose so they cannot touch the user's real devices. Only code pairing and sync between two local instances are verified.
- Both instances report the same device name (`arsene`, the hostname), so `sync pull <name>` is ambiguous. Always pull by address (`$A`, `$B`).
- The device that shows the code records the other side at the default port (`127.0.0.1:7879`), because the pairing client does not send its own port. `up --sync` passes a long `--sync-every` so the background loop never dials it. Never run `kura sync pull b` by name on `a`, or `POST /sync/now` on `a`: both would dial 7879, which is the user's port. Pull `b` by address, and run `/sync/now` on `b`, which recorded `a` correctly.
- The sync port is random (`127.0.0.1:0`), and only the ready line's control socket or `KV_SYNC` tell you what it is.
- The control socket path is `/tmp/kv-<run>/<name>/state/device/sync.sock`. A long run id or name breaks the Unix path limit (about 100 characters).
- `kura sync pair` with no address needs `kura serve --sync` already running on that library, and prints its own code. `kv.sh ctl ... POST /sync/pairing` is the same thing without a terminal.
- `kura tui` on a library whose state also runs `serve --sync` shares the state folder and its control socket. Use a separate instance for the TUI.
