//! The sync port: `/sync/*` over TLS, for paired devices only.

use std::{
    collections::HashMap,
    fs, io,
    net::SocketAddr,
    path::PathBuf,
    sync::{Arc, Mutex},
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
use jiff::Timestamp;
use kura_core::{Hello, ImageHash, Library, Peer, PullReply, PullReport, PullRequest};
use tokio::{
    net::{TcpListener, UnixListener},
    sync::{Notify, broadcast},
    task::{AbortHandle, JoinHandle},
};

use crate::{
    HttpPeer, control,
    device::{self, Device, Fingerprint, PairedDevice, PairedDevices},
    discover,
    error::{ApiError, ApiResult},
    extract::{Json as JsonBody, Path},
    file,
    pair::{self, Pairing},
    tls::{self, Caller},
};

const FIND_TIMEOUT: Duration = Duration::from_secs(3);
const MAX_BACKOFF: Duration = Duration::from_secs(15 * 60);

/// A running sync port.
pub struct SyncServer {
    pub address: SocketAddr,
    /// The control socket in the device folder.
    pub control: PathBuf,
    /// Hand this to [`keep_in_sync`], so the control socket can show how it is
    /// going and start a round.
    pub status: SyncStatus,
    /// The tasks serving the sync port and the control socket.
    tasks: [AbortHandle; 2],
}

/// Something worth telling a person about the pulls [`keep_in_sync`] makes.
/// It sends an event only when there is news: a pull that applied something, or
/// a device that has just started failing (not each retry).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyncEvent {
    Synced { device: String, edits: u64, files: u64 },
    Failing { device: String, why: String },
}

/// Sync running: the sync port, its control socket, the announcement on the
/// network and the loop pulling from paired devices. Dropping it stops all of
/// them and removes the control socket.
pub struct Syncing {
    server: SyncServer,
    name: String,
    short: String,
    pulling: JoinHandle<()>,
    // Held so the device stays findable until this is dropped.
    _announced: Option<discover::Announcement>,
    not_announced: Option<String>,
}

impl Syncing {
    pub fn address(&self) -> SocketAddr {
        self.server.address
    }

    /// The control socket in the device folder.
    pub fn control(&self) -> &std::path::Path {
        &self.server.control
    }

    /// This device's name.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// The short form of this device's fingerprint.
    pub fn short(&self) -> &str {
        &self.short
    }

    /// Why devices nearby can't find this one, if announcing it failed. They can
    /// still be reached by address.
    pub fn not_announced(&self) -> Option<&str> {
        self.not_announced.as_deref()
    }

    /// What the pull loop reports from now on.
    pub fn events(&self) -> broadcast::Receiver<SyncEvent> {
        self.server.status.events()
    }
}

impl Drop for Syncing {
    fn drop(&mut self) {
        self.pulling.abort();
        for task in &self.server.tasks {
            task.abort();
        }
        let _ = fs::remove_file(&self.server.control);
    }
}

/// Starts everything sync needs for `library`: the sync port on `bind`, the
/// announcement on the network (not for a loopback address, which nobody else
/// can reach), and a loop that pulls from every paired device each `every`.
pub async fn start(library: Library, device: Device, bind: SocketAddr, every: Duration) -> kura_core::Result<Syncing> {
    let server = listen(bind, &device, library.clone()).await?;
    let (mut announced, mut not_announced) = (None, None);
    // Discovery is a convenience: devices can still be reached by address without it.
    if !server.address.ip().is_loopback() {
        match discover::announce(&device, server.address.port()).await {
            Ok(announcement) => announced = Some(announcement),
            Err(e) => not_announced = Some(e.to_string()),
        }
    }
    let (name, short) = (device.key.name().to_owned(), device.key.fingerprint().short());
    let pulling = tokio::spawn(keep_in_sync(library, device, every, server.status.clone()));
    Ok(Syncing { server, name, short, pulling, _announced: announced, not_announced })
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
    devices: Mutex<HashMap<Fingerprint, DeviceStatus>>,
    now: Notify,
    events: broadcast::Sender<SyncEvent>,
}

impl Default for StatusInner {
    fn default() -> Self {
        Self { devices: Mutex::default(), now: Notify::new(), events: broadcast::channel(64).0 }
    }
}

impl SyncStatus {
    pub fn of(&self, fingerprint: Fingerprint) -> DeviceStatus {
        self.devices().get(&fingerprint).cloned().unwrap_or_default()
    }

