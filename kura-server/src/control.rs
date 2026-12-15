//! | Method | Path                          | Does                                           |
//! |--------|-------------------------------|------------------------------------------------|
//! | GET    | /sync/device                  | this device: name, fingerprint, Tailscale      |
//! | GET    | /sync/devices                 | every device, with its last sync               |
//! | DELETE | /sync/devices/{fingerprint}   | remove a device, and keep it out               |
//! | GET    | /sync/nearby                  | devices on the network, for 1.5 s              |
//! | POST   | /sync/pairing                 | open a pairing window: `{"code","seconds"}`    |
//! | POST   | /sync/pair                    | pair with `{"address"|"fingerprint","code"?}`  |
//! | POST   | /sync/now                     | run a pull round, then answer as /sync/devices |
//! | PUT    | /sync/settings                | `{"tailscale": bool}`, answers as /sync/device |
//!
//! Every body is JSON, and an error is the usual `{"code", "message"}`, with
//! `message` for a person: 400 for bad input, 404 for an unknown device, 409 for
//! a pairing refused or for one that needs a code (`code_needed`), 502 for a
//! device that can't be reached, 504 for a pull round still running after 30 s,
//! 503 when sync isn't running, and 500 when this device's own files fail.

use std::{collections::HashSet, path::Path as FsPath, sync::Arc};

use axum::{
    Json, Router,
    extract::State,
    http::StatusCode,
    routing::{delete, get, post, put},
};
use jiff::Timestamp;
use kura_core::{Error, InvalidInput, Problem};
use serde::{Deserialize, Serialize};

use crate::{
    device::{self, Blocked, Fingerprint, PairedDevice},
    discover,
    error::{ApiError, ApiResult, blocking},
    extract::{self, BadRequestJson, Path},
    pair::{self, Code, OpenedWindow},
    sync::{Context, FIND_TIMEOUT, RoundNotDone, Seen, SyncStatus},
    tailnet::Tailnet,
};

pub(crate) fn router(ctx: Arc<Context>) -> Router {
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
        .with_state(ctx)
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

#[derive(Debug, Serialize, Deserialize)]
pub struct ThisDevice {
    #[serde(flatten)]
    pub who: Identity,
    /// The port this device's sync server listens on, which it dials the others on.
    pub port: u16,
    pub tailscale: TailscaleView,
}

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
        /// What another device types to reach this one, such as `arsene:7879`.
        address: String,
    },
    Off {
        off: String,
    },
}

async fn tailscale_view(ctx: &Context) -> TailscaleView {
    let enabled = ctx.link.enabled_off_thread().await;
    let state = match ctx.link.status().await {
        Tailnet::Running { me, login, .. } => {
            TailscaleState::SignedIn { address: format!("{}:{}", me.name, ctx.status.port()), login }
        }
        Tailnet::Off { why, .. } => TailscaleState::Off { off: why },
    };
    TailscaleView { enabled, state }
}

async fn this_device(State(ctx): State<Arc<Context>>) -> Json<ThisDevice> {
    let who = Identity::new(ctx.device.key.name(), ctx.device.key.fingerprint());
    Json(ThisDevice { who, port: ctx.status.port(), tailscale: tailscale_view(&ctx).await })
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Row {
    #[serde(flatten)]
    pub who: Identity,
    pub address: Option<String>,
    pub last_synced: Option<Timestamp>,
    pub last_error: Option<String>,
    /// What `last_error` means. Absent from older servers.
    #[serde(default)]
    pub problem: Option<Problem>,
    pub trust: Vec<Trust>,
}

/// Why this device syncs with another one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Trust {
    /// It was paired with a code.
    Code,
    /// It is one of this account's devices on Tailscale.
    Tailnet,
}

/// Every device this one knows: those paired with a code and those only seen on Tailscale.
#[derive(Debug, Serialize, Deserialize)]
pub struct Rows {
    #[serde(rename = "paired")]
    pub devices: Vec<Row>,
}

async fn devices(State(ctx): State<Arc<Context>>) -> ApiResult<Json<Rows>> {
    let device = ctx.device.clone();
    let (paired, blocked) = blocking(move || Ok::<_, Error>((device.paired.list()?, device.blocked.list()?))).await?;
    Ok(Json(Rows { devices: rows(&paired, &blocked, &ctx.status, ctx.link.enabled_off_thread().await) }))
}

