# Sync between two devices

`tests/cli_sync.rs` starts two real `kura serve --sync` processes in throwaway tempdirs (each with its own `--library`, `--state` and `KURA_CONFIG`, loopback ports the OS picks) and drives them with the real `kura` binary. It checks the pairing window body, `Paired with <host> (fingerprint).`, both sides listing each other with `trust:["code"]`, `last_synced:null` and the other's address, every `Pulled from <addr>: N edit(s) applied, M file(s) fetched`, identical image lists on both sides, `sync status` (both origins `up to #1`, `2 edit(s) kept to pass on, 1 device(s) known`), a later tag edit travelling, and `POST /sync/now` filling `last_synced` where a CLI pull leaves it `null`. Run it and keep its output as the proof:

```sh
E=/tmp/kura-verify/$KV_RUN/sync; mkdir -p $E
cargo test --test cli_sync 2>&1 | tee $E/transcript.txt
```

Never run a bare `kura sync ...` against this machine's own library to check it: the user's Kura syncs on port 7879. Pairing, trust, the round loop and the wire protocol are also covered by `kura-server/tests/sync.rs`.

Not covered: Tailscale trust. Two instances on one machine are one tailnet node.
