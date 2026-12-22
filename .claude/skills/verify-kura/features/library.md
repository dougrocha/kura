# Library

The user keeps pictures in one place and gives them names and tags.

## Sub-features

- `add`: from a file, with a name and tags; the same picture is stored once.
- `edit`: rename, tag, untag, remove.
- `list`: all, or by tag; every tag with its count.
- `doctor`: checks that the database and the files agree.

## How to get to it (user POV)

- `kura add FILE -n NAME -t TAG`, `kura list`, `kura tags`, `kura tag`, `kura untag`, `kura rename`, `kura remove`, `kura doctor`.
- The apps and the terminal UI do the same: see [Windows app](windows-app.md) and [Terminal UI](tui.md).

## Driving it with kura.py

Preconditions: none. `prove` starts from an empty library.

- **All of it.** `python .claude/skills/verify-kura/kura.py prove library`. It checks the printed list and the files in the library folder.
- **By hand.** `up`, `png target/one.png 1`, then `cli a add target/one.png -n alpha`.

## Gotchas

- Not driven: `kura add <url>`, because it downloads from the internet.
- `kura nuke` deletes the whole library at once, without asking. Run it only through `cli`, where the library is a throwaway one.