pub fn rows(paired: &[PairedDevice], blocked: &[Blocked], status: &SyncStatus, tailscale: bool) -> Vec<Row> {
    let mut seen = status.seen_over_tailnet();
    seen.sort_by(|a, b| a.1.name.cmp(&b.1.name).then(a.0.cmp(&b.0)));
    let removed = |fingerprint: Fingerprint, seen: Option<&Seen>| {
        blocked.iter().any(|b| b.fingerprint == fingerprint || seen.is_some_and(|s| b.node.as_ref() == Some(&s.node)))
    };
    let row = |who, address, fingerprint: Fingerprint, trust: Vec<Trust>| {
        let status = status.of(fingerprint);
        Row {
            who,
            address,
            last_synced: status.last_synced,
            last_error: status.last_error,
            problem: status.problem,
            trust,
        }
    };

    let mut rows = Vec::new();
    for d in paired {
        let tailnet = seen.iter().find(|(fingerprint, _)| *fingerprint == d.fingerprint).map(|(_, s)| s);
        let mut trust = vec![Trust::Code];
        if tailnet.is_some() && tailscale {
            trust.push(Trust::Tailnet);
        }
        let address = tailnet.map_or(d.address.clone(), |s| Some(s.address.clone()));
        rows.push(row(Identity::new(&d.name, d.fingerprint), address, d.fingerprint, trust));
    }
    for (fingerprint, s) in &seen {
        if paired.iter().any(|d| d.fingerprint == *fingerprint) || removed(*fingerprint, Some(s)) {
            continue;
        }
        let trust = if tailscale { vec![Trust::Tailnet] } else { Vec::new() };
        rows.push(row(Identity::new(&s.name, *fingerprint), Some(s.address.clone()), *fingerprint, trust));
    }
    rows
}

