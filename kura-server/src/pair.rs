//! Pairing two devices with a 6-digit code.
//!
//! Device S runs `kura sync pair` and shows a code. On device C you type it.
//! C connects to S's sync port over TLS, where each side sees the other's
//! certificate but trusts neither yet. Then:
//!
//! 1. `POST /pair/hello`: C sends its SPAKE2 message and name; S answers with
//!    its own. Each side turns the code and the other's message into a key. The
//!    keys match only if both used the same code, and someone watching can't
//!    test codes against what they saw.
//! 2. `POST /pair/confirm`: C sends a proof: an HMAC, under that key, of both
//!    fingerprints and both names as C saw them on its TLS connection. S checks
//!    it against what it saw on its own, saves C, and answers with its proof.
//!    C checks that and saves S. A wrong proof costs one try.
//!
//! The two proofs carry different labels, so neither side can send the other's
//! proof back as its own. They name the certificates each side saw, so a device
//! that passes messages between C and S, with its own certificate on each side,
//! fails S's check. Each window has one code, lasts two minutes and allows
//! three tries; up to eight devices can be partway through at once, and one
//! device's exchange never touches another's.
//!
//! The window is opened over a Unix socket in the device folder (`kura sync
//! pair` on S), which only this user can reach and no web page can.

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
    HttpPeer, SYNC_PORT,
    device::{self, BlockedDevices, Device, Fingerprint, PairedDevice, PairedDevices, clean_name},
    error::{ApiError, ApiResult, blocking},
    peer::host_and_port,
    tailnet::{self, Link, NodeId, Tailnet},
    tls::{Caller, Pin},
};

const WINDOW: Duration = Duration::from_secs(120);
const TRIES: u8 = 3;
const MAX_PENDING: usize = 8;
const SERVER_ID: &[u8] = b"kura pair server";
const CLIENT_ID: &[u8] = b"kura pair client";

/// A pairing code: six digits, shown as `482 913`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Code(u32);

