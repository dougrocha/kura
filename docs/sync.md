# Sync: offline-first libraries on every device

Status: **design, not built yet.** Nothing here exists in the code.

Flow charts, state charts, types and function signatures are in
[`sync-api.md`](sync-api.md).

## Goal

Every device (the Mac, the iPhone, a Linux machine) keeps its own full Kura
library and works with no network. Reading, searching, adding, tagging and
copying are all local. When a device can reach the hub, it sends the edits it
made and receives everyone else's, and all devices end up with the same
library.

Not goals, for now: real-time collaboration between people, end-to-end
encryption, sync with no hub (device to device), or syncing the config file.

## Decisions already made

| Question | Decision |
| --- | --- |
| Where is the truth? | Each device's own library. A hub relays and orders edits, and fixes name clashes. |
| Two different images get the same name offline | Names stay unique. The image renamed later gets a suffix, in the same `-2` style `kura add` already uses (`cat-jam-2`). |
| One device deletes an image another edits offline | **Delete wins.** Edits never bring an image back. Only adding the same bytes again does. |
| Build or buy | Build it in `kura-core`, on top of the existing change log. |

## Why this is easier for Kura than for most apps

Images are named by the SHA-256 of their bytes, and the bytes never change. Two
devices can never disagree about what a file contains, and two devices adding
the same meme produce the same image. Moving files is "copy whatever the other
side is missing", with the hash checking each copy.

Only the metadata can conflict: names, tags and captions. Every one of those is
a single value or a present/absent flag, so one rule covers them all: **the
newest edit wins**.

## Shape

```
  iPhone library ─┐
                  │  push my edits, pull everyone's
  Linux library ──┼──────────────►  hub: kura-server --sync
                  │                 (usually the Mac's own library)
  Mac library ────┘  (or the Mac is the hub itself)
```

- **The hub** is a normal `kura-server` with its own library and `--sync`
  turned on. In the usual setup it's the Mac app's server, so the Mac's library
  *is* the hub's library and the Mac never needs to sync. An always-on machine
  (a NAS, a Pi, a small server) also works, and then the Mac syncs like any
  other device.
