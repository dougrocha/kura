use std::{
    collections::{HashMap, HashSet},
    fmt, fs,
    future::Future,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use axum::{
    Extension, Json, Router,
    extract::{Request, State},
    http::{HeaderMap, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use futures::{StreamExt, stream::FuturesUnordered};
use jiff::Timestamp;
use kura_core::{ImageHash, Library, Problem, PullReply, PullReport, PullRequest};
use tokio::{
    net::TcpListener,
    sync::{Notify, broadcast, broadcast::error::RecvError, watch},
    task::AbortHandle,
};

use crate::{
    HttpPeer, SYNC_PORT, control,
    device::{self, Blocked, Device, Fingerprint, PairedDevice, SyncedAt, SyncedStamps},
    discover::{self, Discovery},
    error::{ApiError, ApiResult, blocking},
    extract::{Json as JsonBody, Path},
    file,
    pair::{self, Pairing},
    peer::{Bind, Greeting, Peers},
    tailnet::{self, Link, Node, NodeId, Route, Tailnet},
    tls::{self, Caller},
};

pub const DEFAULT_BIND: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), SYNC_PORT);
pub const DEFAULT_PULL_INTERVAL: Duration = Duration::from_secs(60);

pub(crate) const FIND_TIMEOUT: Duration = Duration::from_secs(3);
const PULLS_AT_ONCE: usize = 8;
const MAX_BACKOFF: Duration = Duration::from_secs(15 * 60);
const MAX_ROUND_WAIT: Duration = Duration::from_secs(30);
const EDIT_BURST: Duration = Duration::from_millis(50);
const EDITS_CHECKED_EVERY: Duration = Duration::from_millis(250);
const POKE_RETRIED_AFTER: Duration = Duration::from_secs(1);
const STAMP_WRITTEN_EVERY: jiff::SignedDuration = jiff::SignedDuration::from_secs(60);

pub struct Context {
    pub(crate) device: Arc<Device>,
    pub(crate) link: Link,
    pub(crate) status: SyncStatus,
    pub(crate) discovery: Discovery,
    pub(crate) pairing: Pairing,
    pub(crate) peers: Peers,
}

impl Context {
    pub fn new(device: Arc<Device>, link: Link, status: SyncStatus, discovery: Discovery) -> Arc<Self> {
        let pairing = Pairing::new(device.clone());
        Arc::new(Self { device, link, status, discovery, pairing, peers: Peers::default() })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyncEvent {
    Synced { device: String, edits: u64, files: u64 },
    Failing { device: String, why: String, unreachable: bool },
    Recovered { device: String },
    Joined { device: String },
    TailscaleOff { why: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlOn {
    #[cfg(unix)]
    Socket,
    /// A port on 127.0.0.1 that answers only requests that bear a random token,
    /// for the iPhone app: its container's paths are longer than a socket's
    /// path may be (104 bytes).
    Loopback,
}

impl Default for ControlOn {
    fn default() -> Self {
        #[cfg(unix)]
        return Self::Socket;
        #[cfg(not(unix))]
        return Self::Loopback;
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlAddress {
    #[cfg(unix)]
    Socket(PathBuf),
    Loopback {
        token: String,
        port: u16,
    },
}

impl fmt::Display for ControlAddress {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            #[cfg(unix)]
            Self::Socket(path) => write!(f, "{}", path.display()),
            Self::Loopback { token, port } => write!(f, "tcp://{token}@127.0.0.1:{port}"),
        }
    }
}

enum Claim {
    #[cfg(unix)]
    Socket(PathBuf, FileId),
    Published(PathBuf, String),
}

impl Claim {
    fn release(&self) {
        let (path, ours) = match self {
            #[cfg(unix)]
            Self::Socket(path, claimed) => (path, file_id(path).is_ok_and(|now| now == *claimed)),
            Self::Published(path, address) => (path, fs::read_to_string(path).is_ok_and(|now| now == *address)),
        };
        if ours {
            let _ = fs::remove_file(path);
        }
    }
}

pub struct Syncing {
    pub address: SocketAddr,
    pub control: ControlAddress,
    claim: Claim,
    ctx: Arc<Context>,
    events: broadcast::Receiver<SyncEvent>,
    tasks: Vec<AbortHandle>,
    not_announced: Option<String>,
}

impl Syncing {
    pub fn name(&self) -> &str {
        self.ctx.device.key.name()
    }

    pub fn short(&self) -> String {
        self.ctx.device.key.fingerprint().short()
    }

    pub fn device(&self) -> &Arc<Device> {
        &self.ctx.device
    }

    pub fn not_announced(&self) -> Option<&str> {
        self.not_announced.as_deref()
    }

    pub fn status(&self) -> &SyncStatus {
        &self.ctx.status
    }

    pub async fn next_event(&mut self) -> Option<SyncEvent> {
        loop {
            match self.events.recv().await {
                Ok(event) => return Some(event),
                Err(RecvError::Lagged(_)) => {}
                Err(RecvError::Closed) => return None,
            }
        }
    }
}

impl Drop for Syncing {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
        self.claim.release();
    }
}

#[cfg(unix)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileId {
    dev: u64,
    ino: u64,
}

#[cfg(unix)]
fn file_id(path: &std::path::Path) -> io::Result<FileId> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::symlink_metadata(path)?;
    Ok(FileId { dev: meta.dev(), ino: meta.ino() })
}

pub async fn start(
    library: Library,
    device_dir: &std::path::Path,
    bind: SocketAddr,
    every: Duration,
    link: Link,
    control_on: ControlOn,
) -> kura_core::Result<Syncing> {
    let device = Arc::new(Device::open(device_dir)?);
    let (discovery, refused) = if bind.ip().is_loopback() {
        (Discovery::Off, None)
    } else {
        match Discovery::shared().await {
            Ok(discovery) => (discovery, None),
            Err(e) => (Discovery::OnDemand, Some(e.to_string())),
        }
    };
    let mut syncing = listen(bind, device, library.clone(), discovery, link, control_on).await?;
    let announced = syncing.ctx.discovery.announce(&syncing.ctx.device, syncing.address.port());
    syncing.not_announced = refused.or_else(|| announced.err().map(|e| e.to_string()));
    syncing.tasks.push(tokio::spawn(poke_when_edited(library.clone(), syncing.ctx.clone())).abort_handle());
    syncing.tasks.push(spawn_sync_loop(library, syncing.ctx.clone(), every));
    Ok(syncing)
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct DeviceStatus {
    pub last_synced: Option<Timestamp>,
    pub last_error: Option<String>,
    pub problem: Option<Problem>,
}

#[derive(Clone, Default)]
pub struct SyncStatus(Arc<StatusInner>);

struct StatusInner {
    stamps: Option<SyncedStamps>,
    devices: Mutex<HashMap<Fingerprint, Tracked>>,
    nodes: Mutex<HashMap<NodeId, Backoff>>,
    address: SocketAddr,
    tailnet_up: Mutex<Option<bool>>,
    now: Notify,
    poked: Notify,
    loops: AtomicUsize,
    rounds: watch::Sender<Rounds>,
    events: broadcast::Sender<SyncEvent>,
}

#[derive(Clone, Copy, Default)]
struct Rounds {
    asked_started: u64,
    asked_finished: u64,
}

#[derive(Default)]
struct Tracked {
    status: DeviceStatus,
    stamped: Option<Timestamp>,
    backoff: Backoff,
    tailnet: Option<Seen>,
    reported_name: Option<TailscaleName>,
}

/// A device's own full MagicDNS name, as it told us in its sync hello.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TailscaleName(pub(crate) String);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Seen {
    pub(crate) node: NodeId,
    pub(crate) name: String,
    pub(crate) dns_name: Option<String>,
    pub(crate) address: String,
}

impl Default for StatusInner {
    fn default() -> Self {
        Self::listening_on(DEFAULT_BIND, None)
    }
}

impl StatusInner {
    fn listening_on(address: SocketAddr, stamps: Option<SyncedStamps>) -> Self {
        let restored = stamps.iter().flat_map(SyncedStamps::load).map(|SyncedAt { fingerprint, at }| {
            let status = DeviceStatus { last_synced: Some(at), ..DeviceStatus::default() };
            (fingerprint, Tracked { status, stamped: Some(at), ..Tracked::default() })
        });
        Self {
            devices: Mutex::new(restored.collect()),
            stamps,
            nodes: Mutex::default(),
            address,
            tailnet_up: Mutex::new(None),
            now: Notify::new(),
            poked: Notify::new(),
            loops: AtomicUsize::new(0),
            rounds: watch::channel(Rounds::default()).0,
            events: broadcast::channel(64).0,
        }
    }
}

impl SyncStatus {
    pub(crate) fn of(&self, fingerprint: Fingerprint) -> DeviceStatus {
        self.devices().get(&fingerprint).map(|t| t.status.clone()).unwrap_or_default()
    }

    pub async fn sync_now(&self) -> Result<(), RoundNotDone> {
        self.sync_now_within(MAX_ROUND_WAIT).await
    }

    async fn sync_now_within(&self, limit: Duration) -> Result<(), RoundNotDone> {
        if self.0.loops.load(Ordering::SeqCst) == 0 {
            return Err(RoundNotDone::NotRunning);
        }
        let mut rounds = self.0.rounds.subscribe();
        let wanted = self.ask_for_round();
        let finished = tokio::time::timeout(limit, rounds.wait_for(|r| r.asked_finished >= wanted)).await.is_ok();
        if finished { Ok(()) } else { Err(RoundNotDone::Running) }
    }

    fn ask_for_round(&self) -> u64 {
        let mut wanted = 0;
        self.0.rounds.send_modify(|r| {
            wanted = r.asked_started + 1;
            self.0.now.notify_one();
        });
        wanted
    }

    pub(crate) fn poked_by(&self, fingerprint: Fingerprint) {
        let node = self.devices().get_mut(&fingerprint).and_then(|tracked| {
            tracked.backoff.retry_now();
            tracked.tailnet.as_ref().map(|seen| seen.node.clone())
        });
        if let Some(node) = node {
            self.node_reached(&node);
        }
        self.0.poked.notify_one();
    }

    pub(crate) fn retry_if_failing(&self, fingerprint: Fingerprint) {
        if self.devices().get(&fingerprint).is_some_and(|t| t.backoff.failures > 0) {
            self.poked_by(fingerprint);
        }
    }

    fn asked_round_started(&self) {
        self.0.rounds.send_modify(|r| r.asked_started += 1);
    }

    fn asked_round_finished(&self) {
        self.0.rounds.send_modify(|r| r.asked_finished += 1);
    }

    fn mark_loop_running(&self) -> LoopRunning {
        self.0.loops.fetch_add(1, Ordering::SeqCst);
        LoopRunning(self.clone())
    }

    pub fn events(&self) -> broadcast::Receiver<SyncEvent> {
        self.0.events.subscribe()
    }

    pub(crate) async fn forget(&self, fingerprint: Fingerprint) {
        self.devices().remove(&fingerprint);
        self.unstamp(&[fingerprint]).await;
    }

    pub(crate) fn listening_on(address: SocketAddr, stamps: Option<SyncedStamps>) -> Self {
        Self(Arc::new(StatusInner::listening_on(address, stamps)))
    }

    async fn unstamp(&self, gone: &[Fingerprint]) {
        let Some(stamps) = self.0.stamps.clone().filter(|_| !gone.is_empty()) else { return };
        let gone = gone.to_vec();
        if let Err(e) = blocking(move || stamps.change(|all| all.retain(|s| !gone.contains(&s.fingerprint)))).await {
            kura_core::warn(format!("can't forget the last-sync time: {e}"));
        }
    }

    pub(crate) fn address(&self) -> SocketAddr {
        self.0.address
    }

    pub(crate) fn port(&self) -> u16 {
        self.0.address.port()
    }

    pub(crate) fn reached_over_tailnet(&self, fingerprint: Fingerprint, seen: Seen) -> Sighting {
        let mut devices = self.devices();
        let tracked = devices.entry(fingerprint).or_default();
        match tracked.tailnet.replace(seen) {
            None => Sighting::First,
            Some(_) => Sighting::Again,
        }
    }

    pub(crate) fn reported_name(&self, fingerprint: Fingerprint) -> Option<TailscaleName> {
        self.devices().get(&fingerprint)?.reported_name.clone()
    }

    pub(crate) fn heard_name(&self, fingerprint: Fingerprint, name: Option<String>) {
        self.devices().entry(fingerprint).or_default().reported_name = name.map(TailscaleName);
    }

    pub(crate) fn seen_over_tailnet(&self) -> Vec<(Fingerprint, Seen)> {
        let devices = self.devices();
        devices.iter().filter_map(|(fingerprint, t)| Some((*fingerprint, t.tailnet.clone()?))).collect()
    }

    fn note_tailnet_running(&self, running: bool) -> TailnetChange {
        let before = self.0.tailnet_up.lock().expect("no panics while held").replace(running);
        if before != Some(running) && !running { TailnetChange::Stopped } else { TailnetChange::NoNews }
    }

    fn node_due(&self, node: &NodeId, now: Instant) -> bool {
        self.0.nodes.lock().expect("no panics while held").get(node).is_none_or(|b| b.due(now))
    }

    fn node_reached(&self, node: &NodeId) {
        self.0.nodes.lock().expect("no panics while held").remove(node);
    }

    fn node_failed(&self, node: &NodeId, now: Instant) {
        self.0.nodes.lock().expect("no panics while held").entry(node.clone()).or_default().record_failure(now);
    }

    fn tell(&self, event: SyncEvent) {
        let _ = self.0.events.send(event);
    }

    async fn keep_only(&self, paired: &[PairedDevice], blocked: &[Blocked]) {
        let mut dropped = Vec::new();
        self.devices().retain(|fingerprint, tracked| {
            let removed = |b: &Blocked| {
                b.fingerprint == *fingerprint
                    || tracked.tailnet.as_ref().is_some_and(|seen| b.node.as_ref() == Some(&seen.node))
            };
            let paired = paired.iter().any(|d| d.fingerprint == *fingerprint);
            let kept = paired || tracked.tailnet.is_some() && !blocked.iter().any(removed);
            if !kept && tracked.stamped.is_some() {
                dropped.push(*fingerprint);
            }
            kept
        });
        self.unstamp(&dropped).await;
    }

    fn due(&self, fingerprint: Fingerprint, now: Instant) -> bool {
        self.devices().get(&fingerprint).is_none_or(|t| t.backoff.due(now))
    }

    async fn synced(&self, fingerprint: Fingerprint, at: Timestamp) -> Recovery {
        let (recovery, write) = {
            let mut devices = self.devices();
            let tracked = devices.entry(fingerprint).or_default();
            tracked.status = DeviceStatus { last_synced: Some(at), last_error: None, problem: None };
            let recovery = tracked.backoff.record_success();
            let write = stamp_is_due(tracked.stamped, at, recovery);
            if write {
                tracked.stamped = Some(at);
            }
            (recovery, write)
        };
        if let Some(stamps) = self.0.stamps.clone().filter(|_| write) {
            let result = blocking(move || {
                stamps.change(|all| {
                    all.retain(|s| s.fingerprint != fingerprint);
                    all.push(SyncedAt { fingerprint, at });
                })
            })
            .await;
            if let Err(e) = result {
                kura_core::warn(format!("can't keep the last-sync time: {e}"));
            }
        }
        recovery
    }

    fn failed(&self, fingerprint: Fingerprint, why: &str, problem: Problem, now: Instant) -> Failure {
        let mut devices = self.devices();
        let tracked = devices.entry(fingerprint).or_default();
        tracked.status.last_error = Some(why.to_owned());
        tracked.status.problem = Some(problem);
        tracked.backoff.record_failure(now)
    }

    fn devices(&self) -> std::sync::MutexGuard<'_, HashMap<Fingerprint, Tracked>> {
        self.0.devices.lock().expect("no panics while held")
    }
}

fn stamp_is_due(last_written: Option<Timestamp>, now: Timestamp, recovery: Recovery) -> bool {
    recovery == Recovery::Recovered
        || last_written.is_none_or(|written| now.duration_since(written) >= STAMP_WRITTEN_EVERY)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Sighting {
    First,
    Again,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TailnetChange {
    Stopped,
    NoNews,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Recovery {
    Recovered,
    AlreadyFine,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Failure {
    First,
    Repeat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoundNotDone {
    Running,
    NotRunning,
}

struct LoopRunning(SyncStatus);

impl Drop for LoopRunning {
    fn drop(&mut self) {
        self.0.0.loops.fetch_sub(1, Ordering::SeqCst);
    }
}

pub async fn listen(
    address: SocketAddr,
    device: Arc<Device>,
    library: Library,
    discovery: Discovery,
    link: Link,
    control_on: ControlOn,
) -> kura_core::Result<Syncing> {
    let config = tls::server_config(&device.key)?;
    crate::reach::check(address.ip())?;
    let listener = TcpListener::bind(address).await.map_err(|e| bind_error(address, e))?;
    let local = listener.local_addr().map_err(|e| bind_error(address, e))?;

    let (control_listener, control, claim) = match control_on {
        #[cfg(unix)]
        ControlOn::Socket => {
            let socket =
                std::path::absolute(device::socket_path(&device.dir)).map_err(|e| socket_error(&device.dir, e))?;
            let dir = device.dir.clone();
            let claimed = socket.clone();
            let (listener, file) = blocking(move || claim_socket(&dir, &claimed)).await?;
            let listener = tokio::net::UnixListener::from_std(listener).map_err(|e| socket_error(&socket, e))?;
            (ControlListener::Socket(listener), ControlAddress::Socket(socket.clone()), Claim::Socket(socket, file))
        }
        ControlOn::Loopback => {
            let at = SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 0);
            let listener = TcpListener::bind(at).await.map_err(|e| bind_error(at, e))?;
            let port = listener.local_addr().map_err(|e| bind_error(at, e))?.port();
            let token = control_token();
            let address = ControlAddress::Loopback { token: token.clone(), port };
            let claim = publish_control(&device.dir, &address).await?;
            (ControlListener::Loopback(listener, token.into()), address, claim)
        }
    };

    let status = SyncStatus::listening_on(local, Some(device.synced.clone()));
    let ctx = Context::new(device, link, status, discovery);
    let app = router(ctx.clone()).merge(pair::router(ctx.pairing.clone())).with_state(library);
    let serving = tokio::spawn(tls::serve(listener, config, app, ctx.link.clone()));
    let routes = control::router(ctx.clone());
    let controlling = tokio::spawn(async move {
        let served = match control_listener {
            #[cfg(unix)]
            ControlListener::Socket(listener) => axum::serve(listener, routes).await,
            ControlListener::Loopback(listener, token) => {
                axum::serve(listener, routes.layer(middleware::from_fn_with_state(token, require_token))).await
            }
        };
        if let Err(e) = served {
            kura_core::warn(format!("the sync control routes stopped: {e}"));
        }
    });
    Ok(Syncing {
        address: local,
        control,
        claim,
        events: ctx.status.events(),
        ctx,
        tasks: vec![serving.abort_handle(), controlling.abort_handle()],
        not_announced: None,
    })
}

enum ControlListener {
    #[cfg(unix)]
    Socket(tokio::net::UnixListener),
    Loopback(TcpListener, Arc<str>),
}

async fn publish_control(dir: &std::path::Path, address: &ControlAddress) -> kura_core::Result<Claim> {
    let file = device::control_path(dir);
    if let Ok(Some(running)) = control::ask::<serde_json::Value>(dir, reqwest::Method::GET, "/sync/device").await {
        let name = running["name"].as_str().unwrap_or("this device");
        return Err(kura_core::Error::Setup(format!(
            "another sync server is already running with this device folder, as {name} (its address is in {})",
            file.display()
        )));
    }
    let address = address.to_string();
    let (dir, at, text) = (dir.to_owned(), file.clone(), address.clone());
    blocking(move || device::write_private(&dir, &at, text.as_bytes())).await?;
    Ok(Claim::Published(file, address))
}

fn control_token() -> String {
    let mut bytes = [0u8; 32];
    aws_lc_rs::rand::fill(&mut bytes).expect("the system's random source works");
    kura_core::hex::encode(bytes)
}

async fn require_token(State(token): State<Arc<str>>, request: Request, next: Next) -> Response {
    let given = request
        .headers()
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "));
    match given {
        Some(given)
            if aws_lc_rs::constant_time::verify_slices_are_equal(given.as_bytes(), token.as_bytes()).is_ok() =>
        {
            next.run(request).await
        }
        _ => ApiError::request(StatusCode::UNAUTHORIZED, "unauthorized", "these routes need the control token")
            .into_response(),
    }
}

/// A crashed run leaves its socket file behind: it refuses connections, and
/// `bind` fails until it is removed.
#[cfg(unix)]
fn claim_socket(
    dir: &std::path::Path,
    socket: &std::path::Path,
) -> kura_core::Result<(std::os::unix::net::UnixListener, FileId)> {
    let _lock = device::DeviceLock::acquire(dir)?;
    match std::os::unix::net::UnixStream::connect(socket) {
        Ok(_) => {
            return Err(kura_core::Error::Setup(format!(
                "another sync server is already running with this device folder (it answers on {})",
                socket.display()
            )));
        }
        Err(e) if matches!(e.kind(), io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused) => {}
        Err(e) => return Err(socket_error(socket, e)),
    }
    match fs::remove_file(socket) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(socket_error(socket, e)),
    }
    let control = std::os::unix::net::UnixListener::bind(socket).map_err(|e| socket_error(socket, e))?;
    control.set_nonblocking(true).map_err(|e| socket_error(socket, e))?;
    let id = file_id(socket).map_err(|e| socket_error(socket, e))?;
    Ok((control, id))
}

fn bind_error(address: SocketAddr, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync on {address}: {e}"))
}

#[cfg(unix)]
fn socket_error(socket: &std::path::Path, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync control requests on {}: {e}", socket.display()))
}

fn router(ctx: Arc<Context>) -> Router<Library> {
    Router::new()
        .route("/sync/hello", get(hello))
        .route("/sync/pull", post(pull))
        .route("/sync/poke", post(poke).with_state(ctx.clone()))
        .route("/sync/files/{hash}", get(file))
        .route_layer(Extension(ctx.clone()))
        .route_layer(middleware::from_fn_with_state(ctx, require_trusted))
}

async fn require_trusted(
    State(ctx): State<Arc<Context>>,
    Extension(caller): Extension<Caller>,
    request: Request,
    next: Next,
) -> Response {
    let (device, link, who) = (ctx.device.clone(), ctx.link.clone(), caller.clone());
    match blocking(move || device.trust(&who, link.enabled().into())).await {
        Ok(Some(_)) => {
            ctx.status.retry_if_failing(caller.fingerprint);
            next.run(request).await
        }
        Ok(None) => ApiError::request(
            StatusCode::FORBIDDEN,
            "not_paired",
            format!(
                "{} isn't paired with {}; pair the two devices first",
                caller.fingerprint.short(),
                ctx.device.key.name()
            ),
        )
        .into_response(),
        Err(e) => {
            kura_core::warn(&e);
            ApiError::request(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal",
                "this device couldn't check its paired devices",
            )
            .into_response()
        }
    }
}

async fn hello(State(lib): State<Library>, Extension(ctx): Extension<Arc<Context>>) -> ApiResult<Json<Greeting>> {
    let hello = lib.sync_hello().await?;
    let tailscale_name = match ctx.link.enabled_off_thread().await {
        true => match ctx.link.status().await {
            Tailnet::Running { me, .. } => me.dns_name,
            Tailnet::Off { .. } => None,
        },
        false => None,
    };
    Ok(Json(Greeting { hello, tailscale_name }))
}

async fn pull(State(lib): State<Library>, JsonBody(body): JsonBody<PullRequest>) -> ApiResult<Json<PullReply>> {
    Ok(Json(lib.sync_pull_paged(&body.have, body.limit, body.snapshot_after.as_ref()).await?))
}

async fn poke(State(ctx): State<Arc<Context>>, Extension(caller): Extension<Caller>) -> StatusCode {
    ctx.status.poked_by(caller.fingerprint);
    StatusCode::NO_CONTENT
}

async fn file(State(lib): State<Library>, Path(hash): Path<String>, headers: HeaderMap) -> ApiResult<Response> {
    let hash: ImageHash = hash.parse()?;
    file::respond(lib.open_file(hash).await?, &headers).await
}

pub async fn pull_peer(library: &Library, peer: &HttpPeer, repair: bool) -> kura_core::Result<PullReport> {
    if repair { library.repair_from(peer).await } else { library.pull_from(peer).await }
}

pub struct Pulled {
    pub report: PullReport,
    pub address: String,
    pub(crate) tailscale_name: Option<String>,
}

pub async fn pull_device(
    library: &Library,
    device: &Device,
    discovery: &Discovery,
    them: &PairedDevice,
    repair: bool,
) -> kura_core::Result<Pulled> {
    pull_device_with(&Peers::default(), library, device, discovery, them, repair).await
}

async fn pull_cached(
    peers: &Peers,
    library: &Library,
    device: &Device,
    them: &PairedDevice,
    address: &str,
    repair: bool,
) -> kura_core::Result<(PullReport, Option<String>)> {
    let whom = Some(them.fingerprint);
    let peer = peers.get(whom, address, || HttpPeer::connect_pinned(address, device, them.fingerprint))?;
    let pulled = pull_peer(library, &peer, repair).await;
    if pulled.is_err() {
        peers.forget(whom, address);
    }
    Ok((pulled?, peer.tailscale_name()))
}

async fn pull_device_with(
    peers: &Peers,
    library: &Library,
    device: &Device,
    discovery: &Discovery,
    them: &PairedDevice,
    repair: bool,
) -> kura_core::Result<Pulled> {
    let kept_error = match &them.address {
        Some(address) => match pull_cached(peers, library, device, them, address, repair).await {
            Err(e) if e.is_unreachable() => e,
            pulled => {
                let (report, tailscale_name) = pulled?;
                return Ok(Pulled { report, address: address.clone(), tailscale_name });
            }
        },
        None => kura_core::Error::Sync(format!(
            "{} has no address kept and wasn't found nearby: pass its address",
            them.name
        )),
    };
    match discover::find(discovery, them.fingerprint, FIND_TIMEOUT).await {
        Ok(Some(nearby)) if Some(nearby.address.to_string()) != them.address => {
            let address = nearby.address.to_string();
            let (report, tailscale_name) = pull_cached(peers, library, device, them, &address, repair).await?;
            let (paired, fingerprint, kept) = (device.paired.clone(), them.fingerprint, address.clone());
            blocking(move || paired.set_address(fingerprint, &kept)).await?;
            Ok(Pulled { report, address, tailscale_name })
        }
        _ => Err(kept_error),
    }
}

fn spawn_sync_loop(library: Library, ctx: Arc<Context>, every: Duration) -> AbortHandle {
    let running = ctx.status.mark_loop_running();
    tokio::spawn(async move {
        let _running = running;
        let mut rounds = tokio::time::interval(every);
        rounds.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            let asked = tokio::select! {
                biased;
                () = ctx.status.0.now.notified() => true,
                () = ctx.status.0.poked.notified() => false,
                _ = rounds.tick() => false,
            };
            if asked {
                ctx.status.asked_round_started();
                let ctx = ctx.clone();
                tokio::spawn(async move { poke_peers(&ctx).await });
            }
            round(&library, &ctx, asked).await;
            if asked {
                ctx.status.asked_round_finished();
            }
        }
    })
    .abort_handle()
}

async fn poke_when_edited(library: Library, ctx: Arc<Context>) {
    let mut seen = library.local_head().await.ok();
    let mut edits = library.edited();
    let mut look = tokio::time::interval(EDITS_CHECKED_EVERY);
    look.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            _ = edits.changed() => {}
            _ = look.tick() => {}
        }
        match library.local_head().await {
            Ok(head) if Some(head) != seen => {}
            _ => continue,
        }
        crate::clock::sleep(EDIT_BURST).await;
        seen = library.local_head().await.ok();
        poke_peers(&ctx).await;
    }
}

async fn poke_peers(ctx: &Context) {
    let device = &ctx.device;
    let lists = device.clone();
    let (paired, blocked) =
        match blocking(move || Ok::<_, kura_core::Error>((lists.paired.list()?, lists.blocked.list()?))).await {
            Ok(lists) => lists,
            Err(e) => {
                kura_core::warn(format!("can't read the paired devices: {e}"));
                return;
            }
        };
    let nodes = routes_to_poke(ctx, &blocked).await;
    futures::join!(
        futures::future::join_all(nodes.into_iter().map(|route| poke_node(ctx, route))),
        futures::future::join_all(paired.iter().filter_map(|them| {
            let address = them.address.as_deref()?;
            Some(poke_address(ctx, address, them))
        })),
    );
}

async fn routes_to_poke(ctx: &Context, blocked: &[Blocked]) -> Vec<Route> {
    if !ctx.link.enabled_off_thread().await {
        return Vec::new();
    }
    let Tailnet::Running { me, peers, .. } = ctx.link.status().await else { return Vec::new() };
    pull_targets(&me, &peers, blocked, ctx.status.port(), |_| true).into_iter().map(|(_, route)| route).collect()
}

async fn poke_node(ctx: &Context, route: Route) {
    let address = route.remote.to_string();
    let poke = || async {
        let peer = tailnet_peer(&ctx.peers, &ctx.device, route)?;
        let poked = peer.poke().await;
        if poked.is_err() {
            ctx.peers.forget(None, &address);
        }
        poked
    };
    let _ = poke_with_retry(poke, crate::clock::sleep).await;
}

async fn poke_with_retry<P, W, E>(poke: impl Fn() -> P, wait: impl FnOnce(Duration) -> W) -> Result<(), E>
where
    P: Future<Output = Result<(), E>>,
    W: Future<Output = ()>,
{
    if poke().await.is_err() {
        wait(POKE_RETRIED_AFTER).await;
        return poke().await;
    }
    Ok(())
}

async fn poke_address(ctx: &Context, address: &str, them: &PairedDevice) {
    let (peers, whom) = (&ctx.peers, Some(them.fingerprint));
    let poke = || async {
        let peer = peers.get(whom, address, || HttpPeer::connect_pinned(address, &ctx.device, them.fingerprint))?;
        let poked = peer.poke().await;
        if poked.is_err() {
            peers.forget(whom, address);
        }
        poked
    };
    let _ = poke_with_retry(poke, crate::clock::sleep).await;
}

async fn round(library: &Library, ctx: &Context, asked: bool) {
    let Context { device, status, discovery, peers, .. } = ctx;
    let lists = device.clone();
    let (paired, blocked) =
        match blocking(move || Ok::<_, kura_core::Error>((lists.paired.list()?, lists.blocked.list()?))).await {
            Ok(lists) => lists,
            Err(e) => {
                kura_core::warn(format!("can't read the paired devices: {e}"));
                return;
            }
        };
    status.keep_only(&paired, &blocked).await;
    let reached = pull_over_tailnet(library, ctx, &paired, &blocked, asked).await;
    for them in &paired {
        if reached.contains(&them.fingerprint) || !asked && !status.due(them.fingerprint, crate::clock::now()) {
            continue;
        }
        match pull_device_with(peers, library, device, discovery, them, false).await {
            Ok(pulled) => {
                status.heard_name(them.fingerprint, pulled.tailscale_name);
                report_pulled(status, &them.name, them.fingerprint, &pulled.report).await;
            }
            Err(e) => report_failed(status, &them.name, them.fingerprint, &e),
        }
    }
}

async fn report_pulled(status: &SyncStatus, name: &str, fingerprint: Fingerprint, report: &PullReport) {
    if status.synced(fingerprint, Timestamp::now()).await == Recovery::Recovered {
        status.tell(SyncEvent::Recovered { device: name.to_owned() });
    }
    if report.applied > 0 || report.files > 0 {
        let (edits, files) = (report.applied as u64, report.files as u64);
        status.tell(SyncEvent::Synced { device: name.to_owned(), edits, files });
    }
}

fn report_failed(status: &SyncStatus, name: &str, fingerprint: Fingerprint, error: &kura_core::Error) {
    let why = error.sync_reason().map_or_else(|| error.to_string(), str::to_owned);
    if status.failed(fingerprint, &why, error.problem(), crate::clock::now()) == Failure::First {
        let (device, unreachable) = (name.to_owned(), error.is_unreachable());
        status.tell(SyncEvent::Failing { device, why, unreachable });
    }
}

async fn pull_over_tailnet(
    library: &Library,
    ctx: &Context,
    paired: &[PairedDevice],
    blocked: &[Blocked],
    asked: bool,
) -> HashSet<Fingerprint> {
    if !crate::reach::network_allowed() {
        return HashSet::new();
    }
    let device = &ctx.device;
    pull_over_tailnet_with(ctx, paired, blocked, asked, |route| pull_node(library, device, &ctx.peers, route)).await
}

struct Reached {
    report: PullReport,
    fingerprint: Fingerprint,
    tailscale_name: Option<String>,
}

struct Failed {
    error: kura_core::Error,
    fingerprint: Option<Fingerprint>,
}

fn tailnet_peer(peers: &Peers, device: &Device, route: Route) -> kura_core::Result<Arc<HttpPeer>> {
    let address = route.remote.to_string();
    peers.get(None, &address, || {
        let pin = tls::Pin::Tailnet(device.blocked.clone());
        HttpPeer::build(&address, device, pin, Bind::Tailnet(route.local))
    })
}

async fn pull_node(library: &Library, device: &Device, peers: &Peers, route: Route) -> Result<Reached, Failed> {
    let peer = tailnet_peer(peers, device, route).map_err(|error| Failed { error, fingerprint: None })?;
    match pull_peer(library, &peer, false).await {
        Ok(report) => {
            let fingerprint = peer.last_accepted_fingerprint().expect("a reply means TLS showed a certificate");
            Ok(Reached { report, fingerprint, tailscale_name: peer.tailscale_name() })
        }
        Err(error) => {
            peers.forget(None, &route.remote.to_string());
            Err(Failed { error, fingerprint: peer.last_accepted_fingerprint() })
        }
    }
}

fn pull_targets<'a>(
    me: &Node,
    peers: &'a [Node],
    blocked: &[Blocked],
    port: u16,
    due: impl Fn(&Node) -> bool,
) -> Vec<(&'a Node, Route)> {
    let removed = |node: &Node| blocked.iter().any(|b| b.node.as_ref() == Some(&node.id));
    peers
        .iter()
        .filter(|node| node.online && tailnet::is_mine(me, node) && !removed(node) && due(node))
        .filter_map(|node| Some((node, tailnet::route(me, node, port)?)))
        .collect()
}

