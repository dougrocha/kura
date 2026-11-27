# Sync: charts, types and functions

Companion to [`sync.md`](sync.md), which explains the *why*. This page is
the *how*: the flow of a sync round and of a merge, the states each piece moves
through, and the Rust types and signatures to build.

Status: **design.** Signatures are a sketch; names may change during the build.

## Flow charts

### 1. A sync round (device)

One round runs at a time per library (`sync.lock`). Every arrow out of a
network call that ends in a stop leaves the library consistent: each step
commits on its own.

```mermaid
flowchart TD
    start([round starts]) --> lock{take sync.lock}
    lock -- held by another process --> skip([skip: that round covers it])
    lock -- got it --> hello[GET /sync/hello]
    hello -- network error --> offline([Backoff: retry later])
    hello -- 401 --> unauth([Stopped: Unauthorized])
    hello -- other protocol --> ver([Stopped: VersionMismatch])
    hello -- ok --> observe[observe the hub's clock]

    observe --> files{own adds the hub lacks?}
    files -- yes --> head[HEAD /sync/files/hash]
    head -- 200 --> files
    head -- 404 --> put[PUT /sync/files/hash] --> files

    files -- no --> unp{unpushed ops?}
    unp -- yes --> push[POST /sync/push, up to 500 ops]
    push -- merged --> mark[mark_pushed] --> unp
    push -- missing_file --> put2[PUT that file] --> push
    push -- clock_skew --> skew([Stopped: ClockSkew])

    unp -- no --> pull[GET /sync/pull?after=pulled_through]
    pull -- resync --> snap[GET /sync/snapshot] --> msnap[merge_snapshot, cursor = snapshot.through] --> pull
    pull -- page --> mp[merge_pulled: merge and move the cursor in one transaction]
    mp --> more{through < head?}
    more -- yes --> pull
    more -- no --> dl{file policy}
    dl -- All --> fetch[download every remote file]
    dl -- OnDemand --> keep[download what Keep offline asks for]
    fetch --> done([Idle: RoundReport])
    keep --> done
```

### 2. Merging one op

The same function runs on the hub (for pushed ops) and on devices (for pulled
ops and snapshots). Only the hub fixes name clashes.

```mermaid
flowchart TD
    op([incoming op]) --> seen{stamp already in ops?}
    seen -- yes --> dup([Duplicate: nothing])
    seen -- no --> obs[clock.observe stamp] --> log[append to ops]
    log --> known{image row exists?}

    known -- no --> add1{kind = add?}
    add1 -- no --> park([Parked: stays in ops, replayed when the add arrives])
    add1 -- yes --> create[create the image row] --> cmp

    known -- yes --> dead{deleted_stamp set?}
    dead -- no --> cmp
    dead -- yes --> add2{add newer than the delete?}
    add2 -- no --> ign([Ignored: delete wins])
    add2 -- yes --> revive[clear deleted_stamp, drop tags and captions older than the delete, replay newer logged ops] --> cmp

    cmp{op stamp newer than the field's stamp?}
    cmp -- no --> older([Ignored: older])
    cmp -- yes --> write[write value and stamp]
    write --> hub{hub, and a name changed?}
    hub -- no --> applied([Applied])
    hub -- yes --> clash{another live image has this name?}
    clash -- no --> applied
    clash -- yes --> fix[newer name_stamp loses: first free name-N, logged as a rename with the hub's stamp] --> applied
```

### 3. A local edit

Local edits go through the same merge code as synced ones, with a fresh stamp.
There's one way to change the library, not two.

```mermaid
flowchart LR
    call([Library::rename]) --> tx[begin_write] --> stamp[tx.next_stamp]
    stamp --> check{name free?}
    check -- no --> err([Error: NameTaken])
    check -- yes --> apply[tx.apply: the same merge_* calls] --> log[log op, pushed = 0 on a device, 1 on the hub]
    log --> commit[commit] --> notify[wake feeds, schedule a sync in 2 s]
```

### 4. Device and hub, one round

