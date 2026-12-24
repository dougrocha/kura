use std::{
    convert::Infallible,
    fmt,
    net::{IpAddr, SocketAddr},
    path::Path,
    sync::{Arc, Mutex},
    task::Poll,
};

use axum::{
    Extension, Json, Router,
    body::Body,
    extract::State,
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::post,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use futures::{StreamExt, stream};
use jiff::Timestamp;
use kura_core::{Error, InvalidInput, Result};
use serde::{Deserialize, Serialize};

use crate::{
    HttpPeer, control,
    device::{self, Device, Fingerprint, PairedDevice, clean_name},
    discover,
    error::{ApiError, ApiResult, blocking},
    extract::Json as JsonBody,
    peer::{Bind, host_and_port},
    tailnet::{self, Link, NodeId, Route, Tailnet},
    tls::{Caller, Pin},
};

const SECRET_BYTES: usize = 16;
const FINGERPRINT_BYTES: usize = 32;

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(into = "String", try_from = "String")]
struct Secret([u8; SECRET_BYTES]);

impl Secret {
    fn random() -> Self {
        let mut bytes = [0; SECRET_BYTES];
        aws_lc_rs::rand::fill(&mut bytes).expect("the system's random source works");
        Self(bytes)
    }

    fn is(&self, other: &Self) -> bool {
        aws_lc_rs::constant_time::verify_slices_are_equal(&self.0, &other.0).is_ok()
    }
}

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Secret(…)")
    }
}

impl From<Secret> for String {
    fn from(secret: Secret) -> Self {
        URL_SAFE_NO_PAD.encode(secret.0)
    }
}

impl TryFrom<String> for Secret {
    type Error = &'static str;

    fn try_from(text: String) -> std::result::Result<Self, Self::Error> {
        URL_SAFE_NO_PAD.decode(text).ok().and_then(|b| b.try_into().ok()).map(Self).ok_or("not a pairing secret")
    }
}

#[derive(Debug, Clone)]
pub struct Invite {
    addresses: Vec<SocketAddr>,
    device: Fingerprint,
    secret: Secret,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BadLink {
    OlderKura,
    Broken,
}

impl BadLink {
    pub(crate) fn code(self) -> &'static str {
        match self {
            Self::OlderKura => "old_link",
            Self::Broken => "invalid_input",
        }
    }
}

impl fmt::Display for BadLink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::OlderKura => "that pairing link is from an older Kura; update Kura on the other device",
            Self::Broken => "that pairing link isn't whole; copy it again from the other device",
        })
    }
}

impl From<BadLink> for Error {
    fn from(bad: BadLink) -> Self {
        Self::Invalid(InvalidInput { field: "address", reason: bad.to_string() })
    }
}

impl Invite {
    pub fn read(text: &str) -> Option<std::result::Result<Self, BadLink>> {
        let text = text.trim();
        text.get(..5).filter(|scheme| scheme.eq_ignore_ascii_case("kura:"))?;
        Some(Self::parse(text))
    }

    fn parse(text: &str) -> std::result::Result<Self, BadLink> {
        let link = reqwest::Url::parse(text).map_err(|_| BadLink::Broken)?;
        if !link.host_str().is_some_and(|host| host.eq_ignore_ascii_case("pair")) {
            return Err(BadLink::Broken);
        }
        let value = |name: &str| link.query_pairs().find(|(n, _)| n == name).map(|(_, value)| value.into_owned());
        let Some(key) = value("key") else {
            return Err(if value("code").is_some() { BadLink::OlderKura } else { BadLink::Broken });
        };
        let key = URL_SAFE_NO_PAD.decode(key).map_err(|_| BadLink::Broken)?;
        let (device, secret) = key.split_at_checked(FINGERPRINT_BYTES).ok_or(BadLink::Broken)?;
        let addresses: Vec<SocketAddr> = link
            .query_pairs()
            .filter(|(name, _)| name == "address")
            .map(|(_, address)| address.parse().map_err(|_| BadLink::Broken))
            .collect::<std::result::Result<_, _>>()?;
        if addresses.is_empty() {
            return Err(BadLink::Broken);
        }
        Ok(Self {
            addresses,
            device: Fingerprint::from_bytes(device.try_into().expect("split at its length")),
            secret: Secret(secret.try_into().map_err(|_| BadLink::Broken)?),
        })
    }

