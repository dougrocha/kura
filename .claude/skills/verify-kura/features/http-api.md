# HTTP API

`kura serve` offers the library over HTTP. The apps are built on it, so a break here breaks all of them.

## Sub-features

- `images`: upload, read, rename, tag, delete.
- `files`: the picture itself, in parts too, and its thumbnail.
- `events`: a feed of changes that can replay from any point.
- `websites`: requests that come from a web page are refused.

## How to get to it (user POV)

- Opening any of the apps, which start their own server.
- `kura serve`, then any HTTP client.

## Driving it with kura.py

Preconditions: none.

- **All of it.** `python .claude/skills/verify-kura/kura.py prove http-api`. It also reads each change back through the command line.
- **Upload by hand.** `http a POST '/images?name=alpha&file_name=one.png' -f target/one.png`.
- **As a website.** `http a GET /images -H 'Host: evil.example'`.

## Gotchas

- `GET /events` never ends, so `http` gives up on it after 20 s. Use the `events` helper in `kura.py`.
- `POST /imports` downloads from the internet. Don't call it.
- `/config` reads and writes the instance's own settings, not the user's. `prove` doesn't drive it.
