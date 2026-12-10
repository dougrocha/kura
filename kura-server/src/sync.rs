//! The sync port: `/sync/*` over TLS, for paired devices only.

use std::{
    collections::{HashMap, HashSet},
    fs,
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
use kura_core::{Hello, ImageHash, Library, PullReply, PullReport, PullRequest};
use tokio::{
    net::{TcpListener, UnixListener},
    sync::{Notify, broadcast, broadcast::error::RecvError, watch},
    task::AbortHandle,
};

use crate::{
    HttpPeer, SYNC_PORT, control,
    device::{self, Blocked, Device, Fingerprint, PairedDevice},
    discover::{self, Discovery},
    error::{ApiError, ApiResult, blocking},
    extract::{Json as JsonBody, Path},
    file,
    pair::{self, Pairing},
    tailnet::{self, Link, Node, NodeId, Tailnet},
    tls::{self, Caller},
};

/// Where sync listens unless told otherwise: every address, so paired devices
/// can reach this one.
pub const DEFAULT_BIND: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), SYNC_PORT);
/// How often the pull loop pulls from paired devices unless told otherwise.
pub const DEFAULT_EVERY: Duration = Duration::from_secs(60);

const FIND_TIMEOUT: Duration = Duration::from_secs(3);
/// How many of the user's Tailscale devices one round pulls from at a time.
const PULLS_AT_ONCE: usize = 8;
const MAX_BACKOFF: Duration = Duration::from_secs(15 * 60);
/// The longest [`SyncStatus::sync_now`] waits for its round.
const MAX_ROUND_WAIT: Duration = Duration::from_secs(30);

/// What one running sync shares between the sync port, the control socket and
/// the pull loop [`keep_in_sync`].
pub struct Context {
    pub(crate) device: Arc<Device>,
    pub(crate) link: Link,
    /// How the pulls are going: what the control socket shows, and how it starts a round.
    pub(crate) status: SyncStatus,
    pub(crate) discovery: Option<Discovery>,
    pub(crate) pairing: Pairing,
}

impl Context {
    pub fn new(device: Arc<Device>, link: Link, status: SyncStatus, discovery: Option<Discovery>) -> Arc<Self> {
        let pairing = Pairing::new(device.clone());
        Arc::new(Self { device, link, status, discovery, pairing })
    }
}

/// Something worth telling a person about the pulls [`keep_in_sync`] makes.
/// It sends an event only when there is news: a pull that applied something, a
/// device that has just started failing (not each retry), or one that works again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyncEvent {
    Synced {
        device: String,
        edits: u64,
        files: u64,
    },
    /// `why` is the same message [`DeviceStatus::last_error`] keeps.
    Failing {
        device: String,
        why: String,
        unreachable: bool,
    },
    /// A device that was failing has synced again. Sent before the `Synced`
    /// for that pull, if it applied anything.
    Recovered {
        device: String,
    },
    /// A device signed in as the same Tailscale user was reached for the first
    /// time since this started, so none joins without a word. It isn't kept:
    /// Tailscale vouches for it each time.
    Joined {
        device: String,
    },
    /// Tailscale is installed but isn't running, so only code pairings sync.
    /// Sent once each time it stops.
    TailscaleOff {
        why: String,
    },
}

/// Sync running: the sync port, its control socket and, when it came from
/// [`start`], the announcement on the network and the loop pulling from paired
/// devices. Dropping it stops all of them and removes the control socket.
pub struct Syncing {
    pub address: SocketAddr,
    /// The control socket in the device folder.
    pub control: PathBuf,
    /// The file `control` was when this made it, so it removes only that one.
    control_file: FileId,
    ctx: Arc<Context>,
    events: broadcast::Receiver<SyncEvent>,
    /// The tasks serving the sync port and the control socket, and the pull loop.
    tasks: Vec<AbortHandle>,
    not_announced: Option<String>,
}

impl Syncing {
    /// This device's name.
    pub fn name(&self) -> &str {
        self.ctx.device.key.name()
    }

    /// The short form of this device's fingerprint.
    pub fn short(&self) -> String {
        self.ctx.device.key.fingerprint().short()
    }

    /// The device this sync runs as.
    pub fn device(&self) -> &Arc<Device> {
        &self.ctx.device
    }

    /// Why devices nearby can't find this one, if announcing it failed. They can
    /// still be reached by address.
    pub fn not_announced(&self) -> Option<&str> {
        self.not_announced.as_deref()
    }

    /// How the last pulls from each paired device went, and a way to ask for another.
    pub fn status(&self) -> &SyncStatus {
        &self.ctx.status
    }

    /// The next thing the pull loop reports, starting from the first thing it
    /// reported after [`start`]. `None` once the loop is gone.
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
        // Only the socket this made: a device folder that was taken over
        // since has another's, which isn't this one's to remove.
        if file_id(&self.control).is_ok_and(|now| now == self.control_file) {
            let _ = fs::remove_file(&self.control);
        }
    }
}

/// Which file a path was: unlike the path, it tells two sockets with the same name apart.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileId {
    dev: u64,
    ino: u64,
}

fn file_id(path: &std::path::Path) -> io::Result<FileId> {
    use std::os::unix::fs::MetadataExt;
    let meta = fs::symlink_metadata(path)?;
    Ok(FileId { dev: meta.dev(), ino: meta.ino() })
}

