# Terminal UI

`kura tui` browses the library: an image list on the left, a preview and the selected image's tags on the right, and a footer with sync and unread status. Keys: `j`/`k` move, `/` searches, `Enter` copies, `o` opens, `t` adds a tag, `u` removes one, `r` renames, `q` quits.

Status of this feature in the skill: the screen renders and can be read, but key input into the TUI under tmux was unreliable in the run that wrote this map (see Gotchas). Treat the key recipes as unverified until a run confirms them.

## Sub-features

- `tui-render` the list shows every image, newest first, with the selected one marked `>`, and the Tags pane shows its tags.
- `tui-search` `/`, a query and Enter filter the list and the title shows `Images N/M  /query`.
- `tui-tag` `t` opens an `Add tag` box, Enter adds it.
- `tui-sync-footer` the footer shows sync status (`sync is off: ...`, `can't reach <device>`, `synced with <device>`).

## How to get to it (user POV)

- Run `kura tui` in a terminal. `kura pick` is the one-shot picker, which never syncs.

## Driving it with tmux

Preconditions: `$KV up t` has run, the library holds two or three images (see [add-and-list.md](./add-and-list.md)), `$KV doctor t` exits 0, `E=/tmp/kura-verify/$KV_RUN/tui; mkdir -p $E`, `T="tmux -L kv-$KV_RUN"`.

- **Launch.** `$KV tui t`. This starts `kura tui` in an unshared network namespace inside a private tmux server (`-L kv-<run>`), so it cannot bind the user's 7879 or announce on the LAN.
- **Render.** Poll for the list: `for i in $(seq 40); do $T capture-pane -p -t t | rg -q 'Images  \[/\]' && break; sleep 0.5; done`. Then `$T capture-pane -p -t t | cut -c1-36 | rg -v '^│ +│$'` shows the title `Images  [/] search  [r] rename`, one row per image with `>` on the newest, and the footer `N not read yet`.
- **Search.** `$T send-keys -t t /`, wait 1 s, `$T send-keys -t t -l alph`, then `$T send-keys -t t Enter`. Expected: the title reads `Images 1/2  /alph  [Esc] clear`.
- **Proof.** `$T capture-pane -p -t t > $E/screen.txt` after each step, with the key sequence you sent. The preview pane is half-block glyphs; cut it off (`cut -c1-36`) when you read.

## Gotchas

- Without the network namespace, `kura tui` binds `0.0.0.0:7879` when it is free and announces itself on the LAN. `$KV tui` always adds it. Never start `kura tui` any other way.
- Use the private tmux server (`-L`, `-f /dev/null`). The user's tmux config adds windows and hooks that the TUI session does not need.
- Known problem, unresolved. With the bare network namespace the first keypress dropped the tty out of raw mode (`stty -a -F <pane tty>` showed `icanon`), the screen froze, and the process stayed alive. In one earlier session keys were processed. If it happens, record the `stty` reading and the screen, report `tui-search` and `tui-tag` as unverified, and do not weaken the recipe to pass.
- In the TUI, a lone `Escape` right before another key is read as Alt+key. Wait a second between them.
- `/` opens an input with the previous query still in it. Start a fresh `$KV tui` for each independent search.
- Footer messages depend on the state folder. A state that has paired devices (an instance used for sync) shows `can't reach <device>` in the namespace, which is correct and not a failure.
- Image previews draw with half-block characters here, because tmux has no image protocol.
