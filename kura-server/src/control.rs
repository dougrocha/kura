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
//! | POST   | /sync/now                     | run a pull round, then answer as /sync/devices |
//!
//! Every body is JSON, and an error is the usual `{"code", "message"}`, with
//! `message` for a person: 400 for bad input, 404 for an unknown device, 409 for
//! a pairing refused, 502 for a device that can't be reached, 504 for a pull
//! round still running after 30 s, 503 when sync isn't running, and 500 when this
//! device's own files fail.

use std::{collections::HashSet, sync::Arc};

use axum::{
    Json, Router,
    extract::{State, rejection::JsonRejection},
    http::StatusCode,
    routing::{delete, get, post},
};
use jiff::Timestamp;
use kura_core::{Error, InvalidInput};
use serde::{Deserialize, Serialize};

use crate::{
    device::{Device, Fingerprint},
    discover::{self, Discovery},
    error::{ApiError, ApiResult, blocking},
    extract::{self, Path},
    pair::{self, Code, OpenedWindow, Pairing},
    sync::{RoundNotDone, SyncStatus},
};

#[derive(Clone)]
struct Control {
    device: Arc<Device>,
    pairing: Pairing,
    status: SyncStatus,
    discovery: Option<Discovery>,
}

pub(crate) fn router(
    device: Arc<Device>,
    pairing: Pairing,
    status: SyncStatus,
    discovery: Option<Discovery>,
) -> Router {
    Router::new()
        .route("/sync/device", get(this_device))
        .route("/sync/devices", get(devices))
        .route("/sync/devices/{fingerprint}", delete(unpair))
        .route("/sync/nearby", get(nearby))
        .route("/sync/pairing", post(open_window))
        .route("/sync/pair", post(pair_with))
        .route("/sync/now", post(sync_now))
        .fallback(extract::no_route)
        .method_not_allowed_fallback(extract::wrong_method)
        .with_state(Control { device, pairing, status, discovery })
}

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

async fn devices(State(control): State<Control>) -> ApiResult<Json<Paired>> {
    let paired = control.device.paired.clone();
    let paired = blocking(move || paired.list())
        .await?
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

async fn unpair(State(control): State<Control>, Path(fingerprint): Path<String>) -> ApiResult<StatusCode> {
    let fingerprint: Fingerprint =
        fingerprint.parse().map_err(|reason| Error::Invalid(InvalidInput { field: "fingerprint", reason }))?;
    let paired = control.device.paired.clone();
    if !blocking(move || paired.remove(fingerprint)).await? {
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
    code: String,
}

async fn pair_with(
    State(control): State<Control>,
    body: Result<Json<PairRequest>, JsonRejection>,
) -> ApiResult<Json<Identity>> {
    // Whatever is wrong with the body is the caller's to fix: always a 400.
    let Json(body) = body.map_err(|e| ApiError::request(StatusCode::BAD_REQUEST, "invalid_request", e.body_text()))?;
    let code: Code = body.code.parse()?;
    let them = pair::pair_with(body.address.trim(), &control.device, code).await?;
    Ok(Json(Identity::new(&them.name, them.fingerprint)))
}

/// Waits for a round (at most 30 s, then 504), then answers as `GET /sync/devices` does.
async fn sync_now(State(control): State<Control>) -> ApiResult<Json<Paired>> {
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
