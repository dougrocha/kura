# Search

The user types part of a name, a `#tag`, or words written inside a picture, and finds it.

## Sub-features

- `name`: fuzzy match on names and tags.
- `tag`: `#tag` filters.
- `caption`: a word in the picture's text finds it, and the answer marks the word.
- `unread`: how many pictures have no text read yet.

## How to get to it (user POV)

- The search field of the apps, and `/` in the terminal UI. Both use the search that `GET /search?q=` answers.

## Driving it with kura.py

Preconditions: none. `prove` adds two pictures.

- **All of it.** `python .claude/skills/verify-kura/kura.py prove search`.
- **By hand.** `http a GET '/search?q=%23dog'`. Write `#` as `%23`, or the server never sees it.
- **In the terminal UI.** `python .claude/skills/verify-kura/kura.py prove tui`.
- **In the Windows app.** `python .claude/skills/verify-kura/kura.py app library-search`.

## Gotchas

- Text is read out of pictures by the apps only. Here a caption is set by hand with `kura caption`; to prove the reading on Windows, run `python .claude/skills/verify-kura/kura.py app captions`.
