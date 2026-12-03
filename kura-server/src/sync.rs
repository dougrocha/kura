//! The sync port: `/sync/*` over TLS, for paired devices only.

use std::{
    collections::HashMap,
    fs, io,
    net::SocketAddr,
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
use kura_core::{Hello, ImageHash, Library, Peer, PullReply, PullReport, PullRequest};
use tokio::net::{TcpListener, UnixListener};

use crate::{
    HttpPeer,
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
}

/// Starts serving `library` on `address`: sync to paired devices, and pairing
/// to anyone while a window is open. Also takes requests to open a pairing
/// window on a Unix socket in the device folder.
pub async fn listen(address: SocketAddr, device: &Device, library: Library) -> kura_core::Result<SyncServer> {
    let config = tls::server_config(&device.key)?;
    let listener = TcpListener::bind(address).await.map_err(|e| bind_error(address, e))?;
    let local = listener.local_addr().map_err(|e| bind_error(address, e))?;

    let socket = device::socket_path(&device.dir);
    // A socket file left by an earlier run would refuse the bind.
    match fs::remove_file(&socket) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(socket_error(&socket, e)),
    }
    let opener = UnixListener::bind(&socket).map_err(|e| socket_error(&socket, e))?;

    let pairing = Pairing::new(device);
    let gate = Gate { paired: device.paired.clone(), name: device.key.name().to_owned() };
    let app = router(gate).merge(pair::router(pairing.clone())).with_state(library);
    tokio::spawn(tls::serve(listener, config, app));
    tokio::spawn(async move {
        if let Err(e) = axum::serve(opener, pair::window_router(pairing)).await {
            eprintln!("kura-server: the pairing socket stopped: {e}");
        }
    });
    Ok(SyncServer { address: local })
}

fn bind_error(address: SocketAddr, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync on {address}: {e}"))
}

fn socket_error(socket: &std::path::Path, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for pairing requests on {}: {e}", socket.display()))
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

/// Pulls from every paired device right away and then every `every`, forever.
/// The paired list is read each round, so pairing and unpairing take effect.
/// A device that fails is left alone for longer each time, up to 15 minutes.
/// A device whose history forked is reported, never repaired: that gives up
/// one device's edits, which is for a person to decide.
pub async fn keep_in_sync(library: Library, device: Device, every: Duration) {
    let mut backoffs: HashMap<Fingerprint, Backoff> = HashMap::new();
    let mut rounds = tokio::time::interval(every);
    rounds.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        rounds.tick().await;
        let paired = match device.paired.list() {
            Ok(paired) => paired,
            Err(e) => {
                eprintln!("kura-server: can't read the paired devices: {e}");
                continue;
            }
        };
        backoffs.retain(|fingerprint, _| paired.iter().any(|d| d.fingerprint == *fingerprint));
        for them in &paired {
            let backoff = backoffs.entry(them.fingerprint).or_default();
            if !backoff.due(Instant::now()) {
                continue;
            }
            match pull_device(&library, &device, them, false).await {
                Ok(report) => {
                    backoff.succeeded();
                    if report.applied > 0 || report.files > 0 {
                        println!(
                            "kura-server: synced with {}: {} edit(s), {} file(s)",
                            them.name, report.applied, report.files
                        );
                    }
                }
                Err(e) => {
                    if backoff.starts_failing(Instant::now()) {
                        eprintln!("kura-server: can't sync with {}: {e}", them.name);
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
