//! The sync control socket: what the Mac app's Devices pane and `kura sync
//! pair` talk to. It is `sync.sock` in the device folder, which only this user
//! can reach and no web page can, so these routes are never on a TCP port.
//!
//! | Method | Path                          | Does                                           |
//! |--------|-------------------------------|------------------------------------------------|
//! | GET    | /sync/device                  | this device: name, fingerprint, Tailscale      |
//! | GET    | /sync/devices                 | every device, with its last sync               |
//! | DELETE | /sync/devices/{fingerprint}   | remove a device, and keep it out               |
//! | GET    | /sync/nearby                  | devices on the network, for 1.5 s              |
//! | POST   | /sync/pairing                 | open a pairing window: `{"code","seconds"}`    |
//! | POST   | /sync/pair                    | pair with `{"address","code"?}`                |
//! | POST   | /sync/now                     | run a pull round, then answer as /sync/devices |
//! | PUT    | /sync/settings                | `{"tailscale": bool}`, answers as /sync/device |
//!
//! Every body is JSON, and an error is the usual `{"code", "message"}`, with
//! `message` for a person: 400 for bad input, 404 for an unknown device, 409 for
//! a pairing refused or for one that needs a code (`code_needed`), 502 for a
//! device that can't be reached, 504 for a pull round still running after 30 s,
//! 503 when sync isn't running, and 500 when this device's own files fail.
//!
//! `docs/sync.md` describes each route's body.

use std::{collections::HashSet, path::Path as FsPath, sync::Arc};

use axum::{
    Json, Router,
    extract::{State, rejection::JsonRejection},
    http::StatusCode,
    routing::{delete, get, post, put},
};
use jiff::Timestamp;
use kura_core::{Error, InvalidInput};
use serde::{Deserialize, Serialize};

use crate::{
    device::{self, Blocked, Device, Fingerprint, PairedDevice},
    discover::{self, Discovery},
    error::{ApiError, ApiResult, blocking},
    extract::{self, Path},
    pair::{self, Code, OpenedWindow, Pairing},
    sync::{RoundNotDone, Seen, SyncStatus},
    tailnet::{Link, Tailnet},
};

#[derive(Clone)]
struct Control {
    device: Arc<Device>,
    pairing: Pairing,
    status: SyncStatus,
    discovery: Option<Discovery>,
    link: Link,
}