    fn link(&self) -> String {
        let addresses: String = self.addresses.iter().map(|address| format!("address={address}&")).collect();
        let key = URL_SAFE_NO_PAD.encode([&self.device.as_bytes()[..], &self.secret.0].concat());
        format!("kura://pair?{addresses}key={key}")
    }
}

#[derive(Serialize, Deserialize)]
struct Ask {
    secret: Secret,
    name: String,
    port: u16,
}

#[derive(Serialize, Deserialize)]
struct Welcome {
    name: String,
}

#[derive(Clone)]
pub(crate) struct Pairing(Arc<Inner>);

struct Inner {
    device: Arc<Device>,
    shown: Mutex<Vec<Secret>>,
}

struct Shown {
    secret: Secret,
    pairing: Pairing,
}

impl Drop for Shown {
    fn drop(&mut self) {
        self.pairing.shown().retain(|secret| !secret.is(&self.secret));
    }
}

impl Pairing {
    pub(crate) fn new(device: Arc<Device>) -> Self {
        Self(Arc::new(Inner { device, shown: Mutex::default() }))
    }

    fn shown(&self) -> std::sync::MutexGuard<'_, Vec<Secret>> {
        self.0.shown.lock().expect("no panics while held")
    }

    fn show(&self) -> Shown {
        let secret = Secret::random();
        self.shown().push(secret);
        Shown { secret, pairing: self.clone() }
    }

    pub(crate) fn show_link(&self, addresses: Vec<SocketAddr>) -> Response {
        let shown = self.show();
        let invite = Invite { addresses, device: self.0.device.key.fingerprint(), secret: shown.secret };
        let line = serde_json::to_string(&LinkShown { link: invite.link() }).expect("plain data serializes") + "\n";
        let held = stream::poll_fn(move |_| {
            let _ = &shown;
            Poll::Pending
        });
        let body = stream::once(async { Ok::<_, Infallible>(line) }).chain(held);
        ([(header::CONTENT_TYPE, "application/x-ndjson")], Body::from_stream(body)).into_response()
    }

    fn admit(&self, caller: &Caller, ask: &Ask) -> ApiResult<Welcome> {
        if !self.shown().iter().any(|secret| secret.is(&ask.secret)) {
            return Err(ApiError::request(
                StatusCode::FORBIDDEN,
                "link_closed",
                "that pairing link isn't open any more; open Pair on the other device again",
            ));
        }
        let device = PairedDevice {
            fingerprint: caller.fingerprint,
            name: clean_name(&ask.name),
            paired_at: Timestamp::now(),
            address: Some(SocketAddr::new(caller.address.ip(), ask.port).to_string()),
        };
        self.0.device.pair(device)?;
        Ok(Welcome { name: self.0.device.key.name().to_owned() })
    }
}

pub(crate) fn router<S: Clone + Send + Sync + 'static>(pairing: Pairing) -> Router<S> {
    Router::new().route("/pair", post(admit)).with_state(pairing)
}

async fn admit(
    State(pairing): State<Pairing>,
    Extension(caller): Extension<Caller>,
    JsonBody(ask): JsonBody<Ask>,
) -> ApiResult<Json<Welcome>> {
    Ok(Json(blocking(move || pairing.admit(&caller, &ask)).await?))
}

#[derive(Serialize, Deserialize)]
struct LinkShown {
    link: String,
}

pub struct OpenLink {
    pub link: String,
    held: reqwest::Response,
}

