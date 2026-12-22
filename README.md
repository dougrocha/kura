# Kura

Kura (蔵) means "storehouse" in Japanese.

Kura keeps my memes in one place so I can find them again. You add images from a
file or a URL, tag them, and then find them in a terminal UI with image
previews, or in the Mac or Windows app. One key press copies the selected meme
to the clipboard.

## Features

- **Tags and search.** Fuzzy search over names, tags and the text written
  inside each image. `#reaction` filters by tag.
- **Add from a file or a URL.**
- **Terminal UI** with image previews, and `kura pick`, which copies an image
  and exits, for binding to a hotkey.
- **HTTP API, and apps for Mac, Windows and iPhone.** `kura serve` exposes the
  library over HTTP with a live change feed. The Mac and Windows apps run their
  own server. The iPhone app keeps the library on the phone and syncs it
  ([ios/README.md](ios/README.md)).

## Where your library lives

| What | macOS | Linux | Windows |
| --- | --- | --- | --- |
| Images | `~/Pictures/kura/` | `~/Pictures/kura/` | `%USERPROFILE%\Pictures\kura\` |
| Database | `~/Library/Application Support/com.kura/kura.db` | `~/.local/share/kura/kura.db` | `%LOCALAPPDATA%\kura\data\kura.db` |
| Preview cache | `~/Library/Caches/com.kura/` | `~/.cache/kura/` | `%LOCALAPPDATA%\kura\cache\` |
| Sync identity and restore marks | `~/Library/Preferences/com.kura/` | `~/.local/state/kura/` | `%APPDATA%\kura\config\` |

Images are stored as `<hash>.<ext>`, and their names and tags live in the
database. Add, rename and remove images through Kura rather than in a file
manager. `kura doctor` checks that the files and the database agree. The
preview cache is always safe to delete.

## Requirements

- Rust (stable) and [`just`](https://github.com/casey/just)
- For the Mac app: macOS 26 and Xcode 26 (Swift 6.2)
- For the Windows app: Windows 11 and a graphics driver with Vulkan 1.3. To build
  it, see [Windows app](#windows-app)
- To regenerate the sqlx query cache: `sqlx-cli`, pinned in `mise.toml`
  (`mise install`)

Copying an image puts it on the clipboard as a file, so it pastes into chat
apps as an attachment (GIFs stay animated). On macOS it's also copied as a
picture, for apps like Notes and Preview; this uses the built-in `osascript`.
On Windows it's also copied as a picture. On Linux it needs Wayland and
`wl-copy`, and opening an image uses `xdg-open`.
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

Download [kura-macos-arm64.dmg](https://github.com/dougrocha/kura/releases/latest/download/kura-macos-arm64.dmg)
for a Mac with Apple silicon and macOS 26 or later, and drag Kura to
Applications. The installed app updates itself when a new version is
published. To build it instead:

```sh
just signing-identity   # once per Mac
just install            # and again after changing the code
```

The installed app uses your real library and runs its own server.

Paste or drop images, files and links onto the window to add them. HEIC and
TIFF become PNG, and video clips (MP4, MOV) become looping GIFs; `kura add`
takes only images. Shortcuts are in the menus.

### Windows app

Download [kura-windows-x86_64.exe](https://github.com/dougrocha/kura/releases/latest/download/kura-windows-x86_64.exe).
The installed app updates itself when a new version is published.

To build it you need Rust, `just`, Git for Windows, the Visual Studio C++ Build
Tools with the Windows SDK, [Odin](https://odin-lang.org) `dev-2026-10` on your
`PATH`, and [veil](https://github.com/dougrocha/veil), the engine it draws with,
cloned beside this repo:

```sh
git clone https://github.com/dougrocha/veil ../veil
just install     # and again after changing the code
just uninstall
just package     # windows/build/kura-windows-x86_64.exe, for another PC
```

The build uses the veil commit named in `windows/build.odin`, whatever branch
your checkout is on. To build with your own changes to veil, set `KURA_VEIL` to
its path. A build of your own never updates itself.

The installed app uses your real library and runs its own server. Syncing with
your other devices needs Windows to allow Kura on your network.

Paste, drop or pick images, files and links to add them. Video clips become
looping GIFs, as on the Mac. Quick Pick finds an image and pastes it into the app
you're in; record a shortcut for it in Settings.

## Usage

```sh
kura add ~/Downloads/dog.png -n "this is fine"
kura add https://example.com/cat.gif -n "cat vibing" -t reaction
kura list --tag reaction
kura tui
```

An image is named by its name or its hash. `kura --help` lists every command
and flag.

### Search

Words are fuzzy matched against the name and tags, with the usual fzf
operators (`'exact`, `^prefix`, `suffix$`, `!not`). A word that misses the name
and tags can still match the start of a word in the image's caption (`wal`
finds "WHEN THE BOSS WALKS IN"), and a caption hit shows the matching words
after its name.

The terminal can't read text out of images, but the apps can: on Mac and iPhone
with Apple Vision, and on Windows with its built-in text recognition. Images
added from the terminal are found by caption once an app has read them. On
Windows you start that with Scan for Text, and it needs a Windows language with
text recognition. The list's footer says how many are `not read yet`.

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

[`hako/`](hako) (箱, "box") is my terminal UI kit, plus the clipboard and image
type detection. It is a crate in this workspace.

`scuttle-sync`, the replication core behind sync, comes from
[scuttle-db](https://github.com/dougrocha/scuttle-db), and Cargo fetches it at
a pinned commit. To change it and Kura together, point Kura at your checkout in
`~/.cargo/config.toml` instead of editing `Cargo.toml`:

```toml
[patch."https://github.com/dougrocha/scuttle-db"]
scuttle-sync = { path = "/home/you/dev/scuttle-db/scuttle-sync" }
```

Delete it to go back to the pinned commit, then bump `rev` in `Cargo.toml`
once the change is pushed.