pub(crate) fn router(
    device: Arc<Device>,
    pairing: Pairing,
    status: SyncStatus,
    discovery: Option<Discovery>,
    link: Link,
) -> Router {
    Router::new()
        .route("/sync/device", get(this_device))
        .route("/sync/devices", get(devices))
        .route("/sync/devices/{fingerprint}", delete(unpair))
        .route("/sync/nearby", get(nearby))
        .route("/sync/pairing", post(open_window))
        .route("/sync/pair", post(pair_with))
        .route("/sync/now", post(sync_now))
        .route("/sync/settings", put(settings))
        .fallback(extract::no_route)
        .method_not_allowed_fallback(extract::wrong_method)
        .with_state(Control { device, pairing, status, discovery, link })
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Identity {
    pub name: String,
    pub fingerprint: Fingerprint,
    pub short: String,
}

impl Identity {
    pub fn new(name: &str, fingerprint: Fingerprint) -> Self {
        Self { name: name.to_owned(), fingerprint, short: fingerprint.short() }
    }
}

/// `GET /sync/device`: this device, and how it stands with Tailscale.
#[derive(Debug, Serialize, Deserialize)]
pub struct ThisDevice {
    #[serde(flatten)]
    pub who: Identity,
    /// The port this device's sync server listens on, which it dials the others on.
    pub port: u16,
    pub tailscale: TailscaleView,
}

/// Whether Tailscale syncing is on (`sync.tailscale`), and either who this
/// device is signed in as, or why it isn't.
#[derive(Debug, Serialize, Deserialize)]
pub struct TailscaleView {
    pub enabled: bool,
    #[serde(flatten)]
    pub state: TailscaleState,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(untagged)]
pub enum TailscaleState {
    SignedIn {
        login: String,
        /// This device's name on the tailnet.
        name: String,
        /// What another device types to reach this one, such as `arsene:7879`.
        address: String,
        ips: Vec<String>,
    },
    /// Why this device isn't on Tailscale.
    Off { off: String },
}

async fn tailscale_view(control: &Control) -> TailscaleView {
    let enabled = control.link.enabled();
    let state = match control.link.status().await {
        Tailnet::Running { me, login, .. } => TailscaleState::SignedIn {
            address: format!("{}:{}", me.name, control.status.port()),
            ips: me.ips.iter().map(ToString::to_string).collect(),
            name: me.name,
            login,
        },
        Tailnet::Off { why, .. } => TailscaleState::Off { off: why },
    };
    TailscaleView { enabled, state }
}

async fn this_device(State(control): State<Control>) -> Json<ThisDevice> {
    let who = Identity::new(control.device.key.name(), control.device.key.fingerprint());
    Json(ThisDevice { who, port: control.status.port(), tailscale: tailscale_view(&control).await })
}

/// One device in `GET /sync/devices`.
#[derive(Debug, Serialize, Deserialize)]
pub struct Row {
    #[serde(flatten)]
    pub who: Identity,
    /// When it was paired with a code. Null for a device only Tailscale vouches for.
    pub paired_at: Option<Timestamp>,
    pub address: Option<String>,
    pub last_synced: Option<Timestamp>,
    pub last_error: Option<String>,
    /// Why it is trusted: `"code"` (paired), `"tailnet"` (Tailscale vouches, and
    /// `sync.tailscale` is on). Empty when it isn't trusted.
    pub trust: Vec<String>,
    /// It was removed and isn't syncing. It can be brought back.
    pub blocked: bool,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Rows {
    /// Every device: those paired with a code, in `paired.json` order; then those
    /// only Tailscale vouches for, that this process has reached; then the removed ones.
    pub paired: Vec<Row>,
}

async fn devices(State(control): State<Control>) -> ApiResult<Json<Rows>> {
    let device = control.device.clone();
    let (paired, blocked) = blocking(move || Ok::<_, Error>((device.paired.list()?, device.blocked.list()?))).await?;
    Ok(Json(Rows { paired: rows(&paired, &blocked, &control.status, control.link.enabled()) }))
}

/// Every device `status` knows, for `GET /sync/devices` and `kura sync devices`:
/// those in `paired`, in order; then those only Tailscale vouches for that `status`
/// has seen reached; then those in `blocked`. With a fresh [`SyncStatus`], as for
/// a device with no server running, that is just the paired and the removed.
pub fn rows(paired: &[PairedDevice], blocked: &[Blocked], status: &SyncStatus, tailscale: bool) -> Vec<Row> {
    let mut seen = status.seen_over_tailnet();
    seen.sort_by(|a, b| a.1.name.cmp(&b.1.name).then(a.0.cmp(&b.0)));
    let removed = |fingerprint: Fingerprint, seen: Option<&Seen>| {
        blocked.iter().any(|b| b.fingerprint == fingerprint || seen.is_some_and(|s| b.node.as_ref() == Some(&s.node)))
    };
    let row = |who, paired_at, address, fingerprint: Fingerprint, trust: Vec<String>, blocked| {
        let status = status.of(fingerprint);
        Row { who, paired_at, address, last_synced: status.last_synced, last_error: status.last_error, trust, blocked }
    };

    let mut rows = Vec::new();
    for d in paired {
        let tailnet = seen.iter().find(|(fingerprint, _)| *fingerprint == d.fingerprint).map(|(_, s)| s);
        let mut trust = vec!["code".to_owned()];
        if tailnet.is_some() && tailscale {
            trust.push("tailnet".to_owned());
        }
        let address = tailnet.map_or(d.address.clone(), |s| Some(s.address.clone()));
        rows.push(row(Identity::new(&d.name, d.fingerprint), Some(d.paired_at), address, d.fingerprint, trust, false));
    }
    for (fingerprint, s) in &seen {
        if paired.iter().any(|d| d.fingerprint == *fingerprint) || removed(*fingerprint, Some(s)) {
            continue;
        }
        let trust = if tailscale { vec!["tailnet".to_owned()] } else { Vec::new() };
        rows.push(row(Identity::new(&s.name, *fingerprint), None, Some(s.address.clone()), *fingerprint, trust, false));
    }
    for b in blocked {
        rows.push(row(Identity::new(&b.name, b.fingerprint), None, None, b.fingerprint, Vec::new(), true));
    }
    rows
}

/// Removes a device however it is trusted, and blocks it: it stays out until it
/// is paired with a code or `POST /sync/pair` brings it back.
async fn unpair(State(control): State<Control>, Path(fingerprint): Path<String>) -> ApiResult<StatusCode> {
    let fingerprint: Fingerprint =
        fingerprint.parse().map_err(|reason| Error::Invalid(InvalidInput { field: "fingerprint", reason }))?;
    let seen = control.status.seen_over_tailnet().into_iter().find(|(f, _)| *f == fingerprint).map(|(_, s)| s);
    let device = control.device.clone();
    let removed = blocking(move || {
        let paired = device.paired.list()?.into_iter().find(|d| d.fingerprint == fingerprint);
        let name = match (&paired, &seen) {
            (Some(paired), _) => paired.name.clone(),
            (None, Some(seen)) => seen.name.clone(),
            (None, None) => return Ok::<_, Error>(false),
        };
        device.remove(fingerprint, seen.map(|s| s.node), &name)?;
        Ok(true)
    })
    .await?;
    if !removed {
        return Err(ApiError::request(StatusCode::NOT_FOUND, "not_found", "no paired device has that fingerprint"));
    }
    control.status.forget(fingerprint);
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Serialize)]
struct NearbyView {
    #[serde(flatten)]
    who: Identity,
    address: String,
    paired: bool,
}

#[derive(Serialize)]
struct NearbyList {
    nearby: Vec<NearbyView>,
}

async fn nearby(State(control): State<Control>) -> ApiResult<Json<NearbyList>> {
    let found = discover::nearby_devices(control.discovery.as_ref(), &control.device).await?;
    let paired = control.device.paired.clone();
    let paired: HashSet<Fingerprint> =
        blocking(move || paired.list()).await?.into_iter().map(|d| d.fingerprint).collect();
    let nearby = found
        .into_iter()
        .map(|them| NearbyView {
            paired: paired.contains(&them.fingerprint),
            who: Identity::new(&them.name, them.fingerprint),
            address: them.address,
        })
        .collect();
    Ok(Json(NearbyList { nearby }))
}

async fn open_window(State(control): State<Control>) -> Json<OpenedWindow> {
    Json(control.pairing.open_window())
}

#[derive(Deserialize)]
struct PairRequest {
    address: String,
    /// The code the device shows. Left out, or blank, for a device of the user's on Tailscale.
    #[serde(default)]
    code: Option<String>,
}

async fn pair_with(
    State(control): State<Control>,
    body: Result<Json<PairRequest>, JsonRejection>,
) -> ApiResult<Json<Identity>> {
    // Whatever is wrong with the body is the caller's to fix: always a 400.
    let Json(body) = body.map_err(|e| ApiError::request(StatusCode::BAD_REQUEST, "invalid_request", e.body_text()))?;
    let address = body.address.trim();
    if let Some(code) = body.code.as_deref().filter(|code| !code.trim().is_empty()) {
        let them =
            pair::pair_with(address, &control.device, code.parse::<Code>()?, Some(control.status.port())).await?;
        return Ok(Json(Identity::new(&them.name, them.fingerprint)));
    }
    let found = pair::pair_over_tailnet(address, &control.device, &control.link, control.status.port()).await?;
    let Some(found) = found else {
        return Err(ApiError::request(
            StatusCode::CONFLICT,
            "code_needed",
            format!("{address} isn't one of your devices on Tailscale: pair it with the code it shows"),
        ));
    };
    let seen = Seen { node: found.node, name: found.name.clone(), address: found.address };
    control.status.reached_over_tailnet(found.fingerprint, seen);
    Ok(Json(Identity::new(&found.name, found.fingerprint)))
}

#[derive(Deserialize)]
struct Settings {
    tailscale: bool,
}

/// Turns syncing over Tailscale on or off (config key `sync.tailscale`), and answers as `GET /sync/device`.
async fn settings(
    State(control): State<Control>,
    body: Result<Json<Settings>, JsonRejection>,
) -> ApiResult<Json<ThisDevice>> {
    let Json(body) = body.map_err(|e| ApiError::request(StatusCode::BAD_REQUEST, "invalid_request", e.body_text()))?;
    control
        .link
        .set_enabled(body.tailscale)
        .map_err(|e| ApiError::request(StatusCode::INTERNAL_SERVER_ERROR, "config_unavailable", e.to_string()))?;
    Ok(this_device(State(control)).await)
}

/// Waits for a round (at most 30 s, then 504), then answers as `GET /sync/devices` does.
async fn sync_now(State(control): State<Control>) -> ApiResult<Json<Rows>> {
    control.status.sync_now().await.map_err(|why| match why {
        RoundNotDone::Running => ApiError::request(
            StatusCode::GATEWAY_TIMEOUT,
            "sync_round_running",
            "the sync round is still running; try again in a moment",
        ),
        RoundNotDone::NotRunning => {
            ApiError::request(StatusCode::SERVICE_UNAVAILABLE, "sync_not_running", "sync isn't running on this device")
        }
    })?;
    devices(State(control)).await
}

/// What `kura sync` asks the running `kura serve --sync` of this device, which
/// alone knows what Tailscale showed it. Each returns `None` when none is running.
pub async fn running_device(dir: &FsPath) -> kura_core::Result<Option<ThisDevice>> {
    ask(dir, reqwest::Method::GET, "/sync/device").await
}

pub async fn running_devices(dir: &FsPath) -> kura_core::Result<Option<Rows>> {
    ask(dir, reqwest::Method::GET, "/sync/devices").await
}

/// Removes the device with `fingerprint`, as `DELETE /sync/devices/{fingerprint}` does.
pub async fn running_remove(dir: &FsPath, fingerprint: Fingerprint) -> kura_core::Result<Option<()>> {
    let path = format!("/sync/devices/{fingerprint}");
    Ok(ask::<serde_json::Value>(dir, reqwest::Method::DELETE, &path).await?.map(drop))
}

pub(crate) async fn ask<T: serde::de::DeserializeOwned>(
    dir: &FsPath,
    method: reqwest::Method,
    path: &str,
) -> kura_core::Result<Option<T>> {
    let unreachable = |why: &dyn std::fmt::Display| Error::Sync(format!("this device's sync server: {why}"));
    let client = reqwest::Client::builder()
        .unix_socket(device::socket_path(dir))
        .no_proxy()
        .build()
        .map_err(|e| unreachable(&e))?;
    let response = match client.request(method, format!("http://kura{path}")).send().await {
        Ok(response) => response,
        Err(e) if e.is_connect() => return Ok(None),
        Err(e) => return Err(unreachable(&e)),
    };
    let status = response.status();
    let body = response.bytes().await.map_err(|e| unreachable(&e))?;
    if !status.is_success() {
        let message = serde_json::from_slice::<crate::wire::ErrorBody>(&body)
            .map_or_else(|_| String::from_utf8_lossy(&body).into_owned(), |e| e.message);
        return Err(unreachable(&format_args!("answered {status}: {message}")));
    }
    // A 204 has no body: it reads as JSON null.
    let body = if body.is_empty() { &b"null"[..] } else { &body };
    serde_json::from_slice(body).map(Some).map_err(|e| unreachable(&e))
}