/// Starts everything sync needs for `library`, as the device kept in
/// `device_dir`: the sync port on `bind`, the announcement on the network (not
/// for a loopback address, which nobody else can reach), and a loop that pulls
/// from every paired device, and every device of the user's on Tailscale, each
/// `every`.
pub async fn start(
    library: Library,
    device_dir: &std::path::Path,
    bind: SocketAddr,
    every: Duration,
    link: Link,
) -> kura_core::Result<Syncing> {
    let device = Arc::new(Device::open(device_dir)?);
    // Discovery is a convenience: devices can still be reached by address without it.
    let announcing = !bind.ip().is_loopback();
    let (discovery, mut not_announced) = match Discovery::new().await {
        Ok(discovery) => (Some(discovery), None),
        Err(e) => (None, announcing.then(|| e.to_string())),
    };
    // `listen` subscribes to events before the loop starts, so its first report can't be missed.
    let mut syncing = listen(bind, device, library.clone(), discovery, link).await?;
    if let Some(discovery) = syncing.ctx.discovery.as_ref().filter(|_| announcing) {
        not_announced = discovery.announce(&syncing.ctx.device, syncing.address.port()).err().map(|e| e.to_string());
    }
    syncing.not_announced = not_announced;
    syncing.tasks.push(tokio::spawn(keep_in_sync(library, syncing.ctx.clone(), every)).abort_handle());
    Ok(syncing)
}

/// How the last pulls from a paired device went.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DeviceStatus {
    pub last_synced: Option<Timestamp>,
    /// Why the last try failed; a success clears it.
    pub last_error: Option<String>,
}

/// What [`keep_in_sync`] has seen of each paired device, and a way to tell it to
/// pull now. Cloning shares it.
#[derive(Clone, Default)]
pub struct SyncStatus(Arc<StatusInner>);

struct StatusInner {
    devices: Mutex<HashMap<Fingerprint, Tracked>>,
    /// When to try each Tailscale node again, for those not yet known by certificate.
    nodes: Mutex<HashMap<NodeId, Backoff>>,
    /// The port this device's own sync listener uses, which it dials its peers on.
    port: u16,
    /// Whether the last round found Tailscale running, once there has been one.
    tailnet_up: Mutex<Option<bool>>,
    now: Notify,
    /// How many pull loops are running on this status: 0 or 1.
    loops: AtomicUsize,
    rounds: watch::Sender<Rounds>,
    events: broadcast::Sender<SyncEvent>,
}

/// How many rounds [`SyncStatus::sync_now`] asked for the pull loop has started
/// and finished. The rounds on its own schedule aren't counted: they skip
/// devices that are backing off, so they can't answer someone who asked.
#[derive(Clone, Copy, Default)]
struct Rounds {
    asked_started: u64,
    asked_finished: u64,
}

/// What is known of one device: how it went, and when to try it again.
#[derive(Default)]
struct Tracked {
    status: DeviceStatus,
    backoff: Backoff,
    /// Set once the device was reached over Tailscale.
    tailnet: Option<Seen>,
}

/// A device reached over Tailscale.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Seen {
    pub(crate) node: NodeId,
    pub(crate) name: String,
    /// Where it was reached, such as `100.103.130.84:7879`.
    pub(crate) address: String,
}

impl Default for StatusInner {
    fn default() -> Self {
        Self::listening_on(SYNC_PORT)
    }
}

impl StatusInner {
    fn listening_on(port: u16) -> Self {
        Self {
            devices: Mutex::default(),
            nodes: Mutex::default(),
            port,
            tailnet_up: Mutex::new(None),
            now: Notify::new(),
            loops: AtomicUsize::new(0),
            rounds: watch::channel(Rounds::default()).0,
            events: broadcast::channel(64).0,
        }
    }
}

impl SyncStatus {
    pub fn of(&self, fingerprint: Fingerprint) -> DeviceStatus {
        self.devices().get(&fingerprint).map(|t| t.status.clone()).unwrap_or_default()
    }

    /// Asks the pull loop for a round at once, backoff or not, and waits for it
    /// to finish: a round that starts after this call, or at most 30 s. Asking
    /// again before it starts asks for the same round. Fails at once when no
    /// loop is running rounds.
    pub async fn sync_now(&self) -> Result<(), RoundNotDone> {
        self.sync_now_within(MAX_ROUND_WAIT).await
    }

    async fn sync_now_within(&self, limit: Duration) -> Result<(), RoundNotDone> {
        if self.0.loops.load(Ordering::SeqCst) == 0 {
            return Err(RoundNotDone::NotRunning);
        }
        let mut rounds = self.0.rounds.subscribe();
        // Counting and asking under the watch's lock: a round that starts
        // between the two can't be mistaken for the one asked for.
        let mut wanted = 0;
        self.0.rounds.send_modify(|r| {
            wanted = r.asked_started + 1;
            self.0.now.notify_one();
        });
        let finished = tokio::time::timeout(limit, rounds.wait_for(|r| r.asked_finished >= wanted)).await.is_ok();
        if finished { Ok(()) } else { Err(RoundNotDone::Running) }
    }

    fn asked_round_started(&self) {
        self.0.rounds.send_modify(|r| r.asked_started += 1);
    }

    fn asked_round_finished(&self) {
        self.0.rounds.send_modify(|r| r.asked_finished += 1);
    }

    /// Notes that a pull loop is running until the guard drops.
    fn looping(&self) -> Looping {
        self.0.loops.fetch_add(1, Ordering::SeqCst);
        Looping(self.clone())
    }