```mermaid
sequenceDiagram
    participant D as Device library
    participant S as Syncer
    participant H as Hub (kura-server --sync)
    S->>H: GET /sync/hello
    H-->>S: protocol, hub id, now_ms, head
    S->>D: files_to_upload()
    loop each file
        S->>H: HEAD /sync/files/{hash}
        H-->>S: 404
        S->>H: PUT /sync/files/{hash} (bytes)
    end
    S->>D: unpushed(500)
    S->>H: POST /sync/push {device, ops}
    H->>H: merge(ops, Role::Hub), name fixes
    H-->>S: merged, fixes
    S->>D: mark_pushed(stamps)
    loop until through = head
        S->>H: GET /sync/pull?after=N
        H-->>S: ops, through, head
        S->>D: merge_pulled(page)
    end
```

## State charts

### Image

```mermaid
stateDiagram-v2
    [*] --> Live: add
    Live --> Live: rename, tag, untag, caption (newer stamp wins)
    Live --> Deleted: delete
    Deleted --> Deleted: any edit, or an add older than the delete (ignored)
    Deleted --> Live: add newer than the delete
```

`Deleted` is the row with `deleted_stamp` set. It's kept forever in v1, so an
old device can never bring an image back by accident.

### Image file (per device)

```mermaid
stateDiagram-v2
    [*] --> Local: own add, or pulled add with policy All
    [*] --> Remote: pulled add with policy OnDemand (phone)
    Remote --> Downloading: open, copy, or Keep offline
    Downloading --> Local: bytes hash to the image's hash
    Downloading --> Remote: failed or wrong hash
    Local --> Remote: evict (phone; never an own add the hub lacks)
    Local --> [*]: image deleted
    Remote --> [*]: image deleted
```

### Tag on an image

```mermaid
stateDiagram-v2
    [*] --> Present: tag, or listed in the add
    Present --> Removed: untag, newer stamp
    Removed --> Present: tag, newer stamp
    Present --> Present: older untag (ignored)
    Removed --> Removed: older tag (ignored)
```

Captions work the same way, with `Set` and `Cleared` in place of `Present` and
`Removed`, separately for `ocr` and `manual`.

### Op (on a device)

```mermaid
stateDiagram-v2
    [*] --> Pending: local edit (pushed = 0)
    [*] --> FromHub: pulled (pushed = 1)
    Pending --> InFlight: in a push batch
    InFlight --> Pushed: hub answered merged
    InFlight --> Pending: network error (retrying is safe)
    InFlight --> NeedsFile: missing_file
    NeedsFile --> Pending: file uploaded
    Pushed --> Trimmed: past the keep window
    FromHub --> Trimmed: past the keep window
    Trimmed --> [*]
```

`InFlight` and `NeedsFile` exist only in memory during a round. On disk an op
is either `pushed = 0` or `pushed = 1`.

### Sync engine

```mermaid
stateDiagram-v2
    [*] --> NotJoined
    NotJoined --> Idle: join
    Idle --> Running: trigger
    state Running {
        [*] --> Hello
        Hello --> Uploading
        Uploading --> Pushing
        Pushing --> Uploading: missing_file
        Pushing --> Pulling
        Pulling --> Resyncing: resync
        Resyncing --> Pulling
        Pulling --> Downloading: through = head
        Downloading --> [*]
    }
    Running --> Idle: round done
    Running --> Backoff: offline or 5xx
    Backoff --> Running: timer, or network back
    Running --> Stopped: unauthorized, clock_skew, version mismatch
    Stopped --> Idle: user fixed it
    Idle --> NotJoined: leave
```

Triggers: launch, return to foreground, a local edit (debounced 2 s), an
`/events` message from the hub, a background refresh, and a 5-minute timer
while open. A trigger during a round sets a `dirty` flag, and the engine runs
one more round when this one ends. Backoff doubles from 5 s to 5 min.

## Types

### Where things live