impl Code {
    fn random() -> Self {
        // 4,294,000,000 is the largest multiple of a million below 2^32, so
        // rejecting draws above it keeps every code equally likely.
        loop {
            let mut bytes = [0; 4];
            aws_lc_rs::rand::fill(&mut bytes).expect("the system's random source works");
            let n = u32::from_be_bytes(bytes);
            if n < 4_294_000_000 {
                return Self(n % 1_000_000);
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

/// Which side a proof comes from. Each signs with its own label.
#[derive(Clone, Copy)]
enum Side {
    Server,
    Client,
}

/// What both sides prove they agree on: the two certificates and the two names.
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
    hex::encode(hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), &signed(side, transcript)))
}

/// Whether `given` is the proof `side` should have sent, compared in constant time.
fn proves(key: &[u8], side: Side, transcript: &[u8], given: &str) -> bool {
    let Ok(given) = hex::decode(given) else { return false };
    hmac::verify(&hmac::Key::new(hmac::HMAC_SHA256, key), &signed(side, transcript), &given).is_ok()
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Hello {
    spake: String,
    name: String,
    /// The port the device that types the code listens for sync on, so the
    /// device that showed it records where to reach it. Left out by older
    /// builds, and in replies.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    port: Option<u16>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Confirm {
    proof: String,
}

/// The pairing window on the device that shows the code. Cloning shares it.
#[derive(Clone)]
pub(crate) struct Pairing(Arc<Inner>);

struct Inner {
    me: Fingerprint,
    name: String,
    paired: PairedDevices,
    blocked: BlockedDevices,
    window: Mutex<Option<Window>>,
}

struct Window {
    code: Code,
    closes: Instant,
    tries_left: u8,
    /// Each device's exchange between its hello and its confirm.
    pending: HashMap<Fingerprint, Pending>,
}

struct Pending {
    name: String,
    key: Vec<u8>,
    port: Option<u16>,
}

impl Pairing {
    pub(crate) fn new(device: &Device) -> Self {
        Self(Arc::new(Inner {
            me: device.key.fingerprint(),
            name: device.key.name().to_owned(),
            paired: device.paired.clone(),
            blocked: device.blocked.clone(),
            window: Mutex::new(None),
        }))
    }

    /// Opens a window with a fresh code, closing any earlier one.
    fn open(&self) -> Code {
        let code = Code::random();
        *self.lock() =
            Some(Window { code, closes: Instant::now() + WINDOW, tries_left: TRIES, pending: HashMap::new() });
        code
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Option<Window>> {
        self.0.window.lock().expect("no panics while held")
    }

    /// Answers a hello. It needs an open window with tries left, but costs none:
    /// a try is spent when a proof turns out wrong.
    fn hello(&self, caller: &Caller, hello: &Hello) -> ApiResult<Hello> {
        let mut window = self.lock();
        let open = window.as_mut().filter(|w| w.tries_left > 0 && Instant::now() < w.closes);
        let Some(open) = open else {
            *window = None;
            return Err(no_window());
        };
        if open.pending.len() >= MAX_PENDING && !open.pending.contains_key(&caller.fingerprint) {
            return Err(refused("too_many_pairings", "too many devices are pairing at once"));
        }
        let message = hex::decode(&hello.spake).unwrap_or_default();
        let (spake, reply) = Spake2::<Ed25519Group>::start_a(
            &open.code.password(),
            &Identity::new(SERVER_ID),
            &Identity::new(CLIENT_ID),
        );
        let key = spake.finish(&message).map_err(|_| refused("bad_pairing", "that isn't a pairing message"))?;
        let port = hello.port.filter(|&p| p != 0);
        open.pending.insert(caller.fingerprint, Pending { name: clean_name(&hello.name), key, port });
        Ok(Hello { spake: hex::encode(reply), name: self.0.name.clone(), port: None })
    }

    fn confirm(&self, caller: &Caller, confirm: &Confirm) -> ApiResult<Confirm> {
        let mut window = self.lock();
        let Some(open) = window.as_mut() else { return Err(no_window()) };
        if Instant::now() >= open.closes {
            *window = None;
            return Err(no_window());
        }
        // A device with no exchange of its own changes nothing for the others.
        let Some(pending) = open.pending.remove(&caller.fingerprint) else {
            return Err(refused("bad_pairing", "pair again from the start"));
        };
        let seen = transcript(self.0.me, caller.fingerprint, &self.0.name, &pending.name);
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
        // A code is the user's say-so: it brings back a device that was removed.
        self.0.blocked.lift_certificate(caller.fingerprint)?;
        self.0.paired.add(device)?;
        Ok(Confirm { proof: proof(&pending.key, Side::Server, &seen) })
    }
}

fn no_window() -> ApiError {
    refused("no_pairing_window", "this device isn't waiting to pair; run `kura sync pair` on it")
}

fn refused(code: &'static str, message: &str) -> ApiError {
    ApiError::request(StatusCode::FORBIDDEN, code, message)
}

/// What `POST /sync/pairing` answers.
#[derive(Debug, Serialize, Deserialize)]
pub struct OpenedWindow {
    /// As shown: `482 913`.
    pub code: String,
    pub seconds: u64,
}

impl Pairing {
    /// Opens a window, as `POST /sync/pairing` does, and says what to type.
    pub(crate) fn open_window(&self) -> OpenedWindow {
        OpenedWindow { code: self.open().to_string(), seconds: WINDOW.as_secs() }
    }
}

/// `/pair/hello` and `/pair/confirm`, open to devices that aren't paired yet.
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
    // Saving the new device writes a file, so it runs off the async threads.
    Ok(Json(blocking(move || pairing.confirm(&caller, &body)).await?))
}

/// Asks the `kura serve --sync` using the device folder `dir` to open a pairing
/// window, over the Unix socket it keeps there.
pub async fn open_window(dir: &Path) -> Result<OpenedWindow> {
    let not_running = |why: &dyn fmt::Display| {
        Error::Sync(format!(
            "couldn't reach this device's sync server: is `kura serve --sync` running on this device? ({why})"
        ))
    };
    let client = reqwest::Client::builder()
        .unix_socket(device::socket_path(dir))
        .no_proxy()
        .build()
        .map_err(|e| not_running(&e))?;
    let response = client.post("http://kura/sync/pairing").send().await.map_err(|e| not_running(&e))?;
    match response.status() {
        status if status.is_success() => response.json().await.map_err(|e| not_running(&e)),
        status => Err(Error::Sync(format!(
            "this device's sync server answered {status}: {}",
            response.text().await.unwrap_or_default()
        ))),
    }
}

/// Pairs this device with the one at `address`, which shows `code`, and saves it.
/// `port` is where this device listens for sync, when it does, so the other
/// side can reach it there.
pub async fn pair_with(address: &str, device: &Device, code: Code, port: Option<u16>) -> Result<PairedDevice> {
    let server = HttpPeer::with_pin(address, device, Pin::FirstSeen)?;
    let (spake, message) =
        Spake2::<Ed25519Group>::start_b(&code.password(), &Identity::new(SERVER_ID), &Identity::new(CLIENT_ID));
    let garbled = || Error::Sync("the other device's reply is garbled".into());
    let reply: Hello =
        server.post("pair/hello", &Hello { spake: hex::encode(message), name: device.key.name().to_owned(), port }).await?;
    let message = hex::decode(&reply.spake).map_err(|_| garbled())?;
    let key = spake.finish(&message).map_err(|_| garbled())?;
    let them = server.fingerprint().expect("a reply means TLS showed a certificate");
    let name = clean_name(&reply.name);
    let seen = transcript(them, device.key.fingerprint(), &name, device.key.name());
    let answer: Confirm = server.post("pair/confirm", &Confirm { proof: proof(&key, Side::Client, &seen) }).await?;
    if !proves(&key, Side::Server, &seen, &answer.proof) {
        return Err(Error::Refused {
            status: StatusCode::FORBIDDEN.as_u16(),
            code: "bad_proof".to_owned(),
            message: "the other device didn't prove it knew the code, so it may not be the device you meant; \
                      nothing was saved here"
                .to_owned(),
        });
    }
    let found =
        PairedDevice { fingerprint: them, name, paired_at: Timestamp::now(), address: Some(address.to_owned()) };
    let (paired, blocked, saved) = (device.paired.clone(), device.blocked.clone(), found.clone());
    blocking(move || {
        blocked.lift_certificate(saved.fingerprint)?;
        paired.add(saved)
    })
    .await?;
    Ok(found)
}

/// A device of the user's that [`pair_over_tailnet`] found.
#[derive(Debug, Clone)]
pub struct Found {
    pub name: String,
    pub fingerprint: Fingerprint,
    pub node: NodeId,
    /// Where it answered, such as `100.103.130.84:7879`.
    pub address: String,
}

/// Brings in the device `address` names with no code, when Tailscale says it
/// is another of this user's devices: it is taken off the block list if it was
/// removed, and then asked for its identity to make sure it answers. `Ok(None)`
/// means it isn't one of them (or Tailscale is off), so it needs a code.
/// `port` is the one to dial when the address names none.
pub async fn pair_over_tailnet(address: &str, device: &Device, link: &Link, port: u16) -> Result<Option<Found>> {
    let (host, named_port) = host_and_port(address)?;
    if !link.enabled() {
        return Ok(None);
    }
    let Tailnet::Running { me, peers, .. } = link.status().await else { return Ok(None) };
    let Some(node) = tailnet::find_peer(&peers, &host).filter(|n| tailnet::is_mine(&me, n)) else { return Ok(None) };
    let Some((remote, local)) = tailnet::route(&me, node, named_port.unwrap_or(port)) else { return Ok(None) };

    let (blocked, id) = (device.blocked.clone(), node.id.clone());
    blocking(move || blocked.lift_node(&id)).await?;
    let remote = remote.to_string();
    let peer = HttpPeer::with_pin_from(&remote, device, Pin::FirstSeen, local)?;
    kura_core::Peer::hello(&peer).await?;
    let fingerprint = peer.fingerprint().expect("a reply means TLS showed a certificate");
    // It may be a reinstall that was removed under its old certificate too.
    let blocked = device.blocked.clone();
    blocking(move || blocked.lift_certificate(fingerprint)).await?;
    Ok(Some(Found { name: node.name.clone(), fingerprint, node: node.id.clone(), address: remote }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok<T>(result: ApiResult<T>) -> T {
        result.unwrap_or_else(|_| panic!("the pairing step was refused"))
    }

    #[test]
    fn codes_read_back_and_the_two_proofs_differ() {
        let code = Code::random();
        assert_eq!(code.to_string().parse::<Code>().unwrap(), code);
        assert_eq!("482913".parse::<Code>().unwrap().to_string(), "482 913");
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
        let server = Device::open(tmp.path()).unwrap();
        let pairing = Pairing::new(&server);
        let code = pairing.open();
        let caller = |n: u8| Caller {
            fingerprint: format!("{n:02x}").repeat(32).parse().unwrap(),
            address: "10.0.0.2:5000".parse().unwrap(),
            node: None,
        };
        let (real, other) = (caller(1), caller(2));

        let (spake, message) =
            Spake2::<Ed25519Group>::start_b(&code.password(), &Identity::new(SERVER_ID), &Identity::new(CLIENT_ID));
        let reply = ok(pairing.hello(&real, &Hello { spake: hex::encode(message), name: "arsene".into(), port: None }));
        // The other device never said hello, so its confirm changes nothing, and neither
        // does a hello from it that it never finishes.
        assert!(pairing.confirm(&other, &Confirm { proof: "00".into() }).is_err());
        let (_, junk) =
            Spake2::<Ed25519Group>::start_b(&Password::new("0"), &Identity::new(SERVER_ID), &Identity::new(CLIENT_ID));
        ok(pairing.hello(&other, &Hello { spake: hex::encode(junk), name: "x".into(), port: None }));

        let key = spake.finish(&hex::decode(reply.spake).unwrap()).unwrap();
        let seen = transcript(server.key.fingerprint(), real.fingerprint, server.key.name(), "arsene");
        ok(pairing.confirm(&real, &Confirm { proof: proof(&key, Side::Client, &seen) }));
        let saved = server.paired.find("arsene").unwrap().unwrap();
        assert_eq!(saved.address.as_deref(), Some("10.0.0.2:7879"));
    }
}
