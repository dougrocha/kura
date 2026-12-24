//! | Method | Path                          | Does                                           |
//! |--------|-------------------------------|------------------------------------------------|
//! | GET    | /sync/device                  | this device: name, fingerprint, Tailscale      |
//! | GET    | /sync/devices                 | every device, with its last sync               |
//! | DELETE | /sync/devices/{fingerprint}   | remove a device, and keep it out               |
//! | GET    | /sync/nearby                  | devices on the network, for 1.5 s              |
//! | POST   | /sync/pairing                 | `{"link"}` on a line; works until you hang up  |
//! | POST   | /sync/pair                    | pair with `{"address"}`, or a pairing link there |
//! | POST   | /sync/now                     | run a pull round, then answer as /sync/devices |
//! | PUT    | /sync/settings                | `{"tailscale": bool}`, answers as /sync/device |
//!
//! Every body is JSON, and an error is the usual `{"code", "message"}`, with
//! `message` for a person: 400 for bad input, 404 for an unknown device, 409 for
//! a pairing refused, for one that needs a link (`link_needed`) or Tailscale
//! turned on here (`tailscale_off`), and for a device on Tailscale that doesn't
//! take this one for its owner's (`not_accepted`), 502 for a
//! device that can't be reached (`unreachable`), 504 for a pull round still
//! running after 30 s, 503 when sync isn't running or this device is on no
//! network to pair over, and 500 when this device's own files fail. A pairing
//! link from before links carried a secret is 400 `old_link`.

use std::{
    collections::HashSet,
    net::{IpAddr, SocketAddr},
    path::Path as FsPath,
    sync::Arc,
    time::Duration,
};

use axum::{
    Json, Router,
    extract::State,
    http::StatusCode,
    response::Response,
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
    pair::{self, Invite},
    sync::{Context, RoundNotDone, Seen, SyncStatus},
    tailnet::Tailnet,
};

const CONNECT_WITHIN: Duration = Duration::from_millis(500);
const ANSWER_WITHIN: Duration = Duration::from_secs(15);

pub(crate) fn router(ctx: Arc<Context>) -> Router {
    Router::new()
        .route("/sync/device", get(this_device))
        .route("/sync/devices", get(devices))
        .route("/sync/devices/{fingerprint}", delete(unpair))
        .route("/sync/nearby", get(nearby))
        .route("/sync/pairing", post(show_link))
        .route("/sync/pair", post(pair_with))
        .route("/sync/now", post(sync_now))
        .route("/sync/settings", put(settings))
        .fallback(extract::no_route)
        .method_not_allowed_fallback(extract::wrong_method)
        .with_state(ctx)
        .layer(axum::middleware::from_fn(crate::finish_even_if_the_client_leaves))
        .layer(axum::middleware::from_fn(crate::return_the_request_id))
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
        /// What another device types to reach this one, such as `arsene.example.ts.net`.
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
            let name = me.dns_name.unwrap_or(me.name);
            let port = ctx.status.port();
            let address = if port == crate::SYNC_PORT { name } else { format!("{name}:{port}") };
            TailscaleState::SignedIn { address, login }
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
    /// Its MagicDNS name, from Tailscale or as the device itself reported it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailscale_name: Option<String>,
    /// When the two last paired. Absent for a device only seen on Tailscale.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub paired_at: Option<Timestamp>,
    pub last_synced: Option<Timestamp>,
    pub last_error: Option<String>,
    /// What `last_error` means. Absent from older servers.
    #[serde(default)]
    pub problem: Option<Problem>,
    pub trust: Trust,
}