| Module | Holds |
| --- | --- |
| `kura-core/src/sync/clock.rs` | `DeviceId`, `Stamp`, `Clock` |
| `kura-core/src/sync/op.rs` | `Op`, `Edit`, `CaptionOp`, `LoggedOp`, `OpPage` |
| `kura-core/src/sync/merge.rs` | `Role`, `MergeOutcome`, `MergeReport`, `Snapshot` and its rows |
| `kura-core/src/sync/client.rs` | `HubConfig`, `SyncToken`, `SyncClient`, `PullOutcome`, `PushOutcome` |
| `kura-core/src/sync/engine.rs` | `Syncer`, `FilePolicy`, `SyncStatus`, `Phase`, `RoundReport`, `SyncError` |
| `kura-core/src/store/mod.rs` | new `WriteTx` methods (merge primitives) |
| `kura-server/src/sync.rs` | `/sync/*` routes and the token middleware |
| `kura-server/src/wire.rs` | JSON shapes for `/sync/*` |
| `kura-ffi/` (new crate) | uniffi exports for the iPhone app |

### Clock

```rust
/// 16 random bytes, made once per library and kept in `meta`.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DeviceId([u8; 16]);

impl DeviceId {
    pub fn random() -> Self;
    pub fn to_hex(&self) -> String;
    pub fn parse(s: &str) -> Result<Self, InvalidInput>;
}

/// A hybrid logical clock reading. Unique per edit; ordered the same way on
/// every device. Also the op's global ID.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Stamp {
    pub wall_ms: u64,
    pub counter: u32,
    pub device: DeviceId,
}

impl Ord for Stamp; // (wall_ms, counter, device)

impl Stamp {
    /// `{wall_ms:016x}-{counter:08x}-{device}`: text order equals stamp order.
    pub fn encode(&self) -> String;
    pub fn parse(s: &str) -> Result<Self, InvalidInput>;
}

/// The clock itself. Lives in `meta.hlc_last` and is only read and written
/// inside a write transaction, so the CLI, the server and the app (separate
/// processes on one library) never hand out the same stamp.
pub(crate) struct Clock {
    device: DeviceId,
    last: Stamp,
}

impl Clock {
    /// The next stamp: `max(now, last.wall_ms)`, bumping `counter` on a tie.
    pub(crate) fn tick(&mut self, now_ms: u64) -> Stamp;
    /// Move forward past a stamp seen from another device.
    pub(crate) fn observe(&mut self, seen: &Stamp);
}

/// Stamps further ahead of the hub's clock than this are refused.
pub const MAX_CLOCK_SKEW: Duration = Duration::from_secs(60 * 60);
```

### Ops

```rust
/// One edit to one image, as it travels between libraries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Op {
    pub stamp: Stamp,
    pub image: ImageHash,
    pub edit: Edit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum Edit {
    Add {
        name: ImageName,
        extension: String,
        created_at: Timestamp,
        tags: Vec<Tag>,
    },
    Rename { name: ImageName },
    Tag { tag: Tag },
    Untag { tag: Tag },
    Caption(CaptionOp),
    Delete,
}

/// Mirrors today's `CaptionEdit`, minus the `Ocr`/`Manual` split that
/// `Reading` already carries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CaptionOp {
    Set(Reading),
    Clear(CaptionSource),
}

/// An op with its place in this library's log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoggedOp {
    pub seq: ChangeSeq,
    pub op: Op,
}

/// A page of the log, for `/sync/pull`.
#[derive(Debug, Clone)]
pub struct OpPage {
    pub ops: Vec<LoggedOp>,
    /// The last seq looked at; the next pull starts after it.
    pub through: ChangeSeq,
    /// The newest seq when the page was read.
    pub head: ChangeSeq,
}
```

`ChangeSeq` and `Change` stay as they are. `Change` becomes a view of an
`Op` for `/events` (kind, image, detail), so the feed doesn't change.

