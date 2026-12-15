use std::{
    collections::HashMap,
    fmt,
    net::SocketAddr,
    path::Path,
    str::FromStr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use aws_lc_rs::hmac;
use axum::{Extension, Json, Router, extract::State, http::StatusCode, routing::post};
use jiff::Timestamp;
use kura_core::{Error, InvalidInput, Result};
use serde::{Deserialize, Serialize};
use spake2::{Ed25519Group, Identity, Password, Spake2};

use crate::{
    HttpPeer, SYNC_PORT, control,
    device::{self, Device, Fingerprint, PairedDevice, clean_name},
    error::{ApiError, ApiResult, blocking},
    peer::{Bind, host_and_port},
    sync::Seen,
    tailnet::{self, Link, NodeId, Route, Tailnet},
    tls::{Caller, Pin},
};

const WINDOW: Duration = Duration::from_secs(120);
const TRIES: u8 = 3;
const MAX_PENDING: usize = 8;
const CODE_SPACE: u32 = 1_000_000;
const REJECTION_SAMPLING_LIMIT: u32 = u32::MAX / CODE_SPACE * CODE_SPACE;
const SERVER_ID: &[u8] = b"kura pair server";
const CLIENT_ID: &[u8] = b"kura pair client";

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Code(u32);

impl Code {
    fn random() -> Self {
        loop {
            let mut bytes = [0; 4];
            aws_lc_rs::rand::fill(&mut bytes).expect("the system's random source works");
            let n = u32::from_be_bytes(bytes);
            if n < REJECTION_SAMPLING_LIMIT {
                return Self(n % CODE_SPACE);
            }
        }
    }

    fn password(self) -> Password {
        Password::new(format!("{:06}", self.0))
    }
}

impl fmt::Display for Code {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:03} {:03}", self.0 / 1000, self.0 % 1000)
    }
}

impl fmt::Debug for Code {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Code(…)")
    }
}

impl FromStr for Code {
    type Err = Error;

    fn from_str(s: &str) -> Result<Self> {
        let digits: String = s.chars().filter(|c| !c.is_whitespace()).collect();
        match digits.len() == 6 && digits.bytes().all(|b| b.is_ascii_digit()) {
            true => Ok(Self(digits.parse().expect("six digits"))),
            false => Err(Error::Invalid(InvalidInput {
                field: "code",
                reason: "a pairing code is six digits, like 482 913".to_owned(),
            })),
        }
    }
}

#[derive(Clone, Copy)]
enum Side {
    Server,
    Client,
}

fn transcript(server: Fingerprint, client: Fingerprint, server_name: &str, client_name: &str) -> Vec<u8> {
    let mut out = b"kura pairing v1".to_vec();
    out.extend_from_slice(server.as_bytes());
    out.extend_from_slice(client.as_bytes());
    for name in [server_name, client_name] {
        out.extend_from_slice(&u32::try_from(name.len()).expect("names are short").to_be_bytes());
        out.extend_from_slice(name.as_bytes());
    }
    out
}

fn signed(side: Side, transcript: &[u8]) -> Vec<u8> {
    let label: &[u8] = match side {
        Side::Server => b"server proof",
        Side::Client => b"client proof",
    };
    [label, transcript].concat()
}

fn proof(key: &[u8], side: Side, transcript: &[u8]) -> String {
    kura_core::hex::encode(hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), &signed(side, transcript)))
}