async fn unpair(State(ctx): State<Arc<Context>>, Path(fingerprint): Path<String>) -> ApiResult<StatusCode> {
    let fingerprint: Fingerprint =
        fingerprint.parse().map_err(|reason| Error::Invalid(InvalidInput { field: "fingerprint", reason }))?;
    let seen = ctx.status.seen_over_tailnet().into_iter().find(|(f, _)| *f == fingerprint).map(|(_, s)| s);
    let device = ctx.device.clone();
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
    ctx.status.forget(fingerprint).await;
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

async fn nearby(State(ctx): State<Arc<Context>>) -> ApiResult<Json<NearbyList>> {
    let found = discover::nearby_devices(ctx.discovery.as_ref(), &ctx.device).await?;
    let paired = ctx.device.paired.clone();
    let paired: HashSet<Fingerprint> =
        blocking(move || paired.list()).await?.into_iter().map(|d| d.fingerprint).collect();
    let nearby = found
        .into_iter()
        .map(|them| NearbyView {
            paired: paired.contains(&them.fingerprint),
            who: Identity::new(&them.name, them.fingerprint),
            address: them.address.to_string(),
        })
        .collect();
    Ok(Json(NearbyList { nearby }))
}

async fn open_window(State(ctx): State<Arc<Context>>) -> Json<OpenedWindow> {
    let on_tailnet = match ctx.link.status().await {
        Tailnet::Running { me, .. } => me.ips.into_iter().find(std::net::IpAddr::is_ipv4),
        Tailnet::Off { .. } => None,
    };
    let reachable_at = on_tailnet.map(|ip| std::net::SocketAddr::new(ip, ctx.status.port()));
    Json(ctx.pairing.open_window(reachable_at))
}

#[derive(Deserialize)]
struct PairRequest {
    #[serde(default)]
    address: Option<String>,
    #[serde(default)]
    fingerprint: Option<Fingerprint>,
    #[serde(default)]
    code: Option<String>,
}

async fn pair_with(
    State(ctx): State<Arc<Context>>,
    BadRequestJson(body): BadRequestJson<PairRequest>,
) -> ApiResult<Json<Identity>> {
    let code = body.code.as_deref().filter(|code| !code.trim().is_empty());
    match (body.address.as_deref().map(str::trim), body.fingerprint) {
        (Some(address), None) => pair_at(&ctx, address, code).await,
        (None, Some(fingerprint)) => pair_again(&ctx, fingerprint, code).await,
        _ => Err(ApiError::request(
            StatusCode::BAD_REQUEST,
            "address_or_fingerprint",
            "name the device to pair with by its address or by its fingerprint, not both and not neither",
        )),
    }
}

async fn pair_at(ctx: &Context, address: &str, code: Option<&str>) -> ApiResult<Json<Identity>> {
    if let Some(code) = code {
        let them = pair::pair_with(address, &ctx.device, code.parse::<Code>()?, Some(ctx.status.port())).await?;
        return Ok(Json(Identity::new(&them.name, them.fingerprint)));
    }
    let found = pair::pair_over_tailnet(address, &ctx.device, &ctx.link, ctx.status.port()).await?;
    tailnet_paired(ctx, found, address)
}

async fn pair_again(ctx: &Context, fingerprint: Fingerprint, code: Option<&str>) -> ApiResult<Json<Identity>> {
    let paired = ctx.device.paired.clone();
    let paired = blocking(move || paired.list()).await?;
    let seen = ctx.status.seen_over_tailnet();
    let them = known(&paired, &seen, fingerprint).ok_or_else(|| {
        ApiError::request(
            StatusCode::NOT_FOUND,
            "not_found",
            "that fingerprint is neither a paired device nor one seen on your tailnet",
        )
    })?;
    if let Some(code) = code {
        let find = |fingerprint| async move {
            let found = discover::find(ctx.discovery.as_ref(), fingerprint, FIND_TIMEOUT).await?;
            Ok(found.map(|nearby| nearby.address))
        };
        let them = pair::pair_again(&them, &ctx.device, code.parse::<Code>()?, Some(ctx.status.port()), find).await?;
        return Ok(Json(Identity::new(&them.name, them.fingerprint)));
    }
    let found = match seen.into_iter().find(|(seen, _)| *seen == fingerprint) {
        Some((_, seen)) => {
            pair::pair_again_over_tailnet(&seen, fingerprint, &ctx.device, &ctx.link, ctx.status.port()).await?
        }
        None => pair::TailnetPairing::NeedsCode,
    };
    tailnet_paired(ctx, found, &them.name)
}

fn known(paired: &[PairedDevice], seen: &[(Fingerprint, Seen)], fingerprint: Fingerprint) -> Option<PairedDevice> {
    let on_tailnet = || {
        let (_, seen) = seen.iter().find(|(seen, _)| *seen == fingerprint)?;
        Some(PairedDevice {
            fingerprint,
            name: seen.name.clone(),
            paired_at: Timestamp::now(),
            address: Some(seen.address.clone()),
        })
    };
    paired.iter().find(|d| d.fingerprint == fingerprint).cloned().or_else(on_tailnet)
}

fn tailnet_paired(ctx: &Context, pairing: pair::TailnetPairing, whom: &str) -> ApiResult<Json<Identity>> {
    let pair::TailnetPairing::Paired(found) = pairing else {
        return Err(ApiError::request(
            StatusCode::CONFLICT,
            "code_needed",
            format!("{whom} isn't one of your devices on Tailscale: pair it with the code it shows"),
        ));
    };
    let seen = Seen { node: found.node, name: found.name.clone(), address: found.address };
    ctx.status.reached_over_tailnet(found.fingerprint, seen);
    Ok(Json(Identity::new(&found.name, found.fingerprint)))
}

#[derive(Deserialize)]
struct Settings {
    tailscale: bool,
}

async fn settings(
    State(ctx): State<Arc<Context>>,
    BadRequestJson(body): BadRequestJson<Settings>,
) -> ApiResult<Json<ThisDevice>> {
    ctx.link
        .set_enabled(body.tailscale)
        .map_err(|e| ApiError::request(StatusCode::INTERNAL_SERVER_ERROR, "config_unavailable", e.to_string()))?;
    Ok(this_device(State(ctx)).await)
}

async fn sync_now(State(ctx): State<Arc<Context>>) -> ApiResult<Json<Rows>> {
    ctx.status.sync_now().await.map_err(|why| match why {
        RoundNotDone::Running => ApiError::request(
            StatusCode::GATEWAY_TIMEOUT,
            "sync_round_running",
            "the sync round is still running; try again in a moment",
        ),
        RoundNotDone::NotRunning => {
            ApiError::request(StatusCode::SERVICE_UNAVAILABLE, "sync_not_running", "sync isn't running on this device")
        }
    })?;
    devices(State(ctx)).await
}

pub async fn running_device(dir: &FsPath) -> kura_core::Result<Option<ThisDevice>> {
    ask(dir, reqwest::Method::GET, "/sync/device").await
}

pub async fn running_devices(dir: &FsPath) -> kura_core::Result<Option<Rows>> {
    ask(dir, reqwest::Method::GET, "/sync/devices").await
}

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
    let body = if body.is_empty() { &b"null"[..] } else { &body };
    serde_json::from_slice(body).map(Some).map_err(|e| unreachable(&e))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tailnet::NodeId;

    fn fp(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    #[test]
    fn a_device_is_listed_with_how_it_is_trusted_and_a_removed_one_is_not_listed() {
        let status = SyncStatus::default();
        let seen = |n: u8| Seen {
            node: NodeId(format!("node{n}")),
            name: format!("tailnet{n}"),
            address: format!("100.64.0.{n}:7879"),
        };
        for n in 1..=3 {
            status.reached_over_tailnet(fp(n), seen(n));
        }
        let paired = [PairedDevice {
            fingerprint: fp(1),
            name: "paired".into(),
            paired_at: Timestamp::UNIX_EPOCH,
            address: None,
        }];
        let removed_node = Blocked {
            fingerprint: fp(9),
            node: Some(NodeId("node3".into())),
            name: "removed".into(),
            at: Timestamp::UNIX_EPOCH,
        };
        let listed = |tailscale| {
            let rows = rows(&paired, std::slice::from_ref(&removed_node), &status, tailscale);
            rows.into_iter().map(|row| (row.who.name, row.trust)).collect::<Vec<_>>()
        };
        assert_eq!(
            listed(true),
            [("paired".to_owned(), vec![Trust::Code, Trust::Tailnet]), ("tailnet2".to_owned(), vec![Trust::Tailnet])]
        );
        assert_eq!(listed(false), [("paired".to_owned(), vec![Trust::Code]), ("tailnet2".to_owned(), vec![])]);
    }

    #[test]
    fn a_device_to_pair_again_is_a_paired_one_or_one_seen_on_the_tailnet_and_no_other() {
        let seen = |n: u8| Seen {
            node: NodeId(format!("node{n}")),
            name: format!("tailnet{n}"),
            address: format!("100.64.0.{n}:7879"),
        };
        let paired = [PairedDevice {
            fingerprint: fp(1),
            name: "paired".into(),
            paired_at: Timestamp::UNIX_EPOCH,
            address: Some("192.168.0.7:7879".into()),
        }];
        let on_tailnet = [(fp(1), seen(1)), (fp(2), seen(2))];

        let again = known(&paired, &on_tailnet, fp(1)).unwrap();
        assert_eq!((again.name.as_str(), again.address.as_deref()), ("paired", Some("192.168.0.7:7879")));
        let only_seen = known(&paired, &on_tailnet, fp(2)).unwrap();
        assert_eq!((only_seen.name.as_str(), only_seen.address.as_deref()), ("tailnet2", Some("100.64.0.2:7879")));
        assert_eq!(known(&paired, &on_tailnet, fp(3)), None);
    }

    #[test]
    fn the_device_list_keeps_its_json_shape() {
        let json = serde_json::json!({
            "paired": [{
                "name": "mac",
                "fingerprint": "01".repeat(32),
                "short": "0101 0101 0101",
                "address": "100.64.0.1:7879",
                "last_synced": "2025-11-25T15:14:00Z",
                "last_error": "sync failed: connection refused",
                "problem": "offline",
                "trust": ["code", "tailnet"],
            }]
        });
        let rows: Rows = serde_json::from_value(json.clone()).unwrap();
        assert_eq!(rows.devices[0].trust, [Trust::Code, Trust::Tailnet]);
        assert_eq!(rows.devices[0].problem, Some(Problem::Offline));
        assert_eq!(serde_json::to_value(&rows).unwrap(), json);
    }
}