    /// Asks the pull loop for a round at once, backoff or not. It doesn't wait
    /// for the round; asking again before it starts adds nothing.
    pub fn sync_now(&self) {
        self.0.now.notify_one();
    }

    /// What [`keep_in_sync`] reports from now on.
    pub fn events(&self) -> broadcast::Receiver<SyncEvent> {
        self.0.events.subscribe()
    }

    pub(crate) fn forget(&self, fingerprint: Fingerprint) {
        self.devices().remove(&fingerprint);
    }

    /// Nobody listening is fine: the news is for whoever is watching.
    fn tell(&self, event: SyncEvent) {
        let _ = self.0.events.send(event);
    }

    fn keep_only(&self, paired: &[PairedDevice]) {
        self.devices().retain(|fingerprint, _| paired.iter().any(|d| d.fingerprint == *fingerprint));
    }

    fn synced(&self, fingerprint: Fingerprint) {
        self.devices().insert(fingerprint, DeviceStatus { last_synced: Some(Timestamp::now()), last_error: None });
    }

    fn failed(&self, fingerprint: Fingerprint, error: &kura_core::Error) {
        let message = error.to_string();
        let message = message.strip_prefix("sync failed: ").unwrap_or(&message).to_owned();
        self.devices().entry(fingerprint).or_default().last_error = Some(message);
    }

    fn devices(&self) -> std::sync::MutexGuard<'_, HashMap<Fingerprint, DeviceStatus>> {
        self.0.devices.lock().expect("no panics while held")
    }
}

/// Starts serving `library` on `address`: sync to paired devices, and pairing
/// to anyone while a window is open. Also serves the control routes (see the
/// `control` module) on a Unix socket in the device folder.
pub async fn listen(address: SocketAddr, device: &Device, library: Library) -> kura_core::Result<SyncServer> {
    let config = tls::server_config(&device.key)?;
    let listener = TcpListener::bind(address).await.map_err(|e| bind_error(address, e))?;
    let local = listener.local_addr().map_err(|e| bind_error(address, e))?;

    let socket = std::path::absolute(device::socket_path(&device.dir)).map_err(|e| socket_error(&device.dir, e))?;
    // A socket file left by an earlier run would refuse the bind.
    match fs::remove_file(&socket) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(socket_error(&socket, e)),
    }
    let control = UnixListener::bind(&socket).map_err(|e| socket_error(&socket, e))?;

    let pairing = Pairing::new(device);
    let status = SyncStatus::default();
    let this = Arc::new(Device::open(&device.dir)?);
    let gate = Gate { paired: device.paired.clone(), name: device.key.name().to_owned() };
    let app = router(gate).merge(pair::router(pairing.clone())).with_state(library);
    let serving = tokio::spawn(tls::serve(listener, config, app));
    let routes = control::router(this, pairing, status.clone());
    let controlling = tokio::spawn(async move {
        if let Err(e) = axum::serve(control, routes).await {
            eprintln!("kura-server: the sync control socket stopped: {e}");
        }
    });
    Ok(SyncServer {
        address: local,
        control: socket,
        status,
        tasks: [serving.abort_handle(), controlling.abort_handle()],
    })
}

fn bind_error(address: SocketAddr, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync on {address}: {e}"))
}

fn socket_error(socket: &std::path::Path, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync control requests on {}: {e}", socket.display()))
}

/// What the sync routes check a caller against.
#[derive(Clone)]
struct Gate {
    paired: PairedDevices,
    /// This device's name, for the refusal.
    name: String,
}

fn router(gate: Gate) -> Router<Library> {
    Router::new()
        .route("/sync/hello", get(hello))
        .route("/sync/pull", post(pull))
        .route("/sync/files/{hash}", get(file))
        .route_layer(middleware::from_fn_with_state(gate, require_paired))
}