fn proves(key: &[u8], side: Side, transcript: &[u8], given: &str) -> bool {
    let Ok(given) = kura_core::hex::decode(given) else { return false };
    hmac::verify(&hmac::Key::new(hmac::HMAC_SHA256, key), &signed(side, transcript), &given).is_ok()
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Hello {
    spake: String,
    name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    port: Option<u16>,
}

#[derive(Serialize, Deserialize)]
struct Confirm {
    proof: String,
}

#[derive(Clone)]
pub(crate) struct Pairing(Arc<Inner>);

struct Inner {
    device: Arc<Device>,
    window: Mutex<Option<Window>>,
}

struct Window {
    code: Code,
    closes: Instant,
    tries_left: u8,
    pending: HashMap<Fingerprint, Pending>,
}

struct Pending {
    name: String,
    key: Vec<u8>,
    port: Option<u16>,
}

impl Pairing {
    pub(crate) fn new(device: Arc<Device>) -> Self {
        Self(Arc::new(Inner { device, window: Mutex::new(None) }))
    }

    fn open(&self) -> Code {
        let code = Code::random();
        *self.lock() =
            Some(Window { code, closes: crate::clock::now() + WINDOW, tries_left: TRIES, pending: HashMap::new() });
        code
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Option<Window>> {
        self.0.window.lock().expect("no panics while held")
    }

    fn hello(&self, caller: &Caller, hello: &Hello) -> ApiResult<Hello> {
        let mut window = self.lock();
        let open = window.as_mut().filter(|w| w.tries_left > 0 && crate::clock::now() < w.closes);
        let Some(open) = open else {
            *window = None;
            return Err(no_window());
        };
        if open.pending.len() >= MAX_PENDING && !open.pending.contains_key(&caller.fingerprint) {
            return Err(refused("too_many_pairings", "too many devices are pairing at once"));
        }
        let message = kura_core::hex::decode(&hello.spake).unwrap_or_default();
        let (spake, reply) = Spake2::<Ed25519Group>::start_a(
            &open.code.password(),
            &Identity::new(SERVER_ID),
            &Identity::new(CLIENT_ID),
        );
        let key = spake.finish(&message).map_err(|_| refused("bad_pairing", "that isn't a pairing message"))?;
        let port = hello.port.filter(|&p| p != 0);
        open.pending.insert(caller.fingerprint, Pending { name: clean_name(&hello.name), key, port });
        Ok(Hello { spake: kura_core::hex::encode(reply), name: self.0.device.key.name().to_owned(), port: None })
    }

    fn confirm(&self, caller: &Caller, confirm: &Confirm) -> ApiResult<Confirm> {
        let mut window = self.lock();
        let Some(open) = window.as_mut() else { return Err(no_window()) };
        if crate::clock::now() >= open.closes {
            *window = None;
            return Err(no_window());
        }
        let Some(pending) = open.pending.remove(&caller.fingerprint) else {
            return Err(refused("bad_pairing", "pair again from the start"));
        };
        let seen =
            transcript(self.0.device.key.fingerprint(), caller.fingerprint, self.0.device.key.name(), &pending.name);
        if !proves(&pending.key, Side::Client, &seen, &confirm.proof) {
            open.tries_left -= 1;
            if open.tries_left == 0 {
                *window = None;
                return Err(refused("wrong_code", "the code didn't match, and that was the last try: start over"));
            }
            return Err(refused("wrong_code", "the code didn't match"));
        }
        *window = None;
        let device = PairedDevice {
            fingerprint: caller.fingerprint,
            name: pending.name,
            paired_at: Timestamp::now(),
            address: Some(SocketAddr::new(caller.address.ip(), pending.port.unwrap_or(SYNC_PORT)).to_string()),
        };
        device::pair_by_code(&self.0.device.paired, &self.0.device.blocked, device)?;
        Ok(Confirm { proof: proof(&pending.key, Side::Server, &seen) })
    }
}

fn no_window() -> ApiError {
    refused("no_pairing_window", "this device isn't waiting to pair; run `kura sync pair` on it")
}

fn refused(code: &'static str, message: &str) -> ApiError {
    ApiError::request(StatusCode::FORBIDDEN, code, message)
}

#[derive(Debug, Serialize, Deserialize)]
pub struct OpenedWindow {
    pub code: String,
    pub seconds: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link: Option<String>,
}

impl Pairing {
    pub(crate) fn open_window(&self, reachable_at: Option<SocketAddr>) -> OpenedWindow {
        let code = self.open();
        OpenedWindow {
            code: code.to_string(),
            seconds: WINDOW.as_secs(),
            link: reachable_at.map(|address| pair_link(address, code)),
        }
    }
}

fn pair_link(address: SocketAddr, code: Code) -> String {
    format!("kura://pair?address={address}&code={:06}", code.0)
}

pub(crate) fn router<S: Clone + Send + Sync + 'static>(pairing: Pairing) -> Router<S> {
    Router::new().route("/pair/hello", post(hello)).route("/pair/confirm", post(confirm)).with_state(pairing)
}

async fn hello(
    State(pairing): State<Pairing>,
    Extension(caller): Extension<Caller>,
    Json(body): Json<Hello>,
) -> ApiResult<Json<Hello>> {
    Ok(Json(pairing.hello(&caller, &body)?))
}

async fn confirm(
    State(pairing): State<Pairing>,
    Extension(caller): Extension<Caller>,
    Json(body): Json<Confirm>,
) -> ApiResult<Json<Confirm>> {
    Ok(Json(blocking(move || pairing.confirm(&caller, &body)).await?))
}

pub async fn open_window(dir: &Path) -> Result<OpenedWindow> {
    let window = control::ask(dir, reqwest::Method::POST, "/sync/pairing").await?;
    window.ok_or_else(|| {
        Error::Sync(
            "couldn't reach this device's sync server: is `kura serve --sync` running on this device? \
             (error sending request for url (http://kura/sync/pairing))"
                .into(),
        )
    })
}

pub async fn pair_with(address: &str, device: &Device, code: Code, port: Option<u16>) -> Result<PairedDevice> {
    pair_pinned(address, device, code, port, Pin::FirstSeen).await
}

pub async fn pair_again<Nearby: Future<Output = Result<Option<SocketAddr>>> + Send>(
    them: &PairedDevice,
    device: &Device,
    code: Code,
    port: Option<u16>,
    find: impl FnOnce(Fingerprint) -> Nearby,
) -> Result<PairedDevice> {
    let kept_error = match &them.address {
        Some(address) => match pair_pinned(address, device, code, port, Pin::Exactly(them.fingerprint)).await {
            Err(e) if e.is_unreachable() => e,
            paired => return paired,
        },
        None => Error::Sync(format!("{} has no address kept and wasn't found nearby", them.name)),
    };
    match find(them.fingerprint).await {
        Ok(Some(found)) if Some(found.to_string()) != them.address => {
            pair_pinned(&found.to_string(), device, code, port, Pin::Exactly(them.fingerprint)).await
        }
        _ => Err(kept_error),
    }
}

async fn pair_pinned(address: &str, device: &Device, code: Code, port: Option<u16>, pin: Pin) -> Result<PairedDevice> {
    let server = HttpPeer::build(address, device, pin, Bind::Any)?;
    let (spake, message) =
        Spake2::<Ed25519Group>::start_b(&code.password(), &Identity::new(SERVER_ID), &Identity::new(CLIENT_ID));
    let garbled = || Error::Sync("the other device's reply is garbled".into());
    let reply: Hello = server
        .post("pair/hello", &Hello { spake: kura_core::hex::encode(message), name: device.key.name().to_owned(), port })
        .await?;
    let message = kura_core::hex::decode(&reply.spake).map_err(|_| garbled())?;
    let key = spake.finish(&message).map_err(|_| garbled())?;
    let them = server.last_accepted_fingerprint().expect("a reply means TLS showed a certificate");
    let name = clean_name(&reply.name);
    let seen = transcript(them, device.key.fingerprint(), &name, device.key.name());
    let answer: Confirm = server.post("pair/confirm", &Confirm { proof: proof(&key, Side::Client, &seen) }).await?;
    if !proves(&key, Side::Server, &seen, &answer.proof) {
        return Err(Error::Refused {
            message: "the other device didn't prove it knew the code, so it may not be the device you meant; \
                      nothing was saved here"
                .to_owned(),
        });
    }
    let found =
        PairedDevice { fingerprint: them, name, paired_at: Timestamp::now(), address: Some(address.to_owned()) };
    let (paired, blocked, saved) = (device.paired.clone(), device.blocked.clone(), found.clone());
    blocking(move || device::pair_by_code(&paired, &blocked, saved)).await?;
    Ok(found)
}

#[derive(Debug, Clone)]
pub struct Found {
    pub name: String,
    pub fingerprint: Fingerprint,
    pub node: NodeId,
    pub address: String,
}

/// How a pairing without a code went.
#[derive(Debug, Clone)]
pub enum TailnetPairing {
    Paired(Found),
    /// Tailscale can't vouch for the device (it is off, not one of yours, or has no route), so
    /// the other device has to show a code.
    NeedsCode,
}

pub async fn pair_over_tailnet(address: &str, device: &Device, link: &Link, port: u16) -> Result<TailnetPairing> {
    let (host, named_port) = host_and_port(address)?;
    over_tailnet(&host, named_port.unwrap_or(port), device, link, Pin::FirstSeen).await
}

pub(crate) async fn pair_again_over_tailnet(
    seen: &Seen,
    fingerprint: Fingerprint,
    device: &Device,
    link: &Link,
    port: u16,
) -> Result<TailnetPairing> {
    let (host, named_port) = host_and_port(&seen.address)?;
    over_tailnet(&host, named_port.unwrap_or(port), device, link, Pin::Exactly(fingerprint)).await
}

async fn over_tailnet(host: &str, port: u16, device: &Device, link: &Link, pin: Pin) -> Result<TailnetPairing> {
    if !link.enabled_off_thread().await {
        return Ok(TailnetPairing::NeedsCode);
    }
    let Tailnet::Running { me, peers, .. } = link.status().await else { return Ok(TailnetPairing::NeedsCode) };
    let Some((node, Route { remote, local })) = tailnet::own_device(&me, &peers, host, port) else {
        return Ok(TailnetPairing::NeedsCode);
    };

    let (blocked, id) = (device.blocked.clone(), node.id.clone());
    blocking(move || blocked.lift_node(&id)).await?;
    let remote = remote.to_string();
    let peer = HttpPeer::build(&remote, device, pin, Bind::Tailnet(local))?;
    kura_core::Peer::hello(&peer).await?;
    let fingerprint = peer.last_accepted_fingerprint().expect("a reply means TLS showed a certificate");
    let blocked = device.blocked.clone();
    blocking(move || blocked.lift_certificate(fingerprint)).await?;
    Ok(TailnetPairing::Paired(Found { name: node.name.clone(), fingerprint, node: node.id.clone(), address: remote }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok<T>(result: ApiResult<T>) -> T {
        result.unwrap_or_else(|_| panic!("the pairing step was refused"))
    }

    #[test]
    fn the_link_carries_the_address_and_the_code_with_its_leading_zeros() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!("../../fixtures/pair-link.json")).unwrap();
        let field = |name: &str| fixture[name].as_str().unwrap().to_owned();
        let link = pair_link(field("address").parse().unwrap(), field("code").parse().unwrap());
        assert_eq!(link, field("link"));
    }

    #[test]
    fn codes_read_back_and_the_two_proofs_differ() {
        let code = Code::random();
        assert_eq!(code.to_string().parse::<Code>().unwrap(), code);
        assert!("48291".parse::<Code>().is_err() && "48291x".parse::<Code>().is_err());

        let fp = |n: u8| format!("{n:02x}").repeat(32).parse::<Fingerprint>().unwrap();
        let seen = transcript(fp(1), fp(2), "mac", "arsene");
        let key = [7; 32];
        let client = proof(&key, Side::Client, &seen);
        assert!(proves(&key, Side::Client, &seen, &client));
        assert!(!proves(&key, Side::Server, &seen, &client));
        assert!(!proves(&key, Side::Client, &transcript(fp(3), fp(2), "mac", "arsene"), &client));
    }

    #[test]
    fn another_devices_confirm_leaves_a_pairing_alone() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Arc::new(Device::open(tmp.path()).unwrap());
        let pairing = Pairing::new(server.clone());
        let code = pairing.open();
        let caller = |n: u8| Caller {
            fingerprint: format!("{n:02x}").repeat(32).parse().unwrap(),
            address: "10.0.0.2:5000".parse().unwrap(),
            claim: None,
        };
        let (real, other) = (caller(1), caller(2));

        let (spake, message) =
            Spake2::<Ed25519Group>::start_b(&code.password(), &Identity::new(SERVER_ID), &Identity::new(CLIENT_ID));
        let reply =
            ok(pairing
                .hello(&real, &Hello { spake: kura_core::hex::encode(message), name: "arsene".into(), port: None }));
        assert!(pairing.confirm(&other, &Confirm { proof: "00".into() }).is_err());
        let (_, junk) =
            Spake2::<Ed25519Group>::start_b(&Password::new("0"), &Identity::new(SERVER_ID), &Identity::new(CLIENT_ID));
        ok(pairing.hello(&other, &Hello { spake: kura_core::hex::encode(junk), name: "x".into(), port: None }));

        let key = spake.finish(&kura_core::hex::decode(reply.spake).unwrap()).unwrap();
        let seen = transcript(server.key.fingerprint(), real.fingerprint, server.key.name(), "arsene");
        ok(pairing.confirm(&real, &Confirm { proof: proof(&key, Side::Client, &seen) }));
        let saved = server.paired.find("arsene").unwrap().unwrap();
        assert_eq!(saved.address.as_deref(), Some("10.0.0.2:7879"));
    }
}
