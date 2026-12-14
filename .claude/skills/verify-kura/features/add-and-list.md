# Add and list images

`tests/cli.rs` drives the real `kura` binary in a throwaway library through add, a duplicate add, list with and without a tag filter, tags, tag, rename, remove and doctor, and checks every output and the stored file. Run it and keep its output as the proof:

```sh
E=/tmp/kura-verify/$KV_RUN/add-and-list; mkdir -p $E
cargo test --test cli 2>&1 | tee $E/transcript.txt
```
