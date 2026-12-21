# UI scripts

Each `*.kscript` here drives the real app off-screen: no window, no focus, a fixed clock and a fake clipboard. From `windows`:

```
odin run build.odin -file -- verify -- --only smoke
```

Leave out `--only` to run every script. Output lands in `build/verify/<script>`. As many run at once as three quarters of the cores, the free memory and the free GPU memory allow; `--jobs COUNT` sets it. A script that misses only the frame time limit runs again alone, up to three times, because other work on the machine can only add to a frame's time. The first script that misses it every time ends the reruns.

The steps are `HARNESS_COMMANDS` in `src/app/harness_commands.odin` and the shared ones in veil's `src/uitest/script.odin`. A wrong step or argument fails with the forms it takes. What those don't say:

- File paths start at the script's folder.
- `http` changes the library from outside the app. `images COUNT` waits for images that arrive by sync.
- `server start` needs 2 s after a kill.
- `replies hold` keeps server replies and decoded pictures back, to check a loading state. `replies skip` lets `wait` end while the server still works. Both last until `replies deliver`.
- `answer CALL error:CODE` shows the code as the reason. Use `answer` for Tailscale's states: no server here can ask the real one.
- `drop-own` and `drag-out own` offer Kura its own picture, which it must refuse.
- `add-web` and `add-cancel` name `240.0.0.1` because the real server refuses private addresses. `HTTP_PROXY` sends that request to a local picture server.

## Pictures

`verify -- --screens` plays `tests/screens` and writes PNGs to `build/screens`, to look at or to attach to a pull request as before and after. Nothing compares them, and they are never committed.

## Time

The clock moves only in `tick` and while `wait` plays animations. Replies arrive only in those two, so put a `wait` after each step that talks to the server. Timers need `tick`: the config loads 1 s after the server is ready.

A GIF's next frame is a timer, so `wait` ends while one plays. To reach a known frame, click the picture to pause, `wait`, click again and `tick`: the GIF starts over at that click.

Quick Pick closes when it loses the focus, and a closed window has no nodes: `focus off`, then `expect role:dialog count:0`.

Work on another thread must count as busy in the harness, or `wait` ends too early.