- **Devices** keep a full library. On Mac and Linux that's what exists today.
  On iPhone, `kura-core` is compiled into the app (see [iOS](#ios)), so the phone
  runs the same code with no server of its own.
- **Edits are sent as operations ("ops")**, but merged by comparing the stored
  value with the incoming one ([Merge rules](#merge-rules)). That means applying
  an op twice, or applying ops out of order, gives the same result. Retries,
  replays and full snapshot merges are all safe.

## Clocks: which edit is newer

Every op carries a **stamp**: a hybrid logical clock (HLC) reading plus the
device's ID.

```
stamp = (wall_ms: u64, counter: u32, device: DeviceId)
```

- `wall_ms` is the device's clock, but it never goes backwards. If the clock
  falls behind the last stamp the device has seen (its own or one it pulled),
  it reuses that `wall_ms` and bumps `counter`.
- A device moves its clock forward to the newest stamp it pulls, so its next
  edit is always stamped after everything it already knows about.
- `device` breaks exact ties, so every pair of stamps has a fixed order on every
  device.

Stamps are stored as a fixed-width string (`{wall_ms:016x}-{counter:08x}-{device}`),
so SQLite's text ordering equals stamp ordering and `MAX()` works.

Why not just the hub's arrival order: a phone that was offline for a week would
then overwrite every newer edit when it reconnects. With HLC stamps, the edit
*made* last wins, which is what people expect.

A device whose clock is far in the future would win every conflict. The hub
rejects pushed stamps more than 1 hour ahead of its own clock (the device gets
a `clock_skew` error and is told to fix its time).

**Device ID**: 16 random bytes, generated once when a library is created or
migrated and stored in a new `meta` table. A library copied to another machine
must get a new ID (`kura sync reset-id`), or the two would produce colliding
stamps.

## Data model

Migration `0005_sync.sql`. Every value that can change gets the stamp of the
edit that set it.

```sql
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
-- device_id, hlc_last, and on devices: hub_url, pulled_through

-- images: one row per hash ever seen, kept after a delete as a tombstone.
ALTER TABLE images ADD COLUMN name_stamp TEXT NOT NULL DEFAULT '';
ALTER TABLE images ADD COLUMN added_stamp TEXT NOT NULL DEFAULT '';
ALTER TABLE images ADD COLUMN deleted_stamp TEXT;          -- NULL = live
ALTER TABLE images ADD COLUMN file_state TEXT NOT NULL DEFAULT 'local'
    CHECK (file_state IN ('local', 'remote'));             -- remote = not downloaded

-- tags: a row per (image, tag) ever set; untag keeps the row with present = 0.
ALTER TABLE tags ADD COLUMN present INTEGER NOT NULL DEFAULT 1;
ALTER TABLE tags ADD COLUMN stamp TEXT NOT NULL DEFAULT '';

-- captions: clearing keeps the row with text NULL.
--   (today `text = ''` already means "read, no text"; NULL means "cleared")
ALTER TABLE captions ADD COLUMN stamp TEXT NOT NULL DEFAULT '';
```

The migration fills every existing stamp with one "migration" stamp from this
device. Existing data then loses to any real edit made after the upgrade, which
is what you want.

Read paths (`list`, `search`, `tags`, `image`) filter `deleted_stamp IS NULL`
and `present = 1`. The existing foreign keys with `ON DELETE CASCADE` stay, but
a sync-aware delete no longer deletes the row; it sets `deleted_stamp`.

### Unique names move into code

`images_name_unique` is a unique index today. While a pulled batch is being
applied, two images can briefly want the same name (see
[Name clashes](#name-clashes)), and SQLite can't postpone a unique check until
commit. So the index is replaced by a plain index on `name COLLATE NOCASE`, plus
a check in code:

- local writes (`add`, `rename`) check `name_taken` inside the write
  transaction, as `add` already does for generated names;
- applying a pulled batch checks once at the end of the transaction, and fails
  the whole batch (and reports it) if the hub somehow sent a clash.

`kura doctor` gains a check for duplicate live names.

## Ops

The `changes` table becomes the op log. It keeps its job as the source of the
`/events` feed, and gains what sync needs: the stamp, and the full new value
(today `detail` holds only a hint, and never caption text).

```sql
CREATE TABLE ops (
    seq       INTEGER PRIMARY KEY AUTOINCREMENT,  -- this library's order
    stamp     TEXT NOT NULL UNIQUE,               -- also the op's global ID
    kind      TEXT NOT NULL,
    image_hash TEXT NOT NULL,
    body      TEXT NOT NULL,                      -- JSON, by kind
    pushed    INTEGER NOT NULL DEFAULT 0          -- devices only
);
```

`changes` is migrated into `ops` with the migration stamp, then dropped.
`Library::watch` and `/events` read `ops` and keep their current output (kind,
image, detail), so the Mac app and the TUI don't change.

| kind | body | Effect when merged |
| --- | --- | --- |
| `add` | `{name, ext, created_at, tags: [..]}` | Creates the image, or revives it if `stamp > deleted_stamp`. The name and the tags merge like a rename and tag ops with the same stamp. |
| `rename` | `{name}` | Sets the name if `stamp > name_stamp`. |
| `tag` | `{tag}` | Sets `present = 1` if `stamp > stamp` of that (image, tag) row. |
| `untag` | `{tag}` | Sets `present = 0`, same rule. |
| `caption` | `{source, text, engine?}` | Sets the row if `stamp >` its stamp. `text: null` clears it. |
| `delete` | `{}` | Sets `deleted_stamp = max(deleted_stamp, stamp)`. |

Every local edit in `Library` writes its op in the same transaction as the edit,
exactly as `record` does today, so the log can't miss or invent an edit.

## Merge rules

Merging an incoming op `(stamp, kind, hash, body)` into a library:

1. **Already seen?** If `ops` has this stamp, stop. (Retries are harmless.)
2. **Unknown image** and the op isn't `add`: remember the op (it may arrive
   before its `add` in a snapshot merge), apply nothing yet.
3. **Deleted image** (`deleted_stamp` set):
   - `add` with `stamp > deleted_stamp`: revive. Clear `deleted_stamp`, and
     drop tags and captions whose stamp is older than the delete, so the
     revived image starts clean.
   - anything else: record the op, change nothing. **Delete wins**, whatever
     the edit's stamp.
4. **Otherwise**, compare the op's stamp with the field's stamp, as in the
   table above. Newer wins; older is recorded and ignored.
5. Append the op to `ops` (on the hub this gives it its `seq`).

These rules only compare stamps, so any order of the same ops gives the same
library. That's the property the test suite checks ([Testing](#testing)).

Merging two adds of the same bytes: `created_at` keeps the earlier one, the
name follows the newer stamp, and the tags from both are kept.

### Name clashes

Only the hub fixes clashes, so every device ends up with the same fix.

When the hub merges a `rename` or `add` and another **live** image already
has that name (case-insensitively):

1. The image whose name has the **newer** `name_stamp` loses. Ties can't
   happen, since stamps are unique.
2. The hub picks the first free `name-2`, `name-3`, ... (`ImageName::with_suffix`)
   and writes a `rename` op for the loser with its **own** stamp, in the same
   transaction.
3. Devices receive that rename like any other op.

A device never creates a clash locally, since local writes check the name. A
clash exists only between devices, and the hub sees both sides of it first.

## Protocol

All endpoints sit under `/sync`, need `--sync`, and need
`Authorization: Bearer <token>` (see [Security](#security)).

### Order of a sync round

A device runs one round at a time:

1. **Upload files** for its own adds that the hub doesn't have yet.
2. **Push** every op with `pushed = 0`.
3. **Pull** from `pulled_through` until `head`.

Pushing first means the hub has already merged (and fixed clashes in) this
device's edits before the device pulls. After a full round with no new local
edits, the device's library equals the hub's.

### Endpoints

| Method | Path | Does |
| --- | --- | --- |
| `GET` | `/sync/hello` | Hub's device ID, its clock, the protocol version, its `head` seq |
| `HEAD` | `/sync/files/{hash}` | 200 if the hub has these bytes, 404 if not |
| `PUT` | `/sync/files/{hash}` | Upload raw bytes; rejected unless they hash to `{hash}`. Idempotent. |
| `POST` | `/sync/push` | `{device, ops: [..]}` → `{merged, fixes: [seq..]}` |
| `GET` | `/sync/pull?after=N&limit=` | `{ops: [{seq, stamp, kind, hash, body}..], through, head}` or `{resync: true}` |
| `GET` | `/sync/snapshot` | Every image row (tombstones included), tag row and caption row, with stamps, and `through` |

Rules:

- `push` merges ops in the order sent, in one transaction per batch (at most
  500 ops). An `add` whose file the hub doesn't have fails the whole batch with
  `missing_file: <hash>`; the device uploads it and pushes again.
- `pull` returns the hub's ops in `seq` order, the device's own included. They
  merge as no-ops (step 1 of the merge rules), so the device doesn't need to
  filter them.
- If `after` is older than the hub's trimmed log, `pull` answers `resync`. The
  device downloads `/sync/snapshot` and merges it **row by row with the same
  stamp rules**. Because merging only compares stamps, this is safe even with
  local edits that haven't been pushed yet, and nothing is lost.
- A new device starts with a snapshot.

### Files

- A device always keeps the files of images it added itself until the hub has
  them.
- Mac and Linux download every file during pull (`file_state = 'local'`), as
  today.
- The iPhone downloads files **on demand**: a pulled `add` creates the row with
  `file_state = 'remote'`. The grid uses hub thumbnails while online
  (`/images/{hash}/thumbnail`, already immutable-cached), and opening or copying
  an image downloads the file (`/images/{hash}/file`). A "Keep offline" setting
  (everything / tagged with X / nothing) prefetches.
- Deleting an image removes its file locally once the delete is merged.
- `kura doctor` stops reporting `remote` images as missing files.

### Trimming

The hub keeps ops for 90 days (instead of today's last 10,000 rows) and at
least the newest 10,000. A device that was away longer gets `resync`, which is
safe.

Tombstones (deleted images, untagged tags, cleared captions) are **kept
forever** in v1. They're tiny, and keeping them means an old device can never
bring back something that was deleted. Revisit if libraries grow huge.

## Security

Today the server listens on `127.0.0.1` with no login. Sync needs other
devices to reach it, so:

- `--sync` requires a token: `sync.token` in the config file, generated by
  `kura sync init` (32 random bytes, base64). Every request (not only
  `/sync/*`) must send it once the server listens on anything other than
  loopback.
- The server still binds to `127.0.0.1` unless `--bind` says otherwise. The
  recommended setup is binding to the Mac's **Tailscale** address, so the hub
  is reachable from your devices anywhere and never from the internet.
- `/imports` keeps its public-addresses-only fetch policy.
- v1 has one shared token for all devices. Revoking one device means rotating
  the token everywhere. Per-device tokens are a later step.

## iOS

- **`kura-core` runs inside the app.** It's async Rust on sqlx (SQLite,
  bundled), tokio and reqwest, all of which build for `aarch64-apple-ios`.
  [uniffi](https://github.com/mozilla/uniffi-rs) generates the Swift bindings,
  including async functions. The phone gets the same search ranking, caption
  rules and merge code as everywhere else, with none of it written twice.
- A new crate `kura-ffi` holds the exported API (list, search, add, tag,
  rename, delete, caption, sync), so `kura-core` stays a plain Rust library.
- **App Group**: the library lives in the shared App Group container, so the
  app and its share extension open the same database.
  - The share extension adds the image to the local library (one transaction),
    then tries a sync round. If that fails, the app's next round sends it.
  - SQLite in a shared container: the app must not hold a database lock when
    iOS suspends it, or iOS kills it (`0xdead10cc`). Short transactions, and
    closing the pool on `scenePhase == .background`, handle that.
- **When to sync**: on launch and on returning to the foreground, after every
  local edit (debounced), from the share extension, and in a `BGAppRefreshTask`.
  While the app is open and the hub is reachable, it also listens to `/events`
  and pulls when something changes.
- **OCR**: Apple Vision runs on iOS too, so the phone can read text in its
  own adds. Caption ops sync like any other edit, so the Mac won't read them
  again.
- **Copying and sending**: `UIPasteboard` with the GIF data, the share sheet,
  and later an iMessage extension.

The Mac app keeps starting its own server. With sync on, that server is the
hub, listening on the address set in Settings.

## CLI

```sh
kura sync init                         # this library becomes a hub: makes the token
kura sync join http://mac:7878 TOKEN   # this library syncs with that hub
kura sync                              # run one round now
kura sync status                       # hub, last round, unpushed ops, remote-only files
kura sync reset-id                     # new device ID, after copying a library
```

## Testing

- **Convergence (property test).** Simulate 3 to 5 devices and a hub in one
  process, each with its own `Library` in a temp dir. Generate random edits on
  random devices, including concurrent renames to the same name, delete versus
  edit, re-adds, and clocks that drift and jump backwards. Deliver pushes and
  pulls in random order, with random dropped responses and retries, and
  sometimes a `resync`. At the end, run full rounds on every device and assert:
  every library has identical live state, no two live images share a name, and
  nothing deleted came back without a newer `add`.
- **Merge rules (unit tests).** One test per row of the merge table, run in
  both orders.
- **Protocol (server tests).** Auth, `missing_file`, `clock_skew`, `resync`,
  hash-mismatched upload, retried push.
- **Upgrade.** Migrate a copy of a real library, and check that `list`,
  `search` and `doctor` match the old answers.

## Build order

1. **Stamps and the op log.** Migration `0005`, HLC, device ID, `ops` replacing
   `changes`, every write records a full op, tombstones in place of row deletes,
   name uniqueness in code. `/events` output unchanged. No networking yet.
2. **Merge.** `Library::merge(ops)` and `Library::merge_snapshot(..)`, with the
   rules above, plus name-clash fixes for hub mode. Convergence test across
   in-process libraries.
3. **Protocol.** `/sync/*` endpoints, the token, the sync client in
   `kura-core` (reqwest), `kura sync` commands. Two Linux libraries syncing for
   real.
4. **iOS.** `kura-ffi` with uniffi, an Xcode project with the app and share
   extension in an App Group, on-demand files and "Keep offline".
5. **Polish.** Background refresh, Mac Settings for the hub address and token
   (with a QR code to join from the phone), per-device tokens, iMessage
   extension.

Steps 1 to 3 are all Rust and can be built and tested on Linux.

## Open questions

- Should the Mac app also work as a plain device of a separate hub (a NAS), or
  is "the Mac is the hub" enough for v1?
- OCR: if the phone and the Mac both read the same image, the newer reading
  wins. Should a better engine beat a newer one instead?
- How many files should the phone keep offline by default: everything, or
  recent plus pinned?
- Should captions stay out of `/events` details (as today) even though ops now
  carry the text?
