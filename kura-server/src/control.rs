//! The sync control socket: what the Mac app's Devices pane and `kura sync
//! pair` talk to. It is `sync.sock` in the device folder, which only this user
//! can reach and no web page can, so these routes are never on a TCP port.
//!
//! | Method | Path                          | Does                                           |
//! |--------|-------------------------------|------------------------------------------------|
//! | GET    | /sync/device                  | this device: name, fingerprint                 |
//! | GET    | /sync/devices                 | paired devices, with their last sync           |
//! | DELETE | /sync/devices/{fingerprint}   | unpair                                         |
//! | GET    | /sync/nearby                  | devices on the network, for 1.5 s              |
//! | POST   | /sync/pairing                 | open a pairing window: `{"code","seconds"}`    |
//! | POST   | /sync/pair                    | pair with `{"address","code"}`                 |
//! | POST   | /sync/now                     | start a pull round at once (202)               |
//!
//! Every body is JSON, and an error is `{"error": "<message for a person>"}`:
//! 400 for bad input, 404 for an unknown device, 409 for a pairing refused, and
//! 502 for a device that can't be reached.

use std::sync::Arc;

use axum::{
    Json, Router,
    extract::{Path, State, rejection::JsonRejection},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use jiff::Timestamp;
use kura_core::{Error, ErrorKind};
use serde::{Deserialize, Serialize};

use crate::{
    device::{Device, Fingerprint},
    discover,
    pair::{self, Code, OpenedWindow, PairFailure, Pairing},
    sync::SyncStatus,
};

#[derive(Clone)]
struct Control {
    device: Arc<Device>,
    pairing: Pairing,
    status: SyncStatus,
}

pub(crate) fn router(device: Arc<Device>, pairing: Pairing, status: SyncStatus) -> Router {
    Router::new()
        .route("/sync/device", get(this_device))
        .route("/sync/devices", get(devices))
        .route("/sync/devices/{fingerprint}", delete(unpair))
        .route("/sync/nearby", get(nearby))
        .route("/sync/pairing", post(open_window))
        .route("/sync/pair", post(pair_with))
        .route("/sync/now", post(sync_now))
        .fallback(|| async { Failure::new(StatusCode::NOT_FOUND, "no such endpoint") })
        .method_not_allowed_fallback(|| async {
            Failure::new(StatusCode::METHOD_NOT_ALLOWED, "this endpoint doesn't take that method")
        })
        .with_state(Control { device, pairing, status })
}

struct Failure(StatusCode, String);

impl Failure {
    fn new(status: StatusCode, message: impl Into<String>) -> Self {
        Self(status, message.into())
    }
}

impl From<Error> for Failure {
    fn from(e: Error) -> Self {
        let status = match e.kind() {
            ErrorKind::Invalid => StatusCode::BAD_REQUEST,
            ErrorKind::NotFound => StatusCode::NOT_FOUND,
            ErrorKind::Upstream => StatusCode::BAD_GATEWAY,
            _ => StatusCode::INTERNAL_SERVER_ERROR,
        };
        Self(status, e.to_string())
    }
}

impl From<PairFailure> for Failure {
    fn from(failure: PairFailure) -> Self {
        match failure {
            PairFailure::BadAddress(e) => Self(StatusCode::BAD_REQUEST, e.to_string()),
            PairFailure::Refused(e) => Self(StatusCode::CONFLICT, e.to_string()),
            PairFailure::Unreachable(e) => Self(StatusCode::BAD_GATEWAY, e.to_string()),
        }
    }
}

impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        (self.0, Json(serde_json::json!({ "error": self.1 }))).into_response()
    }
}

type Reply<T> = Result<Json<T>, Failure>;

#[derive(Serialize)]
struct Identity {
    name: String,
    fingerprint: Fingerprint,
    short: String,
}

impl Identity {
    fn new(name: &str, fingerprint: Fingerprint) -> Self {
        Self { name: name.to_owned(), fingerprint, short: fingerprint.short() }
    }
}

async fn this_device(State(control): State<Control>) -> Json<Identity> {
    Json(Identity::new(control.device.key.name(), control.device.key.fingerprint()))
}

#[derive(Serialize)]
struct PairedView {
    #[serde(flatten)]
    who: Identity,
    paired_at: Timestamp,
    address: Option<String>,
    last_synced: Option<Timestamp>,
    last_error: Option<String>,
}

#[derive(Serialize)]
struct Paired {
    paired: Vec<PairedView>,
}

async fn devices(State(control): State<Control>) -> Reply<Paired> {
    let paired = control
        .device
        .paired
        .list()?
        .into_iter()
        .map(|d| {
            let status = control.status.of(d.fingerprint);
            PairedView {
                who: Identity::new(&d.name, d.fingerprint),
                paired_at: d.paired_at,
                address: d.address,
                last_synced: status.last_synced,
                last_error: status.last_error,
            }
        })
        .collect();
    Ok(Json(Paired { paired }))
}

async fn unpair(State(control): State<Control>, Path(fingerprint): Path<String>) -> Result<StatusCode, Failure> {
    let fingerprint: Fingerprint = fingerprint.parse().map_err(|e: String| Failure::new(StatusCode::BAD_REQUEST, e))?;
    if !control.device.paired.remove(fingerprint)? {
        return Err(Failure::new(StatusCode::NOT_FOUND, "no paired device has that fingerprint"));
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

async fn nearby(State(control): State<Control>) -> Reply<NearbyList> {
    let found = discover::nearby_devices(&control.device).await?;
    let mut nearby = Vec::with_capacity(found.len());
    for them in found {
        nearby.push(NearbyView {
            paired: control.device.paired.trusts(them.fingerprint)?,
            who: Identity::new(&them.name, them.fingerprint),
            address: them.address,
        });
    }
    Ok(Json(NearbyList { nearby }))
}

async fn open_window(State(control): State<Control>) -> Json<OpenedWindow> {
    Json(control.pairing.open_window())
}

#[derive(Deserialize)]
struct PairRequest {
    address: String,
    code: String,
}

async fn pair_with(State(control): State<Control>, body: Result<Json<PairRequest>, JsonRejection>) -> Reply<Identity> {
    let Json(body) = body.map_err(|e| Failure::new(StatusCode::BAD_REQUEST, e.body_text()))?;
    let code: Code = body.code.parse().map_err(|e: Error| Failure::new(StatusCode::BAD_REQUEST, e.to_string()))?;
    let them = pair::try_pair(body.address.trim(), &control.device, code).await?;
    Ok(Json(Identity::new(&them.name, them.fingerprint)))
}

async fn sync_now(State(control): State<Control>) -> (StatusCode, Json<serde_json::Value>) {
    control.status.sync_now();
    (StatusCode::ACCEPTED, Json(serde_json::json!({})))
}
