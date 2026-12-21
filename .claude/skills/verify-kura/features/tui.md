# Terminal UI

`kura tui` shows the library in the terminal, with a preview, search and editing by keyboard.

## Sub-features

- `list`: newest first, moved through with the arrows or `j` and `k`.
- `search`: `/`, type, Esc clears.
- `edit`: `r` renames, `t` tags, `u` removes a tag.
- `copy`: Enter copies the picture.

## How to get to it (user POV)

- `kura tui`, or `kura pick`, which copies and closes.

## Driving it with kura.py

Preconditions: Rex is installed. The terminal UI opens in a tab of the user's Rex, without taking the focus.

- **All of it.** `python .claude/skills/verify-kura/kura.py prove tui`. It keeps each screen as text.
- **By hand.** `up`, `tui a`, `keys a /`, `type a alph`, `screen a`, then `down`, which closes the tab.

## Gotchas

- On the list, letters are commands. `type` waits for an open text box and refuses without one.
- Not driven: copying (Enter) and opening (`o`), because they use the user's clipboard and screen. `kura pick` for the same reason.
- Previews are not looked at: a captured screen is text only.