async fn require_paired(
    State(gate): State<Gate>,
    Extension(caller): Extension<Caller>,
    request: Request,
    next: Next,
) -> Response {
    match gate.paired.trusts(caller.fingerprint) {
        Ok(true) => next.run(request).await,
        // The caller isn't paired, so its name is unknown: its fingerprint stands in.
        Ok(false) => ApiError::request(
            StatusCode::FORBIDDEN,
            "not_paired",
            format!("{} isn't paired with {}; pair the two devices first", caller.fingerprint.short(), gate.name),
        )
        .into_response(),
        Err(e) => {
            eprintln!("kura-server: {e}");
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
    Ok(Json(lib.sync_pull(&body.have, body.limit.unwrap_or(500)).await?))
}

async fn file(State(lib): State<Library>, Path(hash): Path<String>, headers: HeaderMap) -> ApiResult<Response> {
    let hash: ImageHash = hash.parse()?;
    file::respond(lib.open_file(hash).await?, &headers).await
}

/// Pulls from `them`, a paired device: at the address kept for it when that
/// answers, else wherever it is found on this network. The connection is pinned
/// to its fingerprint, and the address that worked is kept for next time.
pub async fn pull_device(
    library: &Library,
    device: &Device,
    them: &PairedDevice,
    repair: bool,
) -> kura_core::Result<PullReport> {
    let (peer, address) = reach(device, them).await?;
    let report = if repair { library.repair_from(&peer).await? } else { library.pull_from(&peer).await? };
    device.paired.set_address(them.fingerprint, &address)?;
    Ok(report)
}

async fn reach(device: &Device, them: &PairedDevice) -> kura_core::Result<(HttpPeer, String)> {
    let kept = match &them.address {
        Some(address) => {
            let peer = HttpPeer::connect_pinned(address, device, them.fingerprint)?;
            peer.hello().await.map(|_| (peer, address.clone()))
        }
        None => Err(kura_core::Error::Sync(format!(
            "{} has no address kept and wasn't found nearby: pass its address",
            them.name
        ))),
    };
    let Err(kept_error) = kept else { return kept };
    match discover::find(them.fingerprint, FIND_TIMEOUT).await {
        Ok(Some(nearby)) if Some(&nearby.address) != them.address.as_ref() => {
            let peer = HttpPeer::connect_pinned(&nearby.address, device, them.fingerprint)?;
            Ok((peer, nearby.address))
        }
        _ => Err(kept_error),
    }
}

/// Pulls from every paired device right away and then every `every`, forever,
/// noting in `status` how each went. The paired list is read each round, so
/// pairing and unpairing take effect. A device that fails is left alone for
/// longer each time, up to 15 minutes, except in a round `status` was asked
/// for with [`SyncStatus::sync_now`], which tries every device.
/// A device whose history forked is reported, never repaired: that gives up
/// one device's edits, which is for a person to decide.
pub async fn keep_in_sync(library: Library, device: Device, every: Duration, status: SyncStatus) {
    let mut backoffs: HashMap<Fingerprint, Backoff> = HashMap::new();
    let mut rounds = tokio::time::interval(every);
    rounds.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        let asked = tokio::select! {
            _ = rounds.tick() => false,
            () = status.0.now.notified() => true,
        };
        let paired = match device.paired.list() {
            Ok(paired) => paired,
            Err(e) => {
                eprintln!("kura-server: can't read the paired devices: {e}");
                continue;
            }
        };
        backoffs.retain(|fingerprint, _| paired.iter().any(|d| d.fingerprint == *fingerprint));
        status.keep_only(&paired);
        for them in &paired {
            let backoff = backoffs.entry(them.fingerprint).or_default();
            if !asked && !backoff.due(Instant::now()) {
                continue;
            }
            match pull_device(&library, &device, them, false).await {
                Ok(report) => {
                    backoff.succeeded();
                    status.synced(them.fingerprint);
                    if report.applied > 0 || report.files > 0 {
                        let (edits, files) = (report.applied as u64, report.files as u64);
                        status.tell(SyncEvent::Synced { device: them.name.clone(), edits, files });
                    }
                }
                Err(e) => {
                    status.failed(them.fingerprint, &e);
                    if backoff.starts_failing(Instant::now()) {
                        status.tell(SyncEvent::Failing { device: them.name.clone(), why: e.to_string() });
                    }
                }
            }
        }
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

    fn succeeded(&mut self) {
        *self = Self::default();
    }
}

fn wait_after(failures: u32) -> Duration {
    let minutes = 1u64 << failures.saturating_sub(1).min(4);
    Duration::from_secs(minutes * 60).min(MAX_BACKOFF)
}

#[cfg(test)]
mod tests {
    use super::*;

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
        backoff.succeeded();
        assert!(backoff.due(now));
        assert!(backoff.starts_failing(now), "after working again, the next failure is reported");
        assert_eq!(backoff.retry_at, Some(now + Duration::from_secs(60)));
    }
}