    /// What [`keep_in_sync`] reports from now on.
    pub fn events(&self) -> broadcast::Receiver<SyncEvent> {
        self.0.events.subscribe()
    }

    pub(crate) fn forget(&self, fingerprint: Fingerprint) {
        self.devices().remove(&fingerprint);
    }

    /// A status for a device whose sync listener is on `port`, which it dials its peers on.
    pub(crate) fn listening_on(port: u16) -> Self {
        Self(Arc::new(StatusInner::listening_on(port)))
    }

    /// The port to dial a device of the user's on: this device's own.
    pub(crate) fn port(&self) -> u16 {
        self.0.port
    }

    /// Notes that the device with `fingerprint` was reached as `seen`; true if
    /// it had not been before.
    pub(crate) fn reached_over_tailnet(&self, fingerprint: Fingerprint, seen: Seen) -> bool {
        let mut devices = self.devices();
        let tracked = devices.entry(fingerprint).or_default();
        tracked.tailnet.replace(seen).is_none()
    }

    /// The devices reached over Tailscale, and as what.
    pub(crate) fn seen_over_tailnet(&self) -> Vec<(Fingerprint, Seen)> {
        let devices = self.devices();
        devices.iter().filter_map(|(fingerprint, t)| Some((*fingerprint, t.tailnet.clone()?))).collect()
    }

    /// Notes whether Tailscale is running; true when it has just stopped.
    fn tailnet_running(&self, running: bool) -> bool {
        let before = self.0.tailnet_up.lock().expect("no panics while held").replace(running);
        before != Some(running) && !running
    }

    fn node_due(&self, node: &NodeId, now: Instant) -> bool {
        self.0.nodes.lock().expect("no panics while held").get(node).is_none_or(|b| b.due(now))
    }

    fn node_reached(&self, node: &NodeId) {
        self.0.nodes.lock().expect("no panics while held").remove(node);
    }

    fn node_failed(&self, node: &NodeId, now: Instant) {
        self.0.nodes.lock().expect("no panics while held").entry(node.clone()).or_default().starts_failing(now);
    }

    /// Nobody listening is fine: the news is for whoever is watching.
    fn tell(&self, event: SyncEvent) {
        let _ = self.0.events.send(event);
    }

    /// Forgets the devices that are neither paired nor reached over Tailscale and
    /// still welcome there.
    fn keep_only(&self, paired: &[PairedDevice], blocked: &[Blocked]) {
        self.devices().retain(|fingerprint, tracked| {
            let removed = |b: &Blocked| {
                b.fingerprint == *fingerprint
                    || tracked.tailnet.as_ref().is_some_and(|seen| b.node.as_ref() == Some(&seen.node))
            };
            let paired = paired.iter().any(|d| d.fingerprint == *fingerprint);
            paired || tracked.tailnet.is_some() && !blocked.iter().any(removed)
        });
    }

    /// Whether `fingerprint` is to be tried in a round nobody asked for.
    fn due(&self, fingerprint: Fingerprint, now: Instant) -> bool {
        self.devices().get(&fingerprint).is_none_or(|t| t.backoff.due(now))
    }

    /// Notes a pull that worked; true if the device had been failing.
    fn synced(&self, fingerprint: Fingerprint) -> bool {
        let mut devices = self.devices();
        let tracked = devices.entry(fingerprint).or_default();
        tracked.status = DeviceStatus { last_synced: Some(Timestamp::now()), last_error: None };
        tracked.backoff.succeeded()
    }

    /// Notes a pull that failed; true if the device wasn't failing before.
    fn failed(&self, fingerprint: Fingerprint, why: &str, now: Instant) -> bool {
        let mut devices = self.devices();
        let tracked = devices.entry(fingerprint).or_default();
        tracked.status.last_error = Some(why.to_owned());
        tracked.backoff.starts_failing(now)
    }

    fn devices(&self) -> std::sync::MutexGuard<'_, HashMap<Fingerprint, Tracked>> {
        self.0.devices.lock().expect("no panics while held")
    }
}

/// Why [`SyncStatus::sync_now`] has nothing to report.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoundNotDone {
    /// The round it asked for is still going after the longest it waits.
    Running,
    /// No pull loop is running on this status.
    NotRunning,
}

/// Held by a running pull loop, so [`SyncStatus::sync_now`] knows someone
/// will answer.
struct Looping(SyncStatus);