### Merge

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    /// Orders ops, and fixes name clashes by logging renames of its own.
    Hub,
    /// Applies what it's given; checks name uniqueness once per batch.
    Device,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MergeOutcome {
    Applied,
    Duplicate,
    /// Older than the stored value.
    Older,
    /// The image is deleted, and this isn't a newer add.
    Deleted,
    /// No such image yet. Kept in `ops`, replayed when the add arrives.
    Parked,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MergeReport {
    pub applied: u32,
    pub duplicate: u32,
    pub older: u32,
    pub deleted: u32,
    pub parked: u32,
    /// Renames the hub made to fix name clashes (hub only).
    pub fixes: Vec<Op>,
    /// Images whose files this library doesn't have yet.
    pub files_needed: Vec<ImageHash>,
}

/// The whole merged state with stamps, tombstones included. Merged row by
/// row with the same rules as ops, so it's safe with unpushed local edits.
#[derive(Debug, Clone)]
pub struct Snapshot {
    pub through: ChangeSeq,
    pub images: Vec<ImageRow>,
    pub tags: Vec<TagRow>,
    pub captions: Vec<CaptionRow>,
}

#[derive(Debug, Clone)]
pub struct ImageRow {
    pub hash: ImageHash,
    pub extension: String,
    pub created_at: Timestamp,
    pub added: Stamp,
    pub name: ImageName,
    pub name_stamp: Stamp,
    pub deleted: Option<Stamp>,
}

#[derive(Debug, Clone)]
pub struct TagRow {
    pub image: ImageHash,
    pub tag: Tag,
    pub present: bool,
    pub stamp: Stamp,
}

#[derive(Debug, Clone)]
pub struct CaptionRow {
    pub image: ImageHash,
    pub source: CaptionSource,
    /// `None`: cleared.
    pub reading: Option<Reading>,
    pub stamp: Stamp,
}
```

### Files

```rust
/// Whether this device has an image's bytes. Added to `Image`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileState {
    Local,
    /// Known, not downloaded (the phone's default).
    Remote,
}

pub enum FilePolicy {
    /// Mac and Linux: download every file during the round.
    All,
    /// iPhone: download on use, plus what `KeepOffline` asks for.
    OnDemand(KeepOffline),
}

pub enum KeepOffline {
    Everything,
    Tagged(Vec<Tag>),
    /// Only images opened recently, up to this many bytes.
    Recent { max_bytes: u64 },
    Nothing,
}
```

### Client and engine

```rust
pub struct HubConfig {
    pub url: Url,
    pub token: SyncToken,
}

/// The shared secret. `Debug` prints `SyncToken(..)`, never the value.
#[derive(Clone)]
pub struct SyncToken(String);

impl SyncToken {
    pub fn generate() -> Self; // 32 random bytes, base64url
    pub fn parse(s: &str) -> Result<Self, InvalidInput>;
}

/// HTTP calls to a hub. No state beyond the connection pool.
pub struct SyncClient {
    http: reqwest::Client,
    hub: HubConfig,
}

pub enum PushOutcome {
    Merged { fixes: u32 },
    MissingFile(ImageHash),
    ClockSkew { hub_now_ms: u64 },
}

pub enum PullOutcome {
    Page(OpPage),
    /// `after` is older than the hub's log: fetch a snapshot.
    Resync,
}

