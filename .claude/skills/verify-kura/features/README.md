# Kura feature map

Each file covers one thing a user can do with Kura, and how to prove it with `kura.py`.

## Rules for every feature

- `prove` holds the expected results. When a feature changes on purpose, change its check in `kura.py` in the same commit, and see the check fail on the old behaviour or a deliberate break.
- A feature file names the ways a user gets there, the command, and the traps. Don't copy expected output into it.
- Report a way in that `prove` doesn't drive as not verified. Don't count it as covered by another one.
- A new feature gets a file here, a line below, and a check in `kura.py`.

## Features

- [Library](library.md): add, list, tag, rename and remove pictures from the command line.
- [Search](search.md): find a picture by name, tag or the words in it.
- [HTTP API](http-api.md): what the apps talk to, its change feed, and keeping websites out.
- [Sync](sync.md): pair two devices and keep them the same.
- [Terminal UI](tui.md): browse, search and tag in the terminal.
- [Windows app](windows-app.md): the window, Quick Pick and settings.