impl Drop for Looping {
    fn drop(&mut self) {
        self.0.0.loops.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Starts serving `library` on `address`: sync to paired devices and to the
/// user's own devices on Tailscale, and pairing to anyone while a window is open. Also serves the control routes (see the
/// `control` module) on a Unix socket in the device folder. It doesn't pull: that is [`start`].
pub async fn listen(
    address: SocketAddr,
    device: Arc<Device>,
    library: Library,
    discovery: Option<Discovery>,
    link: Link,
) -> kura_core::Result<Syncing> {
    let config = tls::server_config(&device.key)?;
    let listener = TcpListener::bind(address).await.map_err(|e| bind_error(address, e))?;
    let local = listener.local_addr().map_err(|e| bind_error(address, e))?;

    let socket = std::path::absolute(device::socket_path(&device.dir)).map_err(|e| socket_error(&device.dir, e))?;
    let dir = device.dir.clone();
    let claimed = socket.clone();
    let (control, control_file) = blocking(move || claim_socket(&dir, &claimed)).await?;
    let control = UnixListener::from_std(control).map_err(|e| socket_error(&socket, e))?;

    let ctx = Context::new(device, link, SyncStatus::listening_on(local.port()), discovery);
    let app = router(ctx.clone()).merge(pair::router(ctx.pairing.clone())).with_state(library);
    let serving = tokio::spawn(tls::serve(listener, config, app, ctx.link.clone()));
    let routes = control::router(ctx.clone());
    let controlling = tokio::spawn(async move {
        if let Err(e) = axum::serve(control, routes).await {
            kura_core::warn(format!("the sync control socket stopped: {e}"));
        }
    });
    Ok(Syncing {
        address: local,
        control: socket,
        control_file,
        events: ctx.status.events(),
        ctx,
        tasks: vec![serving.abort_handle(), controlling.abort_handle()],
        not_announced: None,
    })
}

/// Binds the control socket `socket` of the device folder `dir`. A socket left
/// by a run that crashed refuses connections and is replaced; one that answers
/// belongs to a sync server still running on this folder, which is left alone.
/// The folder's lock is held throughout, so two starting together can't each
/// remove the other's socket.
fn claim_socket(
    dir: &std::path::Path,
    socket: &std::path::Path,
) -> kura_core::Result<(std::os::unix::net::UnixListener, FileId)> {
    let _lock = device::lock(dir)?;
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

fn socket_error(socket: &std::path::Path, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync control requests on {}: {e}", socket.display()))
}

fn router(ctx: Arc<Context>) -> Router<Library> {
    Router::new()
        .route("/sync/hello", get(hello))
        .route("/sync/pull", post(pull))
        .route("/sync/files/{hash}", get(file))
        .route_layer(middleware::from_fn_with_state(ctx, require_trusted))
}

/// Lets a request through when its caller is paired, or Tailscale vouches for
/// it and it wasn't removed. This is asked again on every request.
async fn require_trusted(
    State(ctx): State<Arc<Context>>,
    Extension(caller): Extension<Caller>,
    request: Request,
    next: Next,
) -> Response {
    // Trust reads paired.json, blocked.json and the config file.
    let (device, link, who) = (ctx.device.clone(), ctx.link.clone(), caller.clone());
    match blocking(move || device.trust(&who, link.enabled())).await {
        Ok(Some(_)) => next.run(request).await,
        // The caller isn't trusted, so its name is unknown: its fingerprint stands in.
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

async fn hello(State(lib): State<Library>) -> ApiResult<Json<Hello>> {
    Ok(Json(lib.sync_hello().await?))
}

async fn pull(State(lib): State<Library>, JsonBody(body): JsonBody<PullRequest>) -> ApiResult<Json<PullReply>> {
    Ok(Json(lib.sync_pull(&body.have, body.limit).await?))
}

async fn file(State(lib): State<Library>, Path(hash): Path<String>, headers: HeaderMap) -> ApiResult<Response> {
    let hash: ImageHash = hash.parse()?;
    file::respond(lib.open_file(hash).await?, &headers).await
}

/// Pulls from `peer`, or repairs this library from it when `repair` is set.
pub async fn pull_peer(library: &Library, peer: &HttpPeer, repair: bool) -> kura_core::Result<PullReport> {
    if repair { library.repair_from(peer).await } else { library.pull_from(peer).await }
}

/// Pulls from `them`, a paired device: at the address kept for it when that
/// answers, else wherever it is found on this network. The connection is pinned
/// to its fingerprint. Returns the address the pull used; when it isn't the one
/// kept, it is kept now.
pub async fn pull_device(
    library: &Library,
    device: &Device,
    discovery: Option<&Discovery>,
    them: &PairedDevice,
    repair: bool,
) -> kura_core::Result<(PullReport, String)> {
    let kept_error = match &them.address {
        Some(address) => {
            let peer = HttpPeer::connect_pinned(address, device, them.fingerprint)?;
            match pull_peer(library, &peer, repair).await {
                Err(e) if e.is_unreachable() => e,
                pulled => return Ok((pulled?, address.clone())),
            }
        }
        None => kura_core::Error::Sync(format!(
            "{} has no address kept and wasn't found nearby: pass its address",
            them.name
        )),
    };
    match discover::find(discovery, them.fingerprint, FIND_TIMEOUT).await {
        Ok(Some(nearby)) if Some(&nearby.address) != them.address.as_ref() => {
            let peer = HttpPeer::connect_pinned(&nearby.address, device, them.fingerprint)?;
            let report = pull_peer(library, &peer, repair).await?;
            // It takes the device lock, which another process may hold.
            let (paired, fingerprint, address) = (device.paired.clone(), them.fingerprint, nearby.address.clone());
            blocking(move || paired.set_address(fingerprint, &address)).await?;
            Ok((report, nearby.address))
        }
        _ => Err(kept_error),
    }
}

/// Pulls from every paired device and every device of the user's on Tailscale
/// right away and then every `every`, forever, noting in `status` how each
/// went. The paired list is read each round, so pairing and unpairing take
/// effect. A device that fails is left alone for longer each time, up to 15
/// minutes, except in a round `status` was asked for with
/// [`SyncStatus::sync_now`], which tries every device.
/// A device whose history forked is reported, never repaired: that gives up
/// one device's edits, which is for a person to decide.
///
/// Spawn the returned future: it counts as running from this call on, so a
/// `sync_now` made before the task is first polled still gets its round.
pub fn keep_in_sync(library: Library, ctx: Arc<Context>, every: Duration) -> impl Future<Output = ()> + Send + 'static {
    let looping = ctx.status.looping();
    async move {
        let _looping = looping;
        let mut rounds = tokio::time::interval(every);
        rounds.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            // Someone asking comes first: a round due on the schedule is no answer to them.
            let asked = tokio::select! {
                biased;
                () = ctx.status.0.now.notified() => true,
                _ = rounds.tick() => false,
            };
            if asked {
                ctx.status.asked_round_started();
            }
            round(&library, &ctx, asked).await;
            if asked {
                ctx.status.asked_round_finished();
            }
        }
    }
}

/// One pass over the user's devices on Tailscale, then the paired devices not
/// reached that way; `asked` tries even those backing off.
async fn round(library: &Library, ctx: &Context, asked: bool) {
    let Context { device, status, discovery, .. } = ctx;
    let lists = device.clone();
    let (paired, blocked) =
        match blocking(move || Ok::<_, kura_core::Error>((lists.paired.list()?, lists.blocked.list()?))).await {
            Ok(lists) => lists,
            Err(e) => {
                kura_core::warn(format!("can't read the paired devices: {e}"));
                return;
            }
        };
    status.keep_only(&paired, &blocked);
    let reached = pull_over_tailnet(library, ctx, &paired, &blocked, asked).await;
    for them in &paired {
        if reached.contains(&them.fingerprint) || !asked && !status.due(them.fingerprint, Instant::now()) {
            continue;
        }
        match pull_device(library, device, discovery.as_ref(), them, false).await {
            Ok((report, _)) => report_pulled(status, &them.name, them.fingerprint, &report),
            Err(e) => report_failed(status, &them.name, them.fingerprint, &e),
        }
    }
}

fn report_pulled(status: &SyncStatus, name: &str, fingerprint: Fingerprint, report: &PullReport) {
    if status.synced(fingerprint) {
        status.tell(SyncEvent::Recovered { device: name.to_owned() });
    }
    if report.applied > 0 || report.files > 0 {
        let (edits, files) = (report.applied as u64, report.files as u64);
        status.tell(SyncEvent::Synced { device: name.to_owned(), edits, files });
    }
}

fn report_failed(status: &SyncStatus, name: &str, fingerprint: Fingerprint, error: &kura_core::Error) {
    let why = reason(error);
    if status.failed(fingerprint, &why, Instant::now()) {
        let (device, unreachable) = (name.to_owned(), error.is_unreachable());
        status.tell(SyncEvent::Failing { device, why, unreachable });
    }
}

/// Pulls from each device signed in as this user that Tailscale lists, apart from
/// those removed, and returns the certificates it reached. Does nothing
/// with `sync.tailscale` off or Tailscale not running.
async fn pull_over_tailnet(
    library: &Library,
    ctx: &Context,
    paired: &[PairedDevice],
    blocked: &[Blocked],
    asked: bool,
) -> HashSet<Fingerprint> {
    let Context { device, link, status, .. } = ctx;
    let mut reached = HashSet::new();
    if !link.is_enabled().await {
        return reached;
    }
    let state = link.status().await;
    let running = matches!(state, Tailnet::Running { .. });
    if status.tailnet_running(running)
        && let Tailnet::Off { why, installed: true } = &state
    {
        status.tell(SyncEvent::TailscaleOff { why: why.clone() });
    }
    let Tailnet::Running { me, peers, .. } = state else { return reached };
    let removed = |node: &Node| blocked.iter().any(|b| b.node.as_ref() == Some(&node.id));
    // A device paired with a code keeps its paired name, so its events agree whichever route reached it.
    let name = |fingerprint: Fingerprint, node: &Node| {
        paired.iter().find(|d| d.fingerprint == fingerprint).map_or(node.name.clone(), |d| d.name.clone())
    };
    let mut targets = Vec::new();
    for node in &peers {
        let wanted = node.online && tailnet::is_mine(&me, node) && !removed(node);
        if wanted
            && (asked || status.node_due(&node.id, Instant::now()))
            && let Some((remote, local)) = tailnet::route(&me, node, status.port())
        {
            targets.push((node, remote.to_string(), local));
        }
    }
    // Pulled at once: one that never answers holds up its pull for the connect
    // timeout, and a round that waited for each in turn would outlast what
    // `sync_now` waits for. What each pull found is noted here, one at a time.
    let mut waiting = targets.into_iter();
    let mut pulls = FuturesUnordered::new();
    loop {
        while pulls.len() < PULLS_AT_ONCE
            && let Some((node, address, local)) = waiting.next()
        {
            pulls.push(async move {
                let pulled = pull_node(library, device, &address, local).await;
                (node, address, pulled)
            });
        }
        let Some((node, address, pulled)) = pulls.next().await else { break };
        match pulled {
            (Ok(report), Some(fingerprint)) => {
                status.node_reached(&node.id);
                let seen = Seen { node: node.id.clone(), name: node.name.clone(), address };
                let first = status.reached_over_tailnet(fingerprint, seen);
                if first && !paired.iter().any(|d| d.fingerprint == fingerprint) {
                    status.tell(SyncEvent::Joined { device: node.name.clone() });
                }
                reached.insert(fingerprint);
                report_pulled(status, &name(fingerprint, node), fingerprint, &report);
            }
            // A pull that worked shows a certificate.
            (Ok(_), None) => {}
            (Err(e), fingerprint) => {
                status.node_failed(&node.id, Instant::now());
                // A node that never answered like Kura (an iPhone) isn't news; one that did, is.
                if let Some(fingerprint) =
                    fingerprint.filter(|f| status.seen_over_tailnet().iter().any(|(s, _)| s == f))
                {
                    report_failed(status, &name(fingerprint, node), fingerprint, &e);
                }
            }
        }
    }
    reached
}

/// Pulls from the Tailscale node at `address`, leaving from `local`; with the
/// certificate it showed, if it got that far.
async fn pull_node(
    library: &Library,
    device: &Device,
    address: &str,
    local: IpAddr,
) -> (kura_core::Result<PullReport>, Option<Fingerprint>) {
    match HttpPeer::build(address, device, tls::Pin::Tailnet(device.blocked.clone()), Some(local)) {
        Ok(peer) => (pull_peer(library, &peer, false).await, peer.fingerprint()),
        Err(e) => (Err(e), None),
    }
}

/// What went wrong, for a person: a sync error without the "sync failed: " all of them start with.
fn reason(error: &kura_core::Error) -> String {
    match error {
        kura_core::Error::Sync(why) | kura_core::Error::Unreachable(why) => why.clone(),
        other => other.to_string(),
    }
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

    fn starts_failing(&mut self, now: Instant) -> bool {
        self.failures += 1;
        self.retry_at = Some(now + wait_after(self.failures));
        self.failures == 1
    }

    /// Forgets the failures; true if there were any.
    fn succeeded(&mut self) -> bool {
        let was_failing = self.failures > 0;
        *self = Self::default();
        was_failing
    }
}

fn wait_after(failures: u32) -> Duration {
    let minutes = 1u64 << failures.saturating_sub(1).min(4);
    Duration::from_secs(minutes * 60).min(MAX_BACKOFF)
}

#[cfg(test)]
mod tests {
    use kura_core::LibraryPaths;

    use super::*;
    use crate::tailnet::{Tailscale, UserId};

    /// A library and device in `root`, paired with a second device that nothing listens for.
    async fn node_with_dead_peer(root: &std::path::Path) -> (Library, Arc<Device>, Fingerprint) {
        let paths = LibraryPaths::under(root);
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let library = Library::open(paths).await.unwrap();
        let other = Device::open(&root.join("other")).unwrap();
        let fingerprint = other.key.fingerprint();
        let peer = PairedDevice {
            fingerprint,
            name: "other".into(),
            paired_at: Timestamp::now(),
            address: Some("127.0.0.1:1".into()),
        };
        device.paired.add(peer).unwrap();
        (library, device, fingerprint)
    }

    /// Starts sync on `library` as the device kept in `dir`, on any port.
    async fn listen_as(dir: &std::path::Path, library: &Library) -> kura_core::Result<Syncing> {
        let device = Arc::new(Device::open(dir).unwrap());
        let settings = kura_core::ConfigFile::at(dir.join("config.toml"));
        let local = SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 0);
        listen(local, device, library.clone(), None, Link::real(settings)).await
    }

    async fn answers(dir: &std::path::Path) -> bool {
        let this = control::ask::<serde_json::Value>(dir, reqwest::Method::GET, "/sync/device").await.unwrap();
        this.is_some()
    }

    #[tokio::test]
    async fn a_second_sync_on_one_device_folder_leaves_the_first_ones_control_socket_alone() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open(paths).await.unwrap();

        let first = listen_as(&dir, &library).await.unwrap();
        let socket_before = file_id(&first.control).unwrap();
        let err = listen_as(&dir, &library).await.err().expect("the folder's socket is in use");
        assert!(err.to_string().contains("already running"), "{err}");
        assert_eq!(file_id(&first.control).unwrap(), socket_before, "the socket was replaced");
        assert!(answers(&dir).await);

        drop(first);
        assert!(!answers(&dir).await, "dropping the first removes its socket");
    }

    #[tokio::test]
    async fn a_socket_left_by_a_crashed_run_is_replaced() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open(paths).await.unwrap();
        Device::open(&dir).unwrap();
        // Bound and then dropped without removing the file: nothing answers on it.
        drop(std::os::unix::net::UnixListener::bind(device::socket_path(&dir)).unwrap());
        assert!(!answers(&dir).await);

        let syncing = listen_as(&dir, &library).await.unwrap();
        assert!(answers(&dir).await);
        drop(syncing);
    }

