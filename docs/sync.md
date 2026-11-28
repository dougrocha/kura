# Sync (MVP)

Status: **spec, not built yet.**

This replaces the first design (per-field timestamps, soft deletes, merge rules
on every device). That version is in git history at `8964190`, if it's ever
needed.

## What the MVP does

- Every device keeps a full library and works with no network: browse, search,
  add, tag, rename, delete, copy.
- One **hub** holds the main copy: normally the Mac app's own server, started
  with sync on. Edits made on the Mac (in the app, the CLI or the TUI) go
  straight into it.
- Other libraries are **devices**: a Linux machine now, the iPhone later, with
  the same protocol.
- A sync **round**: send my edits to the hub, then fetch what changed since
  last time.

## The rules

1. **An image is its hash.** The same meme added on two devices is one image.
   Its tags are combined, and the name it already has is kept.
2. **Names are labels, not IDs.** Two images can share a name. A command given a
   name that matches several images asks for the hash (an 8-character prefix is
   enough).
3. **The hub decides.** Devices send edits as requests ("rename to X", "add tag
   Y"). The hub applies them in the order they arrive and sends back the result.
   When two devices change the same field of the same image (its name, one tag,
   one caption), **the edit that reaches the hub last wins**.
4. **Deletes are real.** Delete removes the image, and untag removes the tag
   row. Nothing is soft-deleted. An edit to an image the hub no longer has is
   dropped. Adding the same bytes again brings the image back as a new image.
5. **Devices don't merge.** For every image that changed, the hub sends its
   current version, or says it's gone. A device overwrites its copy, then
   reapplies any of its own edits the hub hasn't seen yet.

### Why that's enough

Every device ends up with exactly the hub's version of each image, because it
takes that version rather than working one out. No clocks are involved, so a
wrong clock can't reorder anything, and nothing needs to be remembered about
deleted images or tags.

### What can be lost

- An edit that lost a same-field race (rule 3). The hub's change log still
  records it (for example, the losing name of a rename) until the log is trimmed.
- An edit to an image someone deleted elsewhere (rule 4).

Sync never loses an image or its file unless someone deleted it.

### Known tradeoff

"Last to reach the hub wins" means a rename made offline a week ago, synced
today, overwrites a rename from yesterday. That's fine for a personal library.
If it ever bites, the old design in git history shows the upgrade:
per-field timestamps.

## Flow: one round (device)

```mermaid
flowchart TD
    start([round starts]) --> lock{take sync.lock}
    lock -- another process has it --> skip([skip])
    lock -- got it --> hello[GET /sync/hello]
    hello -- unreachable --> backoff([Backoff])
    hello -- 401 or other protocol --> stop([Stopped])
    hello -- ok --> files{pending adds?}
    files -- yes --> up[HEAD, then PUT /sync/files/hash if missing] --> push
    files -- no --> push{pending edits?}
    push -- yes --> send[POST /sync/push, up to 500]
    send -- ok --> take1[overwrite the returned images, drop those edits from the outbox] --> push
    push -- no --> pull[GET /sync/pull?after=cursor]
    pull -- resync --> snap[GET /sync/snapshot, replace the library] --> again
    pull -- page --> take2[overwrite those images, move the cursor: one transaction] --> again
    again[reapply edits still in the outbox] --> more{through < head?}
    more -- yes --> pull
    more -- no --> dl[download files of new images] --> done([Idle])
```

Edits made *during* a round stay in the outbox and are reapplied after each
overwrite, so they don't flicker back. The next round sends them.

## Flow: the hub applies one pushed edit

```mermaid
flowchart TD
    op([pushed edit]) --> dup{number at or below this device's last applied edit?}
    dup -- yes --> skip([Duplicate: skip, a retried batch])
    dup -- no --> exists{image exists, or this is an add?}
    exists -- no --> drop([Dropped: image was deleted])
    exists -- yes --> apply[apply it, like a local edit] --> log[write a changes row, even if nothing changed]
    log --> reply([reply with the image's current version, or gone])
```

The `changes` row is written even when nothing changed (an add of an image the
hub already has), so the image is in this device's reply and its next pull.
Otherwise the device could keep a name the hub never took.

## State charts

### An edit in a device's outbox

```mermaid
stateDiagram-v2
    [*] --> Pending: local edit
    Pending --> Sending: in a push batch
    Sending --> Done: hub replied (applied, dropped or duplicate)
    Sending --> Pending: network error, retried next round
    Done --> [*]: removed from the outbox
```

### The sync engine

```mermaid
stateDiagram-v2
    [*] --> NotJoined
    NotJoined --> Idle: join
    Idle --> Running: trigger
    Running --> Idle: round done
    Running --> Backoff: hub unreachable
    Backoff --> Running: timer or network back
    Running --> Stopped: bad token or protocol
    Stopped --> Idle: fixed
    Idle --> NotJoined: leave
```

Triggers: launch, a local edit (debounced 2 s), coming to the foreground, and
every 5 minutes while open. A trigger during a round runs one more round
afterwards. Backoff doubles from 5 s to 5 min.

## Data changes

Migration `0005_sync.sql`. Small on purpose:

```sql
-- Names become labels.
DROP INDEX images_name_unique;
CREATE INDEX images_name ON images(name COLLATE NOCASE);

-- Per-library settings: device_id, hub_url, pulled_through.
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;

-- Devices: edits the hub hasn't confirmed. n orders them and numbers them.
CREATE TABLE outbox (
    n          INTEGER PRIMARY KEY AUTOINCREMENT,
    image_hash TEXT NOT NULL,
    edit       TEXT NOT NULL            -- JSON Edit
);

-- Hub: the last edit applied from each device, so a retried batch is skipped.
CREATE TABLE devices (
    device_id TEXT PRIMARY KEY,
    last_n    INTEGER NOT NULL,
    last_seen TEXT NOT NULL
) WITHOUT ROWID;
```

`images`, `tags`, `captions` and `changes` keep their shape. The hub's
`changes` table *is* the pull feed: "images changed since seq N" is the
distinct `image_hash` of rows after N. The existing trim (`sweep`, last 10,000
rows) and `WatchEvent::Resync` already cover a device that fell too far behind.

## Names become labels (do this first)

Useful even without sync, and it removes the only conflict that involves more
than one image.

- `add` and `rename` no longer fail with `NameTaken`. A name derived from the
  file name no longer gets a `-2` suffix.
- Looking up by name: no match is `NotFound`, one match is that image, several
  is a new `Error::AmbiguousName { name, matches }` (HTTP 409,
  `name_ambiguous`), listing the hashes.
- `ImageRef` also accepts a hash prefix of 8 or more hex characters (ambiguous
  prefixes get the same error).
- `GET /images/{name}` redirects only when exactly one image has the name.
- Affected now: `kura-core/src/store/mod.rs` (`name_taken`, `name_error`),
  `kura-core/src/library.rs` (the suffix loop in `add`), `kura-core/src/error.rs`,
  `kura-server/src/routes.rs:120`, the tests at `kura-core/tests/library.rs:65`
  and `kura-server/tests/api.rs:89`, and the `name_taken` handling in
  `mac/Sources/Kura/KuraClient.swift`.

## Protocol

All `/sync/*` routes need `Authorization: Bearer <token>`. The token is
`sync.token` in the config file, made by `kura sync init`. The hub stays on
`127.0.0.1` unless `--bind` says otherwise; the recommended setup is the Mac's
Tailscale address.

| Method | Path | Does |
| --- | --- | --- |
| `GET` | `/sync/hello` | `{protocol, head}` |
| `HEAD` | `/sync/files/{hash}` | 200 if the hub has the bytes, 404 if not |
| `PUT` | `/sync/files/{hash}` | Upload bytes; refused unless they hash to `{hash}` |
| `POST` | `/sync/push` | `{device, edits: [{n, image, edit}]}` → `{applied, dropped, duplicate, images: [ImageState]}` |
| `GET` | `/sync/pull?after=N` | `{images: [ImageState], through, head}` or `{resync: true}` |
| `GET` | `/sync/snapshot` | `{through, images: [ImageState]}` |

`ImageState` is either the image's current version, or `{hash, gone: true}`:

```json
{ "hash": "…", "name": "cat jam", "ext": "gif", "created_at": "…",
  "tags": ["music", "reaction"],
  "captions": { "ocr": { "text": "…", "engine": "apple-vision" }, "manual": null } }
```

- Push is in outbox order. An add whose file the hub doesn't have fails the
  batch with `missing_file`; the device uploads it and pushes again.
- Pull pages by `changes` seq (500 rows a page) and returns the *current*
  version of each image in the page. An image may be sent again in a later page;
  overwriting it twice is harmless.
- On `resync`, the device replaces its whole library with the snapshot in one
  transaction, except images with an add still in its outbox, then reapplies the
  outbox.

## Types (sketch)

```rust
/// 16 random bytes, made once per library, kept in `meta`.
pub struct DeviceId([u8; 16]);

/// What a device asks the hub to do. Same shape as the local edit methods.
pub enum Edit {
    Add { name: ImageName, extension: String, created_at: Timestamp, tags: Vec<Tag> },
    Rename { name: ImageName },
    Tag { tag: Tag },
    Untag { tag: Tag },
    Caption(CaptionEdit),
    Delete,
}

/// One outbox row.
pub struct Pending { pub n: u64, pub image: ImageHash, pub edit: Edit }

/// What the hub did with a pushed edit.
pub enum PushResult { Applied, Dropped, Duplicate }

/// An image as the hub has it now.
pub enum ImageState {
    Present(Image),   // existing type: name, tags, captions, extension, created_at
    Gone(ImageHash),
}

pub struct PullPage { pub images: Vec<ImageState>, pub through: ChangeSeq, pub head: ChangeSeq }

pub enum SyncStatus { NotJoined, Idle, Running, Backoff { retry_in: Duration }, Stopped(String) }
```

## Functions (sketch)

```rust
impl Library {
    // Shared: every local edit records itself in the outbox when the library is a device.
    // (rename, tag, untag, delete, set_caption and add keep their signatures.)

    // Hub
    pub async fn apply_pushed(&self, device: DeviceId, edits: &[Pending]) -> Result<(Vec<PushResult>, Vec<ImageState>)>;
    pub async fn changed_since(&self, after: ChangeSeq, limit: u32) -> Result<Option<PullPage>>; // None: resync
    pub async fn snapshot(&self) -> Result<(ChangeSeq, Vec<ImageState>)>;
    pub async fn put_file(&self, hash: &ImageHash, source: Source) -> Result<()>;
    pub async fn has_file(&self, hash: &ImageHash) -> Result<bool>;

    // Device
    pub async fn outbox(&self, limit: u32) -> Result<Vec<Pending>>;
    pub async fn take_hub_states(&self, states: &[ImageState], confirmed: &[u64], cursor: Option<ChangeSeq>) -> Result<()>;
    pub async fn replace_with_snapshot(&self, through: ChangeSeq, images: &[ImageState]) -> Result<()>;
    pub async fn join(&self, hub: Url, token: SyncToken) -> Result<()>;
    pub async fn leave(&self) -> Result<()>;
}

impl Syncer {
    pub fn new(library: Library) -> Result<Self, SyncError>;  // reads hub and token from meta and config
    pub async fn round(&self) -> Result<RoundReport, SyncError>;
    pub fn poke(&self);
    pub fn status(&self) -> SyncStatus;
}
```

`take_hub_states` does one transaction: overwrite those images, drop the
`confirmed` outbox rows, move the cursor if given, then reapply what's left in
the outbox.

## Build order

1. **Names become labels.** Standalone; worth shipping on its own.
2. **Outbox and hub bookkeeping.** Migration `0005`. Local edits on a device
   write an outbox row in the same transaction.
3. **Protocol.** `/sync/*`, the token, `Syncer`, and `kura sync init | join |
   now | status`. Tests: a hub and two device libraries in one process, plus a
   convergence test (random edits on random devices, random round timing,
   dropped replies) that checks every library ends up equal to the hub.
4. **Mac app.** A setting to turn sync on, with the bind address and token.
5. **iPhone.** Its own spec: `kura-core` through uniffi, the app, the share
   extension. The MVP downloads every file.

## Not in the MVP

Downloading files only when needed, "keep offline" choices, background
refresh, per-device tokens, a history view of lost edits, the iMessage
extension, and syncing without a hub.