/// Why this device syncs with another one. On the wire it is the list of `"paired"` and `"tailnet"`
/// that hold, in that order.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(into = "Vec<TrustedBy>", from = "Vec<TrustedBy>")]
pub struct Trust {
    /// The two were paired.
    pub paired: bool,
    /// It is one of this account's devices on Tailscale, and Tailscale sync is on.
    pub tailnet: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum TrustedBy {
    Paired,
    Tailnet,
}

impl From<Trust> for Vec<TrustedBy> {
    fn from(trust: Trust) -> Self {
        [(trust.paired, TrustedBy::Paired), (trust.tailnet, TrustedBy::Tailnet)]
            .into_iter()
            .filter_map(|(holds, by)| holds.then_some(by))
            .collect()
    }
}

impl From<Vec<TrustedBy>> for Trust {
    fn from(list: Vec<TrustedBy>) -> Self {
        Self { paired: list.contains(&TrustedBy::Paired), tailnet: list.contains(&TrustedBy::Tailnet) }
    }
}

/// Every device this one knows: those paired and those only seen on Tailscale.
#[derive(Debug, Serialize, Deserialize)]
pub struct Rows {
    #[serde(rename = "paired")]
    pub devices: Vec<Row>,
}

async fn devices(State(ctx): State<Arc<Context>>) -> ApiResult<Json<Rows>> {
    let device = ctx.device.clone();
    let (paired, blocked) = blocking(move || Ok::<_, Error>((device.paired.list()?, device.blocked.list()?))).await?;
    let mut devices = rows(&paired, &blocked, &ctx.status, ctx.link.enabled_off_thread().await);
    if devices.iter().any(|row| row.tailscale_name.is_none()) {
        name_by_address(&mut devices, &ctx.link.status().await);
    }
    Ok(Json(Rows { devices }))
}

fn name_by_address(rows: &mut [Row], tailnet: &Tailnet) {
    let Tailnet::Running { peers, .. } = tailnet else { return };
    for row in rows.iter_mut().filter(|row| row.tailscale_name.is_none()) {
        let Some(at) = row.address.as_deref().and_then(|address| address.parse::<SocketAddr>().ok()) else { continue };
        let node = peers.iter().find(|node| node.ips.contains(&at.ip().to_canonical()));
        row.tailscale_name = node.map(|node| node.dns_name.clone().unwrap_or_else(|| node.name.clone()));
    }
}

pub fn rows(paired: &[PairedDevice], blocked: &[Blocked], status: &SyncStatus, tailscale: bool) -> Vec<Row> {
    let mut seen = status.seen_over_tailnet();
    seen.sort_by(|a, b| a.1.name.cmp(&b.1.name).then(a.0.cmp(&b.0)));
    let removed = |fingerprint: Fingerprint, seen: Option<&Seen>| {
        blocked.iter().any(|b| b.fingerprint == fingerprint || seen.is_some_and(|s| b.node.as_ref() == Some(&s.node)))
    };
    let row = |who, address, tailnet: Option<&Seen>, fingerprint: Fingerprint, trust: Trust| {
        let reported = status.reported_name(fingerprint);
        let status = status.of(fingerprint);
        Row {
            who,
            address,
            tailscale_name: tailnet
                .map(|s| s.dns_name.clone().unwrap_or_else(|| s.name.clone()))
                .or(reported.map(|name| name.0)),
            paired_at: None,
            last_synced: status.last_synced,
            last_error: status.last_error,
            problem: status.problem,
            trust,
        }
    };

    let mut rows = Vec::new();
    for d in paired {
        let tailnet = seen.iter().find(|(fingerprint, _)| *fingerprint == d.fingerprint).map(|(_, s)| s);
        let trust = Trust { paired: true, tailnet: tailnet.is_some() && tailscale };
        let address = tailnet.map_or(d.address.clone(), |s| Some(s.address.clone()));
        let row = row(Identity::new(&d.name, d.fingerprint), address, tailnet, d.fingerprint, trust);
        rows.push(Row { paired_at: Some(d.paired_at), ..row });
    }
    for (fingerprint, s) in &seen {
        if paired.iter().any(|d| d.fingerprint == *fingerprint) || removed(*fingerprint, Some(s)) {
            continue;
        }
        let trust = Trust { paired: false, tailnet: tailscale };
        rows.push(row(Identity::new(&s.name, *fingerprint), Some(s.address.clone()), Some(s), *fingerprint, trust));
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
    let found = discover::nearby_devices(&ctx.discovery, &ctx.device).await?;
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

async fn show_link(State(ctx): State<Arc<Context>>) -> ApiResult<Response> {
    let addresses = reachable_at(&ctx).await;
    if addresses.is_empty() {
        return Err(ApiError::request(
            StatusCode::SERVICE_UNAVAILABLE,
            "no_network",
            "this device isn't on a network another device could reach it over",
        ));
    }
    Ok(ctx.pairing.show_link(addresses))
}

async fn reachable_at(ctx: &Context) -> Vec<SocketAddr> {
    let bound = ctx.status.address();
    if !bound.ip().is_unspecified() {
        return vec![bound];
    }
    let on_tailnet = match ctx.link.status().await {
        Tailnet::Running { me, .. } => me.ips.into_iter().find(IpAddr::is_ipv4),
        Tailnet::Off { .. } => None,
    };
    let ips = on_tailnet.into_iter().chain(discover::lan_addresses());
    ips.map(|ip| SocketAddr::new(ip, bound.port())).collect()
}

#[derive(Deserialize)]
struct PairRequest {
    address: String,
}

async fn pair_with(
    State(ctx): State<Arc<Context>>,
    BadRequestJson(body): BadRequestJson<PairRequest>,
) -> ApiResult<Json<Identity>> {
    let address = body.address.trim();
    if let Some(invite) = Invite::read(address) {
        let invite = invite.map_err(|bad| ApiError::request(StatusCode::BAD_REQUEST, bad.code(), bad.to_string()))?;
        let them = pair::pair_by_link(&invite, &ctx.device, ctx.status.port()).await?;
        ctx.status.poked_by(them.fingerprint);
        return Ok(Json(Identity::new(&them.name, them.fingerprint)));
    }
    let pairing = pair::pair_over_tailnet(address, &ctx.device, &ctx.link, ctx.status.port()).await?;
    tailnet_paired(&ctx, pairing, address)
}

fn tailnet_paired(ctx: &Context, pairing: pair::TailnetPairing, whom: &str) -> ApiResult<Json<Identity>> {
    let conflict = |code, message| Err(ApiError::request(StatusCode::CONFLICT, code, message));
    let found = match pairing {
        pair::TailnetPairing::Paired(found) => found,
        pair::TailnetPairing::Saved(them) => {
            ctx.status.poked_by(them.fingerprint);
            return Ok(Json(Identity::new(&them.name, them.fingerprint)));
        }
        pair::TailnetPairing::NeedsLink => {
            let why =
                format!("{whom} isn't one of your devices on Tailscale: scan its QR code or paste its pairing link");
            return conflict("link_needed", why);
        }
        pair::TailnetPairing::TailscaleOff => {
            return conflict("tailscale_off", format!("turn on Tailscale on this device to reach {whom}"));
        }
        pair::TailnetPairing::NotAccepted => {
            let why = format!("{whom} didn't accept this device: check that both use the same Tailscale account");
            return conflict("not_accepted", why);
        }
    };
    let seen = Seen { node: found.node, name: found.name.clone(), dns_name: found.dns_name, address: found.address };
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
    ask_within(ANSWER_WITHIN, dir, method, path).await
}

async fn ask_within<T: serde::de::DeserializeOwned>(
    answer_within: Duration,
    dir: &FsPath,
    method: reqwest::Method,
    path: &str,
) -> kura_core::Result<Option<T>> {
    let Some(response) = open(Some(answer_within), dir, method, path).await? else { return Ok(None) };
    let body = response.bytes().await.map_err(|e| unreachable(&e))?;
    let body = if body.is_empty() { &b"null"[..] } else { &body };
    serde_json::from_slice(body).map(Some).map_err(|e| unreachable(&e))
}

pub(crate) async fn hold(
    dir: &FsPath,
    method: reqwest::Method,
    path: &str,
) -> kura_core::Result<Option<reqwest::Response>> {
    open(None, dir, method, path).await
}

fn unreachable(why: &dyn std::fmt::Display) -> Error {
    Error::Sync(format!("this device's sync server: {why}"))
}

async fn open(
    answer_within: Option<Duration>,
    dir: &FsPath,
    method: reqwest::Method,
    path: &str,
) -> kura_core::Result<Option<reqwest::Response>> {
    let published = match std::fs::read_to_string(device::control_path(dir)) {
        Ok(text) => Some(text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(unreachable(&e)),
    };
    let mut client = reqwest::Client::builder().no_proxy();
    if let Some(within) = answer_within {
        client = client.timeout(within);
    }
    let request = match published {
        Some(text) => {
            let (token, port) =
                loopback(&text).ok_or_else(|| unreachable(&format_args!("{text:?} isn't a control address")))?;
            let client = client.connect_timeout(CONNECT_WITHIN).build().map_err(|e| unreachable(&e))?;
            client.request(method, format!("http://127.0.0.1:{port}{path}")).bearer_auth(token)
        }
        #[cfg(unix)]
        None => {
            let client = client.unix_socket(device::socket_path(dir)).build().map_err(|e| unreachable(&e))?;
            client.request(method, format!("http://kura{path}"))
        }
        #[cfg(not(unix))]
        None => return Ok(None),
    };
    let response = match request.send().await {
        Ok(response) => response,
        Err(e) if e.is_connect() => return Ok(None),
        Err(e) => return Err(unreachable(&e)),
    };
    let status = response.status();
    if !status.is_success() {
        let body = response.bytes().await.map_err(|e| unreachable(&e))?;
        let message = serde_json::from_slice::<crate::wire::ErrorBody>(&body)
            .map_or_else(|_| String::from_utf8_lossy(&body).into_owned(), |e| e.message);
        return Err(unreachable(&format_args!("answered {status}: {message}")));
    }
    Ok(Some(response))
}

fn loopback(text: &str) -> Option<(&str, u16)> {
    let (token, port) = text.strip_prefix("tcp://")?.split_once("@127.0.0.1:")?;
    Some((token, port.parse().ok()?)).filter(|(token, _)| !token.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tailnet::{Node, NodeId, UserId};

    fn fp(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    #[test]
    fn a_device_is_listed_with_how_it_is_trusted_and_a_removed_one_is_not_listed() {
        let status = SyncStatus::default();
        let seen = |n: u8| Seen {
            node: NodeId(format!("node{n}")),
            name: format!("tailnet{n}"),
            dns_name: None,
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
        let trust = |paired, tailnet| Trust { paired, tailnet };
        assert_eq!(
            listed(true),
            [("paired".to_owned(), trust(true, true)), ("tailnet2".to_owned(), trust(false, true))]
        );
        assert_eq!(
            listed(false),
            [("paired".to_owned(), trust(true, false)), ("tailnet2".to_owned(), trust(false, false))]
        );
    }

    #[test]
    fn a_phone_that_cannot_tell_its_tailscale_name_gets_it_from_the_address_it_was_paired_at() {
        let node = |id: &str, ip: &str| Node {
            id: NodeId(id.into()),
            user: UserId(1),
            name: id.into(),
            dns_name: Some(format!("{id}.tail1234.ts.net")),
            ips: vec![ip.parse().unwrap()],
            tagged: false,
            online: false,
        };
        let paired = |n: u8, address: &str| PairedDevice {
            fingerprint: fp(n),
            name: format!("device{n}"),
            paired_at: Timestamp::UNIX_EPOCH,
            address: Some(address.into()),
        };
        let devices = [paired(1, "100.64.0.7:7879"), paired(2, "192.168.0.9:7879")];
        let mut rows = rows(&devices, &[], &SyncStatus::default(), true);
        let (me, peers) = (node("pc", "100.64.0.1"), vec![node("phone", "100.64.0.7")]);
        name_by_address(&mut rows, &Tailnet::Running { me, login: "me@example.com".into(), peers });
        let names: Vec<_> = rows.iter().map(|row| row.tailscale_name.as_deref()).collect();
        assert_eq!(names, [Some("phone.tail1234.ts.net"), None]);
    }

    #[tokio::test]
    async fn a_program_that_took_over_a_crashed_runs_port_and_says_nothing_is_not_waited_for() {
        let tmp = tempfile::tempdir().unwrap();
        let mute = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let left_behind = format!("tcp://gone@{}", mute.local_addr().unwrap());
        std::fs::write(device::control_path(tmp.path()), left_behind).unwrap();
        let asked = ask_within::<serde_json::Value>(
            Duration::from_millis(50),
            tmp.path(),
            reqwest::Method::GET,
            "/sync/device",
        );
        assert!(matches!(asked.await, Err(Error::Sync(_))));
    }

    #[test]
    fn the_device_list_keeps_its_json_shape() {
        let json = serde_json::json!({
            "paired": [{
                "name": "mac",
                "fingerprint": "01".repeat(32),
                "short": "0101 0101 0101",
                "address": "100.64.0.1:7879",
                "paired_at": "2025-11-20T09:30:00Z",
                "last_synced": "2025-11-25T15:14:00Z",
                "last_error": "sync failed: connection refused",
                "problem": "offline",
                "trust": ["paired", "tailnet"],
            }]
        });
        let rows: Rows = serde_json::from_value(json.clone()).unwrap();
        assert_eq!(rows.devices[0].trust, Trust { paired: true, tailnet: true });
        assert_eq!(rows.devices[0].problem, Some(Problem::Offline));
        assert_eq!(serde_json::to_value(&rows).unwrap(), json);
    }
}