    #[tokio::test]
    async fn dropping_sync_leaves_a_socket_that_someone_else_made_since() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let dir = paths.device.clone();
        let library = Library::open(paths).await.unwrap();
        let first = listen_as(&dir, &library).await.unwrap();

        // Another process took the name after the first's socket went.
        fs::remove_file(&first.control).unwrap();
        let _theirs = std::os::unix::net::UnixListener::bind(&first.control).unwrap();
        drop(first);
        assert!(device::socket_path(&dir).exists(), "the first removed a socket that wasn't its own");
    }

    /// Makes reading `file` block, as a slow disk or a held lock would, until a
    /// thread has seen `ticks` reach 5 (the runtime kept running) or 3 s pass.
    /// Joining it gives what `ticks` was when the file was let through, which is
    /// under 5 when the read held up the runtime, or `None` if nothing read the
    /// file at all.
    fn hold_reads_until_ticked(
        file: &std::path::Path,
        ticks: Arc<AtomicUsize>,
    ) -> std::thread::JoinHandle<Option<usize>> {
        use std::{
            ffi::CString,
            io::Write,
            os::unix::{ffi::OsStrExt, fs::OpenOptionsExt},
        };
        let _ = fs::remove_file(file);
        let path = CString::new(file.as_os_str().as_bytes()).unwrap();
        // SAFETY: `path` is a valid NUL-terminated path that outlives the call.
        assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
        let file = file.to_owned();
        std::thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(3);
            while ticks.load(Ordering::SeqCst) < 5 && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
            let seen = ticks.load(Ordering::SeqCst);
            let give_up = Instant::now() + Duration::from_secs(5);
            loop {
                // Opening for writing without waiting fails until a reader is waiting to open it.
                match fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open(&file) {
                    Ok(mut fifo) => {
                        // An empty list is what the reader gets.
                        fifo.write_all(b"[]").unwrap();
                        return Some(seen);
                    }
                    Err(e) if e.raw_os_error() == Some(libc::ENXIO) && Instant::now() < give_up => {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => return None,
                }
            }
        })
    }

    /// A task that counts every 5 ms for as long as the runtime runs it.
    fn tick() -> (Arc<AtomicUsize>, tokio::task::JoinHandle<()>) {
        let ticks = Arc::new(AtomicUsize::new(0));
        let counting = ticks.clone();
        let task = tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(5)).await;
                counting.fetch_add(1, Ordering::SeqCst);
            }
        });
        (ticks, task)
    }

    #[tokio::test]
    async fn checking_who_a_caller_is_doesnt_hold_up_the_runtime() {
        use tower::ServiceExt;
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let library = Library::open(paths).await.unwrap();
        let settings = kura_core::ConfigFile::at(tmp.path().join("config.toml"));
        let ctx = Context::new(device.clone(), Link::real(settings), SyncStatus::default(), None);
        let stranger = Caller {
            fingerprint: Device::open(&tmp.path().join("other")).unwrap().key.fingerprint(),
            address: "127.0.0.1:1".parse().unwrap(),
            node: None,
        };
        let app = router(ctx).layer(Extension(stranger)).with_state(library);

        let (ticks, ticker) = tick();
        let at_release = hold_reads_until_ticked(&device.dir.join("paired.json"), ticks);
        let request = Request::builder().uri("/sync/hello").body(axum::body::Body::empty()).unwrap();
        let response = app.oneshot(request).await.unwrap();
        ticker.abort();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        let ticked = at_release.join().unwrap().expect("the paired list was never read");
        assert!(ticked >= 5, "the runtime did nothing else while the paired list was being read");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 1)]
    async fn checking_the_server_it_connected_to_doesnt_hold_up_the_runtime() {
        let tmp = tempfile::tempdir().unwrap();
        let theirs = LibraryPaths::under(tmp.path().join("theirs"));
        let server = listen_as(&theirs.device, &Library::open(theirs.clone()).await.unwrap()).await.unwrap();
        let mine = Device::open(&tmp.path().join("mine")).unwrap();

        let (ticks, ticker) = tick();
        let at_release = hold_reads_until_ticked(&mine.dir.join("blocked.json"), ticks);
        let pin = tls::Pin::Tailnet(mine.blocked.clone());
        let peer = HttpPeer::build(&server.address.to_string(), &mine, pin, None).unwrap();
        // That device doesn't know this one, so it refuses: the connection is what is being timed.
        // On a worker, as a server's pulls are (the test's own thread isn't one).
        let _ = tokio::spawn(async move { kura_core::Peer::hello(&peer).await }).await;
        ticker.abort();
        let ticked = at_release.join().unwrap().expect("the block list was never read");
        assert!(ticked >= 5, "the runtime did nothing else while the block list was being read");
    }

    /// Tailscale as a fixed tailnet: this device, and `others` signed in as the same user.
    struct Fixed(Tailnet);

    impl Tailscale for Fixed {
        fn status(&self) -> futures::future::BoxFuture<'_, Tailnet> {
            Box::pin(async { self.0.clone() })
        }

        fn whois(&self, _: IpAddr) -> futures::future::BoxFuture<'_, Option<Node>> {
            Box::pin(async { None })
        }
    }

    /// `127.0.0.1` as this device and `127.0.0.2` and up as the user's other devices.
    fn loopback_tailnet(others: u8) -> Tailnet {
        let node = |n: u8| Node {
            id: NodeId(format!("node{n}")),
            user: UserId(1),
            name: format!("device{n}"),
            ips: vec![Ipv4Addr::new(127, 0, 0, n).into()],
            tagged: false,
            online: true,
        };
        Tailnet::Running { me: node(1), login: "me@example.com".into(), peers: (2..2 + others).map(node).collect() }
    }

    /// Whether this machine answers on 127.0.0.2 to 127.0.0.9, where the tailnet
    /// tests put their devices. Linux answers on all of 127.0.0.0/8; macOS only on
    /// 127.0.0.1 until `just loopback` adds the rest, so there those tests skip.
    fn loopback_aliases() -> bool {
        if cfg!(target_os = "macos") && std::net::TcpListener::bind("127.0.0.9:0").is_err() {
            eprintln!("skipped: 127.0.0.2-9 aren't on lo0; run `just loopback` to run this test");
            return false;
        }
        true
    }

    /// Nodes of a tailnet on loopback that accept a connection and say nothing,
    /// like a device that is asleep: each pull holds for the connect timeout.
    /// Returns the port they listen on and how many have been connected to.
    async fn silent_nodes(others: u8) -> (u16, Arc<AtomicUsize>) {
        let connected = Arc::new(AtomicUsize::new(0));
        let first = TcpListener::bind((Ipv4Addr::new(127, 0, 0, 2), 0)).await.unwrap();
        let port = first.local_addr().unwrap().port();
        let mut listeners = vec![first];
        for n in 3..2 + others {
            listeners.push(TcpListener::bind((Ipv4Addr::new(127, 0, 0, n), port)).await.unwrap());
        }
        for listener in listeners {
            let connected = connected.clone();
            tokio::spawn(async move {
                let mut held = Vec::new();
                while let Ok((stream, _)) = listener.accept().await {
                    connected.fetch_add(1, Ordering::SeqCst);
                    held.push(stream);
                }
            });
        }
        (port, connected)
    }

    async fn round_over(
        root: &std::path::Path,
        tailnet: Tailnet,
        port: u16,
    ) -> (Arc<Context>, Library, impl Future<Output = HashSet<Fingerprint>> + Send + 'static) {
        let paths = LibraryPaths::under(root);
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let library = Library::open(paths).await.unwrap();
        let settings = kura_core::ConfigFile::at(root.join("config.toml"));
        let link = Link::new(Fixed(tailnet), settings);
        let ctx = Context::new(device, link, SyncStatus::listening_on(port), None);
        let (lib, context) = (library.clone(), ctx.clone());
        (ctx, library, async move { pull_over_tailnet(&lib, &context, &[], &[], true).await })
    }

    #[tokio::test]
    async fn the_devices_on_tailscale_are_pulled_from_at_once_not_one_after_another() {
        if !loopback_aliases() {
            return;
        }
        let tmp = tempfile::tempdir().unwrap();
        let (port, connected) = silent_nodes(3).await;
        let (_ctx, _library, round) = round_over(tmp.path(), loopback_tailnet(3), port).await;
        let round = tokio::spawn(round);

        // One after another, the second connects 5 s after the first, when the first gives up.
        let all = async {
            while connected.load(Ordering::SeqCst) < 3 {
                tokio::time::sleep(Duration::from_millis(10)).await
            }
        };
        let together = tokio::time::timeout(Duration::from_secs(2), all).await;
        round.abort();
        assert!(together.is_ok(), "only {} of 3 devices were tried within 2 s", connected.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn each_device_on_tailscale_that_fails_backs_off_on_its_own() {
        let tmp = tempfile::tempdir().unwrap();
        // Nothing listens at these addresses, so each refuses at once.
        let tailnet = loopback_tailnet(3);
        let port = {
            let spare = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            spare.local_addr().unwrap().port()
        };
        let (ctx, _library, round) = round_over(tmp.path(), tailnet, port).await;
        assert!(round.await.is_empty());

        let now = Instant::now();
        for n in 2..5 {
            let node = NodeId(format!("node{n}"));
            assert!(!ctx.status.node_due(&node, now), "node{n} wasn't backed off");
        }
        assert!(ctx.status.node_due(&NodeId("node9".into()), now));
    }

    #[tokio::test]
    async fn sync_now_is_answered_by_a_round_it_asked_for_so_a_backed_off_device_was_tried() {
        let tmp = tempfile::tempdir().unwrap();
        let (library, device, other) = node_with_dead_peer(tmp.path()).await;
        let status = SyncStatus::default();
        // The device is backing off, so a round on the schedule skips it.
        assert!(status.failed(other, "earlier", Instant::now()));
        // The first round on the schedule is due at once, and the next an hour away.
        let settings = kura_core::ConfigFile::at(tmp.path().join("config.toml"));
        settings.set("sync.tailscale", "false").unwrap();
        let link = Link::real(settings);
        let ctx = Context::new(device, link, status.clone(), None);
        let looping = tokio::spawn(keep_in_sync(library, ctx, Duration::from_secs(3600)));

        let asked_at = Timestamp::now();
        status.sync_now().await.unwrap();
        let after = status.of(other);
        assert_ne!(after.last_error.as_deref(), Some("earlier"), "the round that answered never tried the device");
        assert!(after.last_error.is_some() && Timestamp::now() >= asked_at);
        looping.abort();
    }

    #[tokio::test]
    async fn sync_now_gives_up_when_the_round_takes_too_long_and_when_no_loop_runs() {
        let status = SyncStatus::default();
        assert_eq!(status.sync_now().await, Err(RoundNotDone::NotRunning));

        // Something counts as running rounds, but never starts one.
        let _looping = status.looping();
        let waited = status.sync_now_within(Duration::from_millis(50)).await;
        assert_eq!(waited, Err(RoundNotDone::Running));
    }

    #[test]
    fn a_failing_device_is_retried_after_1_2_4_8_then_15_minutes_until_it_works() {
        let minutes = |failures| wait_after(failures).as_secs() / 60;
        assert_eq!((1..=7).map(minutes).collect::<Vec<_>>(), [1, 2, 4, 8, 15, 15, 15]);

        let now = Instant::now();
        let mut backoff = Backoff::default();
        assert!(backoff.due(now));
        assert!(backoff.starts_failing(now), "the first failure is the one to report");
        assert!(!backoff.starts_failing(now), "later ones are not");
        assert!(!backoff.due(now + Duration::from_secs(60)));
        assert!(backoff.due(now + Duration::from_secs(120)));
        assert!(backoff.succeeded(), "it was failing");
        assert!(!backoff.succeeded(), "and now it isn't");
        assert!(backoff.due(now));
        assert!(backoff.starts_failing(now), "after working again, the next failure is reported");
        assert_eq!(backoff.retry_at, Some(now + Duration::from_secs(60)));
    }
}