async fn pull_over_tailnet_with<Fut: Future<Output = Result<Reached, Failed>>>(
    ctx: &Context,
    paired: &[PairedDevice],
    blocked: &[Blocked],
    asked: bool,
    pull: impl Fn(Route) -> Fut,
) -> HashSet<Fingerprint> {
    let Context { link, status, .. } = ctx;
    let mut reached = HashSet::new();
    if !link.enabled_off_thread().await {
        return reached;
    }
    let state = link.status().await;
    let running = matches!(state, Tailnet::Running { .. });
    if status.note_tailnet_running(running) == TailnetChange::Stopped
        && let Tailnet::Off { why, installed: true } = &state
    {
        status.tell(SyncEvent::TailscaleOff { why: why.clone() });
    }
    let Tailnet::Running { me, peers, .. } = state else { return reached };
    let name = |fingerprint: Fingerprint, node: &Node| {
        paired.iter().find(|d| d.fingerprint == fingerprint).map_or(node.name.clone(), |d| d.name.clone())
    };
    let targets = pull_targets(&me, &peers, blocked, status.port(), |node| {
        asked || status.node_due(&node.id, crate::clock::now())
    });
    let mut waiting = targets.into_iter();
    let mut pulls = FuturesUnordered::new();
    loop {
        while pulls.len() < PULLS_AT_ONCE
            && let Some((node, route)) = waiting.next()
        {
            let pulling = pull(route);
            pulls.push(async move { (node, route.remote.to_string(), pulling.await) });
        }
        let Some((node, address, pulled)) = pulls.next().await else { break };
        match pulled {
            Ok(Reached { report, fingerprint, tailscale_name }) => {
                status.node_reached(&node.id);
                status.heard_name(fingerprint, tailscale_name);
                let seen =
                    Seen { node: node.id.clone(), name: node.name.clone(), dns_name: node.dns_name.clone(), address };
                let sighting = status.reached_over_tailnet(fingerprint, seen);
                if sighting == Sighting::First && !paired.iter().any(|d| d.fingerprint == fingerprint) {
                    status.tell(SyncEvent::Joined { device: node.name.clone() });
                }
                reached.insert(fingerprint);
                report_pulled(status, &name(fingerprint, node), fingerprint, &report).await;
            }
            Err(Failed { error, fingerprint }) => {
                status.node_failed(&node.id, crate::clock::now());
                if let Some(fingerprint) =
                    fingerprint.filter(|f| status.seen_over_tailnet().iter().any(|(s, _)| s == f))
                {
                    report_failed(status, &name(fingerprint, node), fingerprint, &error);
                }
            }
        }
    }
    reached
}