/// Runs rounds for one library. Cheap to clone; one round at a time.
#[derive(Clone)]
pub struct Syncer {
    inner: Arc<SyncerInner>, // Library, SyncClient, FilePolicy, status, dirty flag
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyncStatus {
    NotJoined,
    Idle { last: Option<RoundReport> },
    Running(Phase),
    Backoff { until: Timestamp, reason: String },
    Stopped(StopReason),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase { Hello, Uploading, Pushing, Pulling, Resyncing, Downloading }

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StopReason {
    Unauthorized,
    ClockSkew { hub_now_ms: u64 },
    VersionMismatch { hub: u32, ours: u32 },
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RoundReport {
    pub uploaded: u32,
    pub pushed: u32,
    pub pulled: u32,
    pub resynced: bool,
    pub downloaded: u32,
    pub through: ChangeSeq,
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum SyncError {
    #[error("can't reach the hub")]
    Offline(#[source] reqwest::Error),
    #[error("the hub refused the token")]
    Unauthorized,
    #[error("this device's clock is too far ahead of the hub's")]
    ClockSkew { hub_now_ms: u64 },
    #[error("the hub speaks sync protocol {hub}, this build speaks {ours}")]
    VersionMismatch { hub: u32, ours: u32 },
    #[error("the hub sent something unexpected: {0}")]
    Protocol(String),
    #[error(transparent)]
    Library(#[from] crate::Error),
}

/// Sync protocol version, sent in `/sync/hello`.
pub const PROTOCOL: u32 = 1;
```

## Functions

### `Library` (public, `kura-core`)

The existing edit methods keep their signatures. Inside, each one becomes
"take a stamp, build an `Op`, `tx.apply` it", so local and synced edits share
one code path.

```rust
impl Library {
    // ---- identity and state
    pub async fn device_id(&self) -> Result<DeviceId>;
    pub async fn sync_state(&self) -> Result<SyncState>; // hub, cursor, unpushed count, remote files

    // ---- hub side
    /// Merge pushed ops, in order, in one transaction.
    pub async fn merge(&self, ops: &[Op], role: Role) -> Result<MergeReport>;
    /// Log page for `/sync/pull`. `None` when `after` is older than the log.
    pub async fn ops_after(&self, after: ChangeSeq, limit: u32) -> Result<Option<OpPage>>;
    pub async fn snapshot(&self) -> Result<Snapshot>;
    /// Store uploaded bytes for an image the hub may not know yet.
    /// Fails unless the bytes hash to `hash`.
    pub async fn put_file(&self, hash: &ImageHash, source: Source) -> Result<()>;
    pub async fn has_file(&self, hash: &ImageHash) -> Result<bool>;

    // ---- device side
    /// Ops not yet accepted by the hub, oldest first.
    pub async fn unpushed(&self, limit: u32) -> Result<Vec<Op>>;
    pub async fn mark_pushed(&self, stamps: &[Stamp]) -> Result<()>;
    /// Own adds whose files the hub may lack (adds not yet pushed).
    pub async fn files_to_upload(&self) -> Result<Vec<ImageHash>>;
    /// Merge a pulled page and move `pulled_through`, in one transaction.
    pub async fn merge_pulled(&self, page: &OpPage) -> Result<MergeReport>;
    /// Merge a snapshot and set `pulled_through = snapshot.through`.
    pub async fn merge_snapshot(&self, snapshot: &Snapshot) -> Result<MergeReport>;
    /// Turn a `Remote` image into `Local` (hash checked).
    pub async fn store_downloaded(&self, hash: &ImageHash, source: Source) -> Result<()>;
    /// Drop a `Local` file back to `Remote`. Refuses own unpushed adds.
    pub async fn evict(&self, hash: &ImageHash) -> Result<()>;

    // ---- setup
    pub async fn join(&self, hub: &HubConfig) -> Result<()>;
    pub async fn leave(&self) -> Result<()>;
    /// New device ID, for a library copied from another machine.
    pub async fn reset_device_id(&self) -> Result<DeviceId>;
}

pub struct SyncState {
    pub device: DeviceId,
    pub hub: Option<Url>,
    pub pulled_through: ChangeSeq,
    pub unpushed: u64,
    pub remote_files: u64,
}
```

### `WriteTx` (crate-private, `kura-core/src/store`)

The merge primitives. Each compares stamps and writes only when the incoming
one is newer.

```rust
pub(crate) enum FieldResult {
    Changed,
    Older,
    /// The image is deleted (and this isn't a reviving add).
    Deleted,
    /// No image row.
    Unknown,
}

impl WriteTx {
    // ---- clock and log
    pub(crate) async fn next_stamp(&mut self) -> Result<Stamp>;           // reads and writes meta.hlc_last
    pub(crate) async fn observe(&mut self, seen: &Stamp) -> Result<()>;
    /// Append to `ops`. `None` if the stamp is already there.
    pub(crate) async fn log_op(&mut self, op: &Op, pushed: bool) -> Result<Option<ChangeSeq>>;

    // ---- one op = log + the right primitives
    pub(crate) async fn apply(&mut self, op: &Op, role: Role) -> Result<MergeOutcome>;

    // ---- primitives (also used by merge_snapshot)
    pub(crate) async fn merge_add(&mut self, hash: &ImageHash, ext: &str, created_at: Timestamp, stamp: &Stamp) -> Result<FieldResult>;
    pub(crate) async fn merge_name(&mut self, hash: &ImageHash, name: &ImageName, stamp: &Stamp) -> Result<FieldResult>;
    pub(crate) async fn merge_tag(&mut self, hash: &ImageHash, tag: &Tag, present: bool, stamp: &Stamp) -> Result<FieldResult>;
    pub(crate) async fn merge_caption(&mut self, hash: &ImageHash, source: CaptionSource, reading: Option<&Reading>, stamp: &Stamp) -> Result<FieldResult>;
    pub(crate) async fn merge_delete(&mut self, hash: &ImageHash, stamp: &Stamp) -> Result<FieldResult>;

    // ---- revive and names
    /// Re-apply this image's logged ops newer than `after` (parked ops, or after a revive).
    pub(crate) async fn replay_image(&mut self, hash: &ImageHash, after: Option<&Stamp>) -> Result<()>;
    /// Live images sharing a name with another live image, case-insensitively.
    pub(crate) async fn name_clashes(&mut self) -> Result<Vec<(ImageHash, ImageName)>>;
    /// Hub: rename the newer of each clash to the first free `name-N`, as ops.
    pub(crate) async fn fix_name_clashes(&mut self) -> Result<Vec<Op>>;
}
```

### `SyncClient` and `Syncer`

```rust
impl SyncClient {
    pub fn new(hub: HubConfig) -> Result<Self, SyncError>;
    pub async fn hello(&self) -> Result<wire::Hello, SyncError>;
    pub async fn has_file(&self, hash: &ImageHash) -> Result<bool, SyncError>;
    pub async fn put_file(&self, file: ImageFile) -> Result<(), SyncError>;
    pub async fn push(&self, device: DeviceId, ops: &[Op]) -> Result<PushOutcome, SyncError>;
    pub async fn pull(&self, after: ChangeSeq, limit: u32) -> Result<PullOutcome, SyncError>;
    pub async fn snapshot(&self) -> Result<Snapshot, SyncError>;
    pub async fn download(&self, hash: &ImageHash) -> Result<Source, SyncError>;
}

impl Syncer {
    pub fn new(library: Library, hub: HubConfig, files: FilePolicy) -> Result<Self, SyncError>;
    /// One full round (flow chart 1). Waits if a round is already running.
    pub async fn round(&self) -> Result<RoundReport, SyncError>;
    /// Ask for a round soon; coalesces with one in progress (sets `dirty`).
    pub fn poke(&self);
    /// Run rounds on triggers and backoff until dropped (Mac, Linux, iOS foreground).
    pub async fn run(self, triggers: impl Stream<Item = ()> + Send + 'static);
    pub fn status(&self) -> SyncStatus;
    pub fn watch_status(&self) -> tokio::sync::watch::Receiver<SyncStatus>;
    /// Download one remote file now (opening or copying on the phone).
    pub async fn fetch_file(&self, hash: &ImageHash) -> Result<ImageFile, SyncError>;
}

/// One round at a time per library, across processes (app and share
/// extension, CLI and server): an advisory lock on `<library>/sync.lock`.
pub(crate) struct SyncLock(std::fs::File);

impl SyncLock {
    pub(crate) fn try_take(library_dir: &Path) -> Result<Option<Self>>;
}
```

### Server (`kura-server/src/sync.rs`)

```rust
pub(crate) fn router(lib: Library, token: SyncToken) -> Router;

/// Bearer check on every route once bound off loopback, and always on `/sync/*`.
/// Compares in constant time.
async fn require_token(State(token): State<SyncToken>, req: Request, next: Next) -> Response;

async fn hello(State(lib): State<Library>) -> ApiResult<Json<wire::Hello>>;
async fn has_file(State(lib): State<Library>, Path(hash): Path<String>) -> ApiResult<StatusCode>;
async fn put_file(State(lib): State<Library>, Path(hash): Path<String>, body: Body) -> ApiResult<StatusCode>;
async fn push(State(lib): State<Library>, JsonBody(body): JsonBody<wire::Push>) -> ApiResult<Json<wire::Pushed>>;
async fn pull(State(lib): State<Library>, Query(q): Query<wire::PullQuery>) -> ApiResult<Json<wire::Pulled>>;
async fn snapshot(State(lib): State<Library>) -> ApiResult<Json<wire::Snapshot>>;
```

### Wire (`kura-server/src/wire.rs`)

```rust
#[derive(Serialize, Deserialize)]
pub struct Hello { pub protocol: u32, pub hub: String, pub now_ms: u64, pub head: u64 }

#[derive(Serialize, Deserialize)]
pub struct Push { pub device: String, pub ops: Vec<WireOp> }

#[derive(Serialize, Deserialize)]
pub struct Pushed { pub merged: u32, pub fixes: u32 }

#[derive(Deserialize)]
pub struct PullQuery { pub after: u64, pub limit: Option<u32> }

#[derive(Serialize, Deserialize)]
#[serde(untagged)]
pub enum Pulled {
    Page { ops: Vec<WireLoggedOp>, through: u64, head: u64 },
    Resync { resync: bool }, // always true
}

#[derive(Serialize, Deserialize)]
pub struct WireOp {
    pub stamp: String,
    pub image: String,
    #[serde(flatten)]
    pub edit: WireEdit,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WireEdit {
    Add { name: String, ext: String, created_at: String, tags: Vec<String> },
    Rename { name: String },
    Tag { tag: String },
    Untag { tag: String },
    Caption { source: String, text: Option<String>, engine: Option<String> },
    Delete,
}

#[derive(Serialize, Deserialize)]
pub struct WireLoggedOp { pub seq: u64, #[serde(flatten)] pub op: WireOp }
```

New `ErrorBody` codes: `unauthorized`, `missing_file` (with `hash`),
`clock_skew` (with `hub_now_ms`), `protocol_version`, `hash_mismatch`.

### iPhone bindings (`kura-ffi`, uniffi)

```rust
#[derive(uniffi::Object)]
pub struct KuraLibrary {
    lib: Library,
    syncer: Mutex<Option<Syncer>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl KuraLibrary {
    #[uniffi::constructor]
    pub async fn open(dir: String) -> Result<Arc<Self>, FfiError>;

    pub async fn search(&self, query: String) -> Result<Vec<FfiImage>, FfiError>;
    pub async fn add_file(&self, path: String, name: Option<String>, tags: Vec<String>) -> Result<FfiImage, FfiError>;
    pub async fn rename(&self, hash: String, name: String) -> Result<FfiImage, FfiError>;
    pub async fn tag(&self, hash: String, tag: String) -> Result<FfiImage, FfiError>;
    pub async fn untag(&self, hash: String, tag: String) -> Result<FfiImage, FfiError>;
    pub async fn delete(&self, hash: String) -> Result<(), FfiError>;
    pub async fn set_caption(&self, hash: String, text: Option<String>, ocr_engine: Option<String>) -> Result<FfiImage, FfiError>;
    /// A local path to the bytes, downloading first if the file is remote.
    pub async fn file_path(&self, hash: String) -> Result<String, FfiError>;

    pub async fn join(&self, hub_url: String, token: String) -> Result<(), FfiError>;
    pub async fn sync_now(&self) -> Result<FfiRoundReport, FfiError>;
    pub fn poke_sync(&self);
    pub fn sync_status(&self) -> FfiSyncStatus;
    pub fn watch(&self, listener: Arc<dyn ChangeListener>);
    /// Call when the app goes to the background (no locks held when suspended).
    pub async fn close(&self);
}

#[uniffi::export(with_foreign)]
pub trait ChangeListener: Send + Sync {
    fn library_changed(&self, seq: u64);
    fn sync_status_changed(&self, status: FfiSyncStatus);
}

#[derive(uniffi::Record)]
pub struct FfiImage {
    pub hash: String,
    pub name: String,
    pub tags: Vec<String>,
    pub extension: String,
    pub created_at_ms: i64,
    pub file_is_local: bool,
    pub caption: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiRoundReport { pub pushed: u32, pub pulled: u32, pub uploaded: u32, pub downloaded: u32 }

#[derive(uniffi::Enum)]
pub enum FfiSyncStatus { NotJoined, Idle, Running { phase: String }, Backoff { retry_in_s: u32 }, Stopped { reason: String } }

#[derive(Debug, uniffi::Error, thiserror::Error)]
pub enum FfiError {
    #[error("{0}")] NotFound(String),
    #[error("{0}")] Invalid(String),
    #[error("{0}")] NameTaken(String),
    #[error("{0}")] Offline(String),
    #[error("{0}")] Other(String),
}
```