impl OpenLink {
    pub async fn until_the_server_stops(mut self) {
        while let Ok(Some(_)) = self.held.chunk().await {}
    }
}

pub async fn open_link(dir: &Path) -> Result<OpenLink> {
    let stopped = || Error::Sync("this device's sync server isn't running: start it with `kura serve --sync`".into());
    let mut held = control::hold(dir, reqwest::Method::POST, "/sync/pairing").await?.ok_or_else(stopped)?;
    let mut line = Vec::new();
    while !line.ends_with(b"\n") {
        line.extend(held.chunk().await.ok().flatten().ok_or_else(stopped)?);
    }
    let LinkShown { link } = serde_json::from_slice(&line).map_err(|_| stopped())?;
    Ok(OpenLink { link, held })
}

pub async fn pair_by_link(invite: &Invite, device: &Device, port: u16) -> Result<PairedDevice> {
    if invite.device == device.key.fingerprint() {
        let reason = "that pairing link is this device's own; use it on the other device".to_owned();
        return Err(Error::Invalid(InvalidInput { field: "address", reason }));
    }
    let mut unreachable = None;
    for address in &invite.addresses {
        match pair_at(*address, invite, device, port).await {
            Err(e) if e.is_unreachable() => unreachable = Some(e),
            answered => return answered,
        }
    }
    Err(unreachable.expect("an invite has an address"))
}

async fn pair_at(address: SocketAddr, invite: &Invite, device: &Device, port: u16) -> Result<PairedDevice> {
    let address = address.to_string();
    let server = HttpPeer::build(&address, device, Pin::Exactly(invite.device), Bind::Any)?;
    let ask = Ask { secret: invite.secret, name: device.key.name().to_owned(), port };
    let Welcome { name } = server.post("pair", &ask).await?;
    let them = PairedDevice {
        fingerprint: invite.device,
        name: clean_name(&name),
        paired_at: Timestamp::now(),
        address: Some(address),
    };
    let (paired, blocked, saved) = (device.paired.clone(), device.blocked.clone(), them.clone());
    blocking(move || device::pair(&paired, &blocked, saved)).await?;
    Ok(them)
}

#[derive(Debug, Clone)]
pub struct Found {
    pub name: String,
    pub dns_name: Option<String>,
    pub fingerprint: Fingerprint,
    pub node: NodeId,
    pub address: String,
}

#[derive(Debug, Clone)]
pub enum TailnetPairing {
    Paired(Found),
    Saved(PairedDevice),
    NeedsLink,
    TailscaleOff,
    NotAccepted,
}

pub async fn pair_over_tailnet(address: &str, device: &Device, link: &Link, port: u16) -> Result<TailnetPairing> {
    let (host, named_port) = host_and_port(address)?;
    over_tailnet(&host, named_port.unwrap_or(port), device, link).await
}

async fn over_tailnet(host: &str, port: u16, device: &Device, link: &Link) -> Result<TailnetPairing> {
    if !link.enabled_off_thread().await {
        return Ok(TailnetPairing::NeedsLink);
    }
    let (me, peers) = match link.status().await {
        Tailnet::Running { me, peers, .. } => (me, peers),
        Tailnet::Off { installed: true, .. } => return Ok(TailnetPairing::NeedsLink),
        Tailnet::Off { installed: false, .. } => {
            return through_tunnel(host, port, device, &discover::interfaces()).await;
        }
    };
    let Some((node, Route { remote, local })) = tailnet::own_device(&me, &peers, host, port) else {
        return Ok(TailnetPairing::NeedsLink);
    };

    let (blocked, id) = (device.blocked.clone(), node.id.clone());
    blocking(move || blocked.lift_node(&id)).await?;
    let remote = remote.to_string();
    let peer = HttpPeer::build(&remote, device, Pin::FirstSeen, Bind::Tailnet(local))?;
    match kura_core::Peer::hello(&peer).await {
        Err(Error::Refused { .. }) => return Ok(TailnetPairing::NeedsLink),
        result => result?,
    };
    let fingerprint = peer.last_accepted_fingerprint().expect("a reply means TLS showed a certificate");
    let blocked = device.blocked.clone();
    blocking(move || blocked.lift_certificate(fingerprint)).await?;
    Ok(TailnetPairing::Paired(Found {
        name: node.name.clone(),
        dns_name: node.dns_name.clone(),
        fingerprint,
        node: node.id.clone(),
        address: remote,
    }))
}