#[derive(Default)]
struct Backoff {
    failures: u32,
    retry_at: Option<Instant>,
}

impl Backoff {
    fn due(&self, now: Instant) -> bool {
        self.retry_at.is_none_or(|at| now >= at)
    }

    fn retry_now(&mut self) {
        self.retry_at = None;
    }

    fn record_failure(&mut self, now: Instant) -> Failure {
        self.failures += 1;
        self.retry_at = Some(now + wait_after(self.failures));
        if self.failures == 1 { Failure::First } else { Failure::Repeat }
    }

    fn record_success(&mut self) -> Recovery {
        let was_failing = self.failures > 0;
        *self = Self::default();
        if was_failing { Recovery::Recovered } else { Recovery::AlreadyFine }
    }
}

fn wait_after(failures: u32) -> Duration {
    let minutes = 1u64 << failures.saturating_sub(1).min(4);
    Duration::from_secs(minutes * 60).min(MAX_BACKOFF)
}

#[cfg(test)]
mod tests {
    use futures::FutureExt;
    use kura_core::LibraryPaths;

    use super::*;
    use crate::tailnet::{Tailscale, UserId};

    fn quick() -> kura_core::Limits {
        kura_core::Limits { flush_pictures: false, ..kura_core::Limits::default() }
    }

