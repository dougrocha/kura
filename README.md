# Kura

Kura (蔵) means "storehouse" in Japanese.

Kura keeps my memes in one place so I can find them again. You add images from a
file or a URL, tag them, and then find them in a terminal UI with image
previews, or in the Mac app. One key press copies the selected meme to the
clipboard.

## Features

- **One copy of each image.** Adding the same image twice is caught.
- **Tags and search.** Fuzzy search over names, tags and the text written
  inside each image. `#reaction` filters by tag.
- **Add from a file or a URL.**
- **Terminal UI** with image previews, and `kura pick`, which copies an image
  and exits, for binding to a hotkey.
- **HTTP API, Mac app and iPhone app.** `kura serve` exposes the library over
  HTTP with a live change feed. The Mac app runs its own server. The iPhone app
  keeps the library on the phone and syncs it ([ios/README.md](ios/README.md)).

## Where your library lives

| What | macOS | Linux |
| --- | --- | --- |
| Images | `~/Pictures/kura/` | `~/Pictures/kura/` |
| Database | `~/Library/Application Support/com.kura/kura.db` | `~/.local/share/kura/kura.db` |
| Preview cache | `~/Library/Caches/com.kura/` | `~/.cache/kura/` |
| Sync identity and restore marks | `~/Library/Preferences/com.kura/` | `~/.local/state/kura/` |

Images are stored as `<hash>.<ext>`, and their names and tags live in the
database. Add, rename and remove images through Kura rather than in a file
manager. `kura doctor` checks that the files and the database agree. The
preview cache is always safe to delete.

## Requirements

- Rust (stable) and [`just`](https://github.com/casey/just)
- For the Mac app: macOS 26 and Xcode 26 (Swift 6.2)
- To regenerate the sqlx query cache: `sqlx-cli`, pinned in `mise.toml`
  (`mise install`)

Copying an image puts it on the clipboard as a file, so it pastes into chat
apps as an attachment (GIFs stay animated). On macOS it's also copied as a
picture, for apps like Notes and Preview; this uses the built-in `osascript`.
On Linux it needs Wayland and `wl-copy`, and opening an image uses `xdg-open`.
Image previews need a terminal that can draw images, such as kitty, Ghostty,
WezTerm, or one with sixel support.

## Running it

`just` lists every task. They use a throwaway library in `./.kura-dev` unless
`KURA_ENV=prod`, which uses your real library.

```sh
just tui                         # browse the dev library in the terminal
KURA_ENV=prod just tui           # browse your real library
just run add meme.png -t funny   # any kura command
```

To install the binary itself: `cargo install --path .`

### Mac app

```sh
just signing-identity   # once per Mac
just install            # and again after changing the code
```

The installed app uses your real library and runs its own server.

Return or double-click copies the image and hides Kura, like `kura pick`; `⌘C`
copies without hiding. `⌘V`, or dropping onto the window, adds images, files
and links. HEIC and TIFF become PNG, and video clips (MP4, MOV) become looping
GIFs; only the Mac app converts these, `kura add` takes images. The other
shortcuts are in the menus.

## Usage

```sh
kura add ~/Downloads/dog.png -n "this is fine"
kura add https://example.com/cat.gif -n "cat vibing" -t reaction
kura list --tag reaction
kura tui
```

An image is named by its name or its hash. `kura --help` lists every command
and flag.

### TUI keys

| Key | Action |
| --- | --- |
| `j` / `↓` | Next image |
| `k` / `↑` | Previous image |
| `/` | Search by name, tag or caption text. `#word` keeps only images with a tag starting with `word` |
| `Esc` | Clear the search, or cancel an input. With no search, quit |
| `Enter` | Copy image to clipboard |
| `o` | Open in the default viewer |
| `r` | Rename |
| `t` | Add a tag |
| `u` | Remove a tag |
| `q` | Quit |

### Search

Words are fuzzy matched against the name and tags, with the usual fzf
operators (`'exact`, `^prefix`, `suffix$`, `!not`). A word that misses the name
and tags can still match the start of a word in the image's caption (`wal`
finds "WHEN THE BOSS WALKS IN"), and a caption hit shows the matching words
after its name.

Only the Mac app reads text out of images (Apple Vision), so images added from
the terminal are found by caption once the app has read them. The list's
footer says how many are `not read yet`.

### Picker

`kura pick` is the TUI, except that Enter copies the image and exits.

To open the picker from a hotkey, float it with a window rule. Ghostty's
`--class` sets the window class that the rule matches. This example uses
Hyprland's Lua config:

```lua
hl.window_rule({
    name = "kura-pick",
    match = { class = "^org\\.arsene\\.kura-pick$" },
    float = true,
    center = true,
    size = "875 600",
})

hl.bind("SUPER + I", hl.dsp.exec_cmd("ghostty --class=org.arsene.kura-pick -e kura pick"))
```

## Hako and scuttle-sync

Two of Kura's dependencies live in their own repos, and Cargo fetches each at
a pinned commit:

- [hako](https://github.com/dougrocha/hako) (箱, "box"): my library of common
  utilities.
- `scuttle-sync`, from [scuttle-db](https://github.com/dougrocha/scuttle-db):
  the replication core behind sync.

To change one of them and Kura together, point Kura at your checkout in
`~/.cargo/config.toml` instead of editing `Cargo.toml`. A `[patch]` for these
URLs only affects projects that depend on them:

```toml
[patch."ssh://git@github.com/dougrocha/hako.git"]
hako = { path = "/home/you/dev/hako" }

[patch."https://github.com/dougrocha/scuttle-db"]
scuttle-sync = { path = "/home/you/dev/scuttle-db/scuttle-sync" }
```

Delete it to go back to the pinned commits, then bump `rev` in `Cargo.toml`
once the change is pushed.

## Status

This is a personal project and still changing.

## Goals

- I wanna build out a tui
- Also want to learn how to create my own HTTP server.
- Learn a bit more about async/Tokio etc.