async fn through_tunnel(
    host: &str,
    port: u16,
    device: &Device,
    interfaces: &[(String, IpAddr)],
) -> Result<TailnetPairing> {
    let name = host.trim_matches(['[', ']']);
    let found: Vec<SocketAddr> = match name.parse::<IpAddr>() {
        Ok(ip) => vec![SocketAddr::new(ip, port)],
        Err(_) => tokio::net::lookup_host((name, port)).await.map(Iterator::collect).unwrap_or_default(),
    };
    let Some(remote) = found.iter().find(|address| tailnet::in_tailnet_range(address.ip())) else {
        let tunnel_is_up = interfaces.iter().any(|(_, ip)| tailnet::tunnel_address(interfaces, *ip).is_some());
        return match (found.is_empty(), tunnel_is_up) {
            (true, true) => Err(Error::Unreachable(format!("couldn't find {host}"))),
            (true, false) => Ok(TailnetPairing::TailscaleOff),
            (false, _) => Ok(TailnetPairing::NeedsLink),
        };
    };
    match tailnet::tunnel_address(interfaces, remote.ip()) {
        Some(local) => join(name, *remote, Bind::Tailnet(local), device).await,
        None => Ok(TailnetPairing::TailscaleOff),
    }
}

pub(crate) async fn join(typed: &str, remote: SocketAddr, bind: Bind, device: &Device) -> Result<TailnetPairing> {
    let address = remote.to_string();
    let peer = HttpPeer::build(&address, device, Pin::FirstSeen, bind)?;
    match kura_core::Peer::hello(&peer).await {
        Err(Error::Refused { .. }) => return Ok(TailnetPairing::NotAccepted),
        result => result?,
    };
    let fingerprint = peer.last_accepted_fingerprint().expect("a reply means TLS showed a certificate");
    let known = peer.tailscale_name();
    let name = known.as_deref().and_then(|full| full.split('.').next()).unwrap_or(typed);
    let them =
        PairedDevice { fingerprint, name: clean_name(name), paired_at: Timestamp::now(), address: Some(address) };
    let (paired, blocked, saved) = (device.paired.clone(), device.blocked.clone(), them.clone());
    blocking(move || device::pair(&paired, &blocked, saved)).await?;
    Ok(TailnetPairing::Saved(them))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::SYNC_PORT;

    struct Fixed(Tailnet);

    impl tailnet::Tailscale for Fixed {
        fn status(&self) -> futures::future::BoxFuture<'_, Tailnet> {
            Box::pin(async { self.0.clone() })
        }

        fn whois(&self, _: std::net::IpAddr) -> futures::future::BoxFuture<'_, Option<tailnet::Node>> {
            Box::pin(async { None })
        }
    }

    fn ts_node(n: u8, name: &str, domain: &str, user: u64) -> tailnet::Node {
        tailnet::Node {
            id: NodeId(format!("n{n}")),
            user: tailnet::UserId(user),
            name: name.into(),
            dns_name: Some(format!("{name}.{domain}")),
            ips: vec![std::net::Ipv4Addr::new(100, 64, 0, n).into()],
            tagged: false,
            online: true,
        }
    }

    fn my_tailnet() -> (tailnet::Node, Vec<tailnet::Node>) {
        let me = ts_node(1, "mac", "example.ts.net", 1);
        let laptop = ts_node(2, "laptop", "example.ts.net", 1);
        let shared_in = ts_node(3, "laptop", "other.ts.net", 2);
        let tagged = tailnet::Node { tagged: true, ..ts_node(4, "server", "example.ts.net", 1) };
        (me, vec![shared_in, laptop, tagged])
    }

    #[tokio::test]
    async fn a_phone_dials_only_tailscale_addresses_and_only_while_tailscale_is_on() {
        let tmp = tempfile::tempdir().unwrap();
        let device = Device::open(&tmp.path().join("device")).unwrap();
        let off = [("pdp_ip0".to_owned(), "100.70.1.2".parse().unwrap())];
        for (typed, wanted) in [
            ("100.64.0.2", "TailscaleOff"),
            ("[fd7a:115c:a1e0::2]", "TailscaleOff"),
            ("nosuch.invalid", "TailscaleOff"),
            ("192.168.0.2", "NeedsLink"),
            ("localhost", "NeedsLink"),
        ] {
            let pairing = through_tunnel(typed, SYNC_PORT, &device, &off).await.unwrap();
            assert_eq!(format!("{pairing:?}"), wanted, "{typed}");
        }
        let on = [("utun4".to_owned(), "fd7a:115c:a1e0::9".parse().unwrap())];
        assert!(through_tunnel("nosuch.invalid", SYNC_PORT, &device, &on).await.unwrap_err().is_unreachable());
    }

    #[test]
    fn a_typed_name_finds_my_device_by_its_full_magicdns_name_or_first_label_whatever_its_case_or_port() {
        let (me, peers) = my_tailnet();
        let found = |typed: &str| {
            let (host, port) = host_and_port(typed).unwrap();
            tailnet::own_device(&me, &peers, &host, port.unwrap_or(SYNC_PORT))
                .map(|(_, route)| route.remote.to_string())
        };
        for typed in [
            "laptop",
            "LAPTOP",
            "laptop.",
            "laptop.example.ts.net",
            "Laptop.Example.TS.net",
            "laptop.example.ts.net.",
            "100.64.0.2",
        ] {
            assert_eq!(found(typed).as_deref(), Some("100.64.0.2:7879"), "{typed}");
        }
        assert_eq!(found("laptop.example.ts.net:17879").as_deref(), Some("100.64.0.2:17879"));
        assert_eq!(found("LAPTOP.:17879").as_deref(), Some("100.64.0.2:17879"));
        for typed in [
            "laptop.other.ts.net",
            "100.64.0.3",
            "laptop.example",
            "laptop.example.ts.net.evil.com",
            "lap",
            "server",
            "server.example.ts.net",
            "mac",
            "mac.example.ts.net",
            "192.168.0.2",
        ] {
            assert_eq!(found(typed), None, "{typed}");
        }
    }

    #[tokio::test]
    async fn a_name_that_is_not_my_own_device_on_tailscale_needs_a_link_without_dialing_anyone() {
        let tmp = tempfile::tempdir().unwrap();
        let device = Device::open(&tmp.path().join("device")).unwrap();
        let (me, peers) = my_tailnet();
        let running = Tailnet::Running { me, login: "me@example.com".into(), peers };
        let link = Link::new(Fixed(running), kura_core::ConfigFile::at(tmp.path().join("config.toml")));
        for typed in ["laptop.other.ts.net", "server", "nosuch.invalid:7879", "192.0.2.1", "[::1]:7879", "mac"] {
            let pairing = pair_over_tailnet(typed, &device, &link, SYNC_PORT).await.unwrap();
            assert!(matches!(pairing, TailnetPairing::NeedsLink), "{typed}");
        }
        for typed in ["", "https://laptop", "laptop/x", "::1"] {
            let err = pair_over_tailnet(typed, &device, &link, SYNC_PORT).await.unwrap_err();
            assert_eq!(err.code(), "invalid_input", "{typed}");
        }
        link.set_enabled(false).unwrap();
        let pairing = pair_over_tailnet("laptop", &device, &link, SYNC_PORT).await.unwrap();
        assert!(matches!(pairing, TailnetPairing::NeedsLink), "Tailscale sync is off");
    }

    #[test]
    fn a_link_says_every_address_in_order_the_certificate_and_the_secret_and_never_prints_the_secret() {
        let fixture: serde_json::Value =
            serde_json::from_str(include_str!("../../../fixtures/pair-link.json")).unwrap();
        let addresses: Vec<SocketAddr> =
            fixture["addresses"].as_array().unwrap().iter().map(|a| a.as_str().unwrap().parse().unwrap()).collect();
        let invite = Invite {
            addresses: addresses.clone(),
            device: fixture["device"].as_str().unwrap().parse().unwrap(),
            secret: fixture["secret"].as_str().unwrap().to_owned().try_into().unwrap(),
        };
        let link = invite.link();
        assert_eq!(link, fixture["link"].as_str().unwrap());

        for typed in [link.clone(), format!("  {link}\n"), link.replace("kura://pair", "KURA://Pair")] {
            let read = Invite::read(&typed).unwrap().unwrap();
            assert_eq!((read.addresses, read.device), (addresses.clone(), invite.device));
            assert!(read.secret.is(&invite.secret));
        }
        assert!(!format!("{invite:?}").contains(fixture["secret"].as_str().unwrap()));
    }

    #[test]
    fn an_address_is_not_a_link_an_old_link_says_to_update_and_a_cut_one_is_broken() {
        for address in ["laptop", "192.168.1.20:7879", "laptop.example.ts.net", "", "kura"] {
            assert!(Invite::read(address).is_none(), "{address}");
        }
        let invite =
            Invite { addresses: vec!["10.0.0.2:7879".parse().unwrap()], device: fp(1), secret: Secret::random() };
        let link = invite.link();
        let old = "kura://pair?address=10.0.0.2:7879&code=007406";
        assert_eq!(Invite::read(old).unwrap().unwrap_err(), BadLink::OlderKura);
        for broken in [
            &link[..link.len() - 4],
            &format!("{link}AAAA"),
            &link.replace("10.0.0.2:7879", "laptop"),
            &link.replace("address=10.0.0.2:7879&", ""),
            &link.replace("//pair", "//unpair"),
            "kura://pair",
            "kura:",
        ] {
            assert_eq!(Invite::read(broken).unwrap().unwrap_err(), BadLink::Broken, "{broken}");
        }
    }

    fn fp(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    #[test]
    fn a_link_lets_in_every_device_that_has_it_until_it_closes() {
        let tmp = tempfile::tempdir().unwrap();
        let me = Arc::new(Device::open(tmp.path()).unwrap());
        let pairing = Pairing::new(me.clone());
        let caller = |n: u8| Caller { fingerprint: fp(n), address: "10.0.0.2:5000".parse().unwrap(), claim: None };
        let ask = |secret, name: &str| Ask { secret, name: name.into(), port: 7879 };
        let refused = |answer: ApiResult<Welcome>| matches!(answer, Err(ApiError::Request { code: "link_closed", .. }));

        let (first, second) = (pairing.show(), pairing.show());
        assert!(refused(pairing.admit(&caller(1), &ask(Secret::random(), "guesser"))));
        assert!(pairing.admit(&caller(1), &ask(first.secret, "phone")).is_ok());
        assert!(pairing.admit(&caller(2), &ask(first.secret, "tablet")).is_ok());

        let gone = first.secret;
        drop(first);
        assert!(refused(pairing.admit(&caller(3), &ask(gone, "late"))));
        assert!(pairing.admit(&caller(3), &ask(second.secret, "laptop")).is_ok(), "the other link closed too");

        let paired = me.paired.list().unwrap();
        assert_eq!(paired.iter().map(|d| d.name.as_str()).collect::<Vec<_>>(), ["phone", "tablet", "laptop"]);
        assert_eq!(paired[0].address.as_deref(), Some("10.0.0.2:7879"));
    }
}