    #[cfg(unix)]
    async fn listen_as(dir: &std::path::Path, library: &Library) -> kura_core::Result<Syncing> {
        listen_on(dir, library, ControlOn::default()).await
    }

    async fn listen_on(dir: &std::path::Path, library: &Library, on: ControlOn) -> kura_core::Result<Syncing> {
        let device = Arc::new(Device::open(dir).unwrap());
        let settings = kura_core::ConfigFile::at(dir.join("config.toml"));
        let local = SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 0);
        listen(local, device, library.clone(), Discovery::Off, Link::real(settings), on).await
    }

    #[tokio::test]
    async fn a_control_answer_carries_the_id_of_its_request() {
        use tower::ServiceExt;
        let tmp = tempfile::tempdir().unwrap();
        let device = Arc::new(Device::open(tmp.path()).unwrap());
        let settings = kura_core::ConfigFile::at(tmp.path().join("config.toml"));
        let app = control::router(Context::new(device, Link::real(settings), SyncStatus::default(), Discovery::Off));
        let request =
            Request::get("/sync/nowhere").header("kura-request", "77").body(axum::body::Body::empty()).unwrap();
        let response = app.oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(response.headers()["kura-request"], "77");
    }

    async fn answers(dir: &std::path::Path) -> bool {
        let this = control::ask::<serde_json::Value>(dir, reqwest::Method::GET, "/sync/device").await.unwrap();
        this.is_some()
    }

    #[cfg(unix)]
    fn one_worker() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap()
    }

    #[cfg(unix)]
    fn block_reads_of(file: &std::path::Path) -> tokio::sync::oneshot::Receiver<fs::File> {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let _ = fs::remove_file(file);
        let path = CString::new(file.as_os_str().as_bytes()).unwrap();
        // SAFETY: `path` is a valid NUL-terminated path that outlives the call.
        assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
        let (reading, started) = tokio::sync::oneshot::channel();
        let file = file.to_owned();
        std::thread::spawn(move || {
            // Opening for writing waits for a reader to open it.
            if let Ok(write_end) = fs::OpenOptions::new().write(true).open(file) {
                let _ = reading.send(write_end);
            }
        });
        started
    }

    #[cfg(unix)]
    async fn free_while_reading<T>(
        started: tokio::sync::oneshot::Receiver<fs::File>,
        mut task: tokio::task::JoinHandle<T>,
    ) -> T {
        use std::io::Write;
        let mut write_end = tokio::select! {
            biased;
            started = started => started.expect("nothing opened the file for reading"),
            _ = &mut task => panic!("finished without reading the file"),
        };
        tokio::spawn(async {}).await.unwrap();
        write_end.write_all(b"[]").unwrap();
        drop(write_end);
        task.await.unwrap()
    }

    #[cfg(unix)]
    #[test]
    fn checking_who_a_caller_is_doesnt_hold_up_the_runtime() {
        use tower::ServiceExt;
        one_worker().block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let paths = LibraryPaths::under(tmp.path());
            let device = Arc::new(Device::open(&paths.device).unwrap());
            let library = Library::open(paths).await.unwrap();
            let settings = kura_core::ConfigFile::at(tmp.path().join("config.toml"));
            let ctx = Context::new(device.clone(), Link::real(settings), SyncStatus::default(), Discovery::Off);
            let stranger = Caller {
                fingerprint: Device::open(&tmp.path().join("other")).unwrap().key.fingerprint(),
                address: "127.0.0.1:1".parse().unwrap(),
                claim: None,
            };
            let app = router(ctx).layer(Extension(stranger)).with_state(library);

            let started = block_reads_of(&device.dir.join("paired.json"));
            let request = Request::builder().uri("/sync/hello").body(axum::body::Body::empty()).unwrap();
            let response = free_while_reading(started, tokio::spawn(app.oneshot(request))).await.unwrap();
            assert_eq!(response.status(), StatusCode::FORBIDDEN);
        });
    }

    #[cfg(unix)]
    #[test]
    fn checking_the_server_it_connected_to_doesnt_hold_up_the_runtime() {
        one_worker().block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let theirs = LibraryPaths::under(tmp.path().join("theirs"));
            let server = listen_as(&theirs.device, &Library::open(theirs.clone()).await.unwrap()).await.unwrap();
            let mine = Device::open(&tmp.path().join("mine")).unwrap();

            let started = block_reads_of(&mine.dir.join("blocked.json"));
            let pin = tls::Pin::Tailnet(mine.blocked.clone());
            let peer = HttpPeer::build(&server.address.to_string(), &mine, pin, Bind::Any).unwrap();
            let hello = free_while_reading(started, tokio::spawn(async move { kura_core::Peer::hello(&peer).await }));
            assert!(matches!(hello.await, Err(kura_core::Error::Refused { .. })));
        });
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_second_sync_on_one_device_folder_leaves_the_first_ones_control_socket_alone() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open_with(paths, quick()).await.unwrap();

        let first = listen_as(&dir, &library).await.unwrap();
        let socket_before = file_id(&device::socket_path(&dir)).unwrap();
        assert!(listen_as(&dir, &library).await.is_err(), "the folder's socket is in use");
        assert_eq!(file_id(&device::socket_path(&dir)).unwrap(), socket_before, "the socket was replaced");
        assert!(answers(&dir).await);

        drop(first);
        assert!(!answers(&dir).await, "dropping the first removes its socket");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_socket_left_by_a_crashed_run_is_replaced() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open_with(paths, quick()).await.unwrap();
        Device::open(&dir).unwrap();
        drop(std::os::unix::net::UnixListener::bind(device::socket_path(&dir)).unwrap());
        assert!(!answers(&dir).await);

        let syncing = listen_as(&dir, &library).await.unwrap();
        assert!(answers(&dir).await);
        drop(syncing);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn dropping_sync_leaves_a_socket_that_someone_else_made_since() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open_with(paths, quick()).await.unwrap();
        let first = listen_as(&dir, &library).await.unwrap();

        let socket = device::socket_path(&dir);
        fs::remove_file(&socket).unwrap();
        let _theirs = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        drop(first);
        assert!(device::socket_path(&dir).exists(), "the first removed a socket that wasn't its own");
    }

    #[tokio::test]
    async fn a_second_sync_on_one_device_folder_leaves_the_first_ones_published_address_alone() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open_with(paths, quick()).await.unwrap();

        let first = listen_on(&dir, &library, ControlOn::Loopback).await.unwrap();
        let published = fs::read_to_string(device::control_path(&dir)).unwrap();
        assert_eq!(published, first.control.to_string());
        assert!(listen_on(&dir, &library, ControlOn::Loopback).await.is_err(), "the folder's server is running");
        assert_eq!(fs::read_to_string(device::control_path(&dir)).unwrap(), published);
        assert!(answers(&dir).await);

        drop(first);
        assert!(!device::control_path(&dir).exists());
        assert!(!answers(&dir).await);
    }

    #[tokio::test]
    async fn an_address_left_by_a_crashed_run_is_replaced() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open_with(paths, quick()).await.unwrap();
        Device::open(&dir).unwrap();
        let gone = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        fs::write(device::control_path(&dir), format!("tcp://gone@127.0.0.1:{gone}")).unwrap();
        assert!(!answers(&dir).await);

        let syncing = listen_on(&dir, &library, ControlOn::Loopback).await.unwrap();
        assert!(answers(&dir).await);
        drop(syncing);
    }

    #[tokio::test]
    async fn dropping_sync_leaves_an_address_that_someone_else_published_since() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open_with(paths, quick()).await.unwrap();
        let first = listen_on(&dir, &library, ControlOn::Loopback).await.unwrap();

        fs::write(device::control_path(&dir), "tcp://theirs@127.0.0.1:1").unwrap();
        drop(first);
        assert_eq!(fs::read_to_string(device::control_path(&dir)).unwrap(), "tcp://theirs@127.0.0.1:1");
    }

    #[tokio::test]
    async fn joining_by_address_needs_the_other_devices_yes_and_then_works_both_ways() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = |name: &str| LibraryPaths::under(tmp.path().join(name));
        let (pc, phone) = (paths("pc"), paths("phone"));
        let on_pc =
            listen_on(&pc.device, &Library::open(pc.clone()).await.unwrap(), ControlOn::Loopback).await.unwrap();
        let on_phone =
            listen_on(&phone.device, &Library::open(phone.clone()).await.unwrap(), ControlOn::Loopback).await.unwrap();
        let (pc, phone) = (Device::open(&pc.device).unwrap(), Device::open(&phone.device).unwrap());
        let join = || crate::pair::join("pc", on_pc.address, Bind::Any, &phone);

        assert!(matches!(join().await.unwrap(), crate::pair::TailnetPairing::NotAccepted));
        assert!(phone.paired.list().unwrap().is_empty());

        let known = |device: &Device| PairedDevice {
            fingerprint: device.key.fingerprint(),
            name: "phone".into(),
            paired_at: Timestamp::now(),
            address: None,
        };
        pc.pair(known(&phone)).unwrap();
        assert!(matches!(join().await.unwrap(), crate::pair::TailnetPairing::Saved(_)));
        let saved = phone.paired.list().unwrap();
        assert_eq!(saved.len(), 1);
        assert_eq!(saved[0].fingerprint, pc.key.fingerprint());
        assert_eq!(saved[0].address, Some(on_pc.address.to_string()));

        let pin = tls::Pin::Tailnet(pc.blocked.clone());
        let back = HttpPeer::build(&on_phone.address.to_string(), &pc, pin, Bind::Any).unwrap();
        kura_core::Peer::hello(&back).await.unwrap();
    }

    struct Fixed(Tailnet);
    impl Tailscale for Fixed {
        fn status(&self) -> futures::future::BoxFuture<'_, Tailnet> {
            Box::pin(async { self.0.clone() })
        }

        fn whois(&self, _: IpAddr) -> futures::future::BoxFuture<'_, Option<Node>> {
            Box::pin(async { None })
        }
    }

    fn node(n: u8) -> Node {
        Node {
            id: NodeId(format!("node{n}")),
            user: UserId(1),
            name: format!("device{n}"),
            dns_name: None,
            ips: vec![Ipv4Addr::new(100, 64, 0, n).into()],
            tagged: false,
            online: true,
        }
    }

    fn tailnet_of(others: u8) -> Tailnet {
        Tailnet::Running { me: node(1), login: "me@example.com".into(), peers: (2..2 + others).map(node).collect() }
    }

    fn context_over(root: &std::path::Path, tailnet: Tailnet) -> Arc<Context> {
        let device = Arc::new(Device::open(&root.join("device")).unwrap());
        let link = Link::new(Fixed(tailnet), kura_core::ConfigFile::at(root.join("config.toml")));
        Context::new(device, link, SyncStatus::default(), Discovery::Off)
    }

    fn fp(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    fn unreachable() -> Failed {
        Failed { error: kura_core::Error::Unreachable("nobody answered".into()), fingerprint: None }
    }

    #[tokio::test]
    async fn the_devices_on_tailscale_are_pulled_from_at_once_not_one_after_another() {
        let tmp = tempfile::tempdir().unwrap();
        let ctx = context_over(tmp.path(), tailnet_of(3));
        let all_three_started = tokio::sync::Barrier::new(3);
        let round = pull_over_tailnet_with(&ctx, &[], &[], true, |_| async {
            all_three_started.wait().await;
            Err(unreachable())
        });
        // Pulls run one after another would wait at the barrier forever, and
        // nextest fails a hung test, so no deadline races a slow machine.
        let _ = round.await;
    }

    #[tokio::test]
    async fn each_device_on_tailscale_that_fails_backs_off_on_its_own() {
        let tmp = tempfile::tempdir().unwrap();
        let ctx = context_over(tmp.path(), tailnet_of(3));
        let reached = pull_over_tailnet_with(&ctx, &[], &[], true, |_| async { Err(unreachable()) }).await;
        assert!(reached.is_empty());

        let now = crate::clock::now();
        for n in 2..5 {
            assert!(!ctx.status.node_due(&node(n).id, now), "node{n} wasn't backed off");
        }
        assert!(ctx.status.node_due(&NodeId("node9".into()), now));

        let working = |route: Route| async move {
            let IpAddr::V4(ip) = route.remote.ip() else { unreachable!() };
            Ok(Reached { report: PullReport::default(), fingerprint: fp(ip.octets()[3]), tailscale_name: None })
        };
        let reached = pull_over_tailnet_with(&ctx, &[], &[], true, working).await;
        assert_eq!(reached, HashSet::from([fp(2), fp(3), fp(4)]));
        for n in 2..5 {
            assert!(ctx.status.node_due(&node(n).id, now), "node{n} stayed backed off after answering");
        }
    }

    #[tokio::test]
    async fn a_device_paired_by_its_magicdns_name_is_pulled_over_its_tailscale_address_not_the_name() {
        let tmp = tempfile::tempdir().unwrap();
        let ctx = context_over(tmp.path(), tailnet_of(1));
        let by_name = PairedDevice {
            fingerprint: fp(2),
            name: "device2".into(),
            paired_at: Timestamp::now(),
            address: Some("device2.example.invalid".into()),
        };
        let dialed = Mutex::new(Vec::new());
        let pull = |route: Route| {
            dialed.lock().unwrap().push(route.remote.to_string());
            async { Ok(Reached { report: PullReport::default(), fingerprint: fp(2), tailscale_name: None }) }
        };
        let reached = pull_over_tailnet_with(&ctx, std::slice::from_ref(&by_name), &[], true, pull).await;
        assert_eq!(reached, HashSet::from([fp(2)]), "so the round doesn't dial the name");
        assert_eq!(*dialed.lock().unwrap(), ["100.64.0.2:7879"]);
    }

    #[tokio::test]
    async fn a_device_only_tailscale_vouches_for_is_announced_the_first_time_it_is_reached() {
        let tmp = tempfile::tempdir().unwrap();
        let ctx = context_over(tmp.path(), tailnet_of(1));
        let mut events = ctx.status.events();
        let pull = |_: Route| async {
            Ok(Reached { report: PullReport::default(), fingerprint: fp(7), tailscale_name: None })
        };

        let reached = pull_over_tailnet_with(&ctx, &[], &[], true, pull).await;
        assert_eq!(reached, HashSet::from([fp(7)]));
        assert_eq!(events.try_recv().unwrap(), SyncEvent::Joined { device: "device2".into() });
        let seen = ctx.status.seen_over_tailnet();
        assert_eq!(seen.len(), 1);
        assert_eq!((seen[0].0, seen[0].1.address.as_str()), (fp(7), "100.64.0.2:7879"));

        pull_over_tailnet_with(&ctx, &[], &[], true, pull).await;
        assert!(events.try_recv().is_err(), "it was announced twice");
    }

    #[test]
    fn only_my_online_unremoved_devices_that_are_due_and_have_a_route_are_pulled_from() {
        let Tailnet::Running { me, mut peers, .. } = tailnet_of(8) else { unreachable!() };
        peers[0].online = false;
        peers[1].user = UserId(2);
        peers[2].tagged = true;
        peers[3].ips.clear();
        peers[4].ips = vec!["fd7a:115c:a1e0::5".parse().unwrap()];
        let removed =
            Blocked { fingerprint: fp(9), node: Some(peers[5].id.clone()), name: "x".into(), at: Timestamp::now() };
        let backing_off = peers[6].id.clone();

        let wanted = |due: &dyn Fn(&Node) -> bool| -> Vec<String> {
            let targets = pull_targets(&me, &peers, std::slice::from_ref(&removed), SYNC_PORT, due);
            targets.iter().map(|(node, route)| format!("{} {}", node.name, route.remote)).collect()
        };
        assert_eq!(wanted(&|node| node.id != backing_off), ["device9 100.64.0.9:7879"]);
        assert_eq!(wanted(&|_| true), ["device8 100.64.0.8:7879", "device9 100.64.0.9:7879"]);
    }

    #[tokio::test]
    async fn a_failed_poke_is_retried_once_after_a_second_and_a_good_one_is_not() {
        use std::cell::{Cell, RefCell};
        let tries = Cell::new(0);
        let waited = RefCell::new(Vec::new());
        let log = &waited;
        let wait = move |how_long| async move { log.borrow_mut().push(how_long) };

        let _ = poke_with_retry(
            || async {
                tries.set(tries.get() + 1);
                if tries.get() == 1 { Err(unreachable()) } else { Ok(()) }
            },
            wait,
        )
        .await;
        assert_eq!((tries.get(), waited.borrow().clone()), (2, vec![Duration::from_secs(1)]));

        tries.set(0);
        waited.borrow_mut().clear();
        let _ = poke_with_retry(
            || async {
                tries.set(tries.get() + 1);
                Err(unreachable())
            },
            wait,
        )
        .await;
        assert_eq!(tries.get(), 2, "only once more");

        tries.set(0);
        waited.borrow_mut().clear();
        let _ = poke_with_retry(
            || async {
                tries.set(tries.get() + 1);
                Ok::<(), Failed>(())
            },
            wait,
        )
        .await;
        assert_eq!((tries.get(), waited.borrow().len()), (1, 0));
    }

    #[test]
    fn pokes_during_a_pull_are_one_follow_up_pull_and_the_first_is_not_delayed() {
        let status = SyncStatus::default();
        let device = other(1);
        status.poked_by(device);
        assert!(status.0.poked.notified().now_or_never().is_some(), "the first poke wakes the loop at once");

        for _ in 0..5 {
            status.poked_by(device);
        }
        assert!(status.0.poked.notified().now_or_never().is_some(), "pokes during the pull ask for one more");
        assert!(status.0.poked.notified().now_or_never().is_none(), "and only one");
    }

    #[tokio::test]
    async fn a_failing_device_that_reaches_this_one_is_tried_again_at_once() {
        let tmp = tempfile::tempdir().unwrap();
        let failing = Device::open(&tmp.path().join("failing")).unwrap().key.fingerprint();
        let fine = Device::open(&tmp.path().join("fine")).unwrap().key.fingerprint();
        let status = SyncStatus::default();
        let now = crate::clock::now();
        status.failed(failing, "isn't paired", Problem::Refused, now);
        status.synced(fine, Timestamp::now()).await;
        assert!(!status.due(failing, now));

        status.retry_if_failing(failing);
        status.retry_if_failing(fine);

        assert!(status.due(failing, now), "it is retried now, not in a minute");
        assert!(status.0.poked.notified().now_or_never().is_some(), "the pull loop is woken once");
        assert!(status.0.poked.notified().now_or_never().is_none(), "a device that syncs fine doesn't wake it");
    }

    #[test]
    fn a_failing_device_is_retried_after_1_2_4_8_then_15_minutes_until_it_works() {
        let minutes = |failures| wait_after(failures).as_secs() / 60;
        assert_eq!((1..=7).map(minutes).collect::<Vec<_>>(), [1, 2, 4, 8, 15, 15, 15]);

        let now = crate::clock::now();
        let mut backoff = Backoff::default();
        assert!(backoff.due(now));
        assert_eq!(backoff.record_failure(now), Failure::First, "the first failure is the one to report");
        assert_eq!(backoff.record_failure(now), Failure::Repeat, "later ones are not");
        assert!(!backoff.due(now + Duration::from_secs(60)));
        assert!(backoff.due(now + Duration::from_secs(120)));
        assert_eq!(backoff.record_success(), Recovery::Recovered, "it was failing");
        assert_eq!(backoff.record_success(), Recovery::AlreadyFine, "and now it isn't");
        assert!(backoff.due(now));
        assert_eq!(backoff.record_failure(now), Failure::First, "after working again, the next failure is reported");
        assert_eq!(backoff.retry_at, Some(now + Duration::from_secs(60)));
    }

    fn status_in(dir: &std::path::Path) -> (SyncStatus, Device) {
        let device = Device::open(dir).unwrap();
        (SyncStatus::listening_on(DEFAULT_BIND, Some(device.synced.clone())), device)
    }

    fn at(seconds: i64) -> Timestamp {
        Timestamp::from_second(1_700_000_000 + seconds).unwrap()
    }

    fn other(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    #[tokio::test]
    async fn a_device_that_synced_still_reports_it_after_a_restart() {
        let tmp = tempfile::tempdir().unwrap();
        let (before, _) = status_in(tmp.path());
        before.synced(other(1), at(0)).await;

        let (after, _) = status_in(tmp.path());
        assert_eq!(after.of(other(1)).last_synced, Some(at(0)));
        assert_eq!(after.of(other(2)).last_synced, None);
    }

    #[tokio::test]
    async fn an_unreachable_device_is_offline_and_keeps_when_it_last_synced() {
        let tmp = tempfile::tempdir().unwrap();
        let (before, _) = status_in(tmp.path());
        before.synced(other(1), at(0)).await;

        let (after, _) = status_in(tmp.path());
        let error = kura_core::Error::Unreachable("connection refused".into());
        after.failed(other(1), "connection refused", error.problem(), crate::clock::now());
        let status = after.of(other(1));
        assert_eq!(status.problem, Some(Problem::Offline));
        assert_eq!(status.last_synced, Some(at(0)));

        after.synced(other(1), at(10)).await;
        assert_eq!(after.of(other(1)).problem, None, "syncing clears the problem");
    }

    #[test]
    fn a_failure_is_a_problem_the_owner_can_act_on_or_not() {
        use kura_core::Error;
        assert_eq!(Error::Unreachable("x".into()).problem(), Problem::Offline);
        assert_eq!(Error::Refused { message: "x".into() }.problem(), Problem::Refused);
        assert_eq!(Error::HistoryDiverged("x".into()).problem(), Problem::Diverged);
        assert_eq!(Error::Sync("x".into()).problem(), Problem::Other);
    }

    #[tokio::test]
    async fn a_removed_device_loses_its_time_and_pairing_it_again_starts_fresh() {
        let tmp = tempfile::tempdir().unwrap();
        let (status, _) = status_in(tmp.path());
        status.synced(other(1), at(0)).await;
        status.synced(other(2), at(0)).await;
        status.synced(other(3), at(0)).await;

        status.forget(other(1)).await;
        let paired = [PairedDevice { fingerprint: other(2), name: "two".into(), paired_at: at(0), address: None }];
        status.keep_only(&paired, &[]).await;

        let (after, _) = status_in(tmp.path());
        assert_eq!(after.of(other(1)).last_synced, None);
        assert_eq!(after.of(other(2)).last_synced, Some(at(0)));
        assert_eq!(after.of(other(3)).last_synced, None, "a device that isn't paired anymore is dropped");
    }

    #[tokio::test]
    async fn a_time_is_written_at_most_once_a_minute_unless_the_device_was_failing() {
        let tmp = tempfile::tempdir().unwrap();
        let (status, _) = status_in(tmp.path());
        let on_disk = || status_in(tmp.path()).0.of(other(1)).last_synced;

        status.synced(other(1), at(0)).await;
        status.synced(other(1), at(30)).await;
        assert_eq!(on_disk(), Some(at(0)), "30 s later isn't worth a write");
        assert_eq!(status.of(other(1)).last_synced, Some(at(30)), "but the status is current");

        status.synced(other(1), at(61)).await;
        assert_eq!(on_disk(), Some(at(61)));

        status.failed(other(1), "isn't paired", Problem::Refused, crate::clock::now());
        status.synced(other(1), at(70)).await;
        assert_eq!(on_disk(), Some(at(70)), "recovering is written at once");
    }

    #[tokio::test]
    async fn a_missing_or_corrupt_file_means_no_times() {
        let tmp = tempfile::tempdir().unwrap();
        let (fresh, _) = status_in(tmp.path());
        assert_eq!(fresh.of(other(1)).last_synced, None);

        std::fs::write(tmp.path().join("synced.json"), b"{ not json").unwrap();
        let (corrupt, _) = status_in(tmp.path());
        assert_eq!(corrupt.of(other(1)).last_synced, None);

        corrupt.synced(other(1), at(0)).await;
        assert_eq!(status_in(tmp.path()).0.of(other(1)).last_synced, Some(at(0)), "the next write replaces it");
    }
}
