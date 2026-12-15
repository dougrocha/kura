use std::{
    collections::HashMap,
    error::Error as _,
    net::IpAddr,
    sync::{Arc, Mutex},
    time::Duration,
};

use futures::StreamExt;
use kura_core::{
    Error, Hello, ImageHash, InvalidInput, Peer, PullReply, PullRequest, Result, SnapshotCursor, Source, VersionVector,
};
use reqwest::{Client, StatusCode, Url, redirect::Policy};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use crate::{
    device::{Device, Fingerprint},
    tls::{self, PinRefused},
    wire::ErrorBody,
};

pub const SYNC_PORT: u16 = 7879;

const MAX_REPLY: usize = 64 * 1024 * 1024;
const MAX_SHOWN_ERROR: usize = 1000;
const POKE_TIMEOUT: Duration = Duration::from_secs(3);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Bind {
    Any,
    Tailnet(IpAddr),
}

pub struct HttpPeer {
    base: Url,
    client: Client,
    last_accepted: Arc<Mutex<Option<Fingerprint>>>,
    tailscale_name: Mutex<Option<String>>,
}

/// What `GET /sync/hello` carries: the sync hello kura-core defines, plus the sender's own full
/// Tailscale name, which only the server knows.
#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct Greeting {
    #[serde(flatten)]
    pub(crate) hello: Hello,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) tailscale_name: Option<String>,
}

#[derive(Default)]
pub(crate) struct Peers(Mutex<HashMap<PeerKey, Arc<HttpPeer>>>);

type PeerKey = (Option<Fingerprint>, String);

impl Peers {
    pub(crate) fn get(
        &self,
        whom: Option<Fingerprint>,
        address: &str,
        build: impl FnOnce() -> Result<HttpPeer>,
    ) -> Result<Arc<HttpPeer>> {
        let mut peers = self.0.lock().expect("no panics while held");
        if let Some(peer) = peers.get(&(whom, address.to_owned())) {
            return Ok(peer.clone());
        }
        let peer = Arc::new(build()?);
        peers.retain(|(kept, _), _| whom.is_none() || *kept != whom);
        peers.insert((whom, address.to_owned()), peer.clone());
        Ok(peer)
    }

    pub(crate) fn forget(&self, whom: Option<Fingerprint>, address: &str) {
        self.0.lock().expect("no panics while held").remove(&(whom, address.to_owned()));
    }
}

impl HttpPeer {
    pub fn connect(address: &str, device: &Device) -> Result<Self> {
        Self::build(address, device, tls::Pin::Paired(device.paired.clone()), Bind::Any)
    }

    pub fn connect_pinned(address: &str, device: &Device, fingerprint: Fingerprint) -> Result<Self> {
        Self::build(address, device, tls::Pin::Exactly(fingerprint), Bind::Any)
    }

    pub(crate) fn build(address: &str, device: &Device, pin: tls::Pin, bind: Bind) -> Result<Self> {
        let base = sync_url(address)?;
        let last_accepted = Arc::new(Mutex::new(None));
        let client = Client::builder()
            .tls_backend_preconfigured(tls::client_config(&device.key, pin, last_accepted.clone())?)
            .local_address(match bind {
                Bind::Any => None,
                Bind::Tailnet(ip) => Some(ip),
            })
            .no_proxy()
            .connect_timeout(Duration::from_secs(5))
            .read_timeout(Duration::from_secs(30))
            .redirect(Policy::none())
            .build()
            .map_err(|e| failed(&e))?;
        Ok(Self { base, client, last_accepted, tailscale_name: Mutex::new(None) })
    }

    /// The device the last accepted TLS handshake showed, once a request got that far.
    pub fn last_accepted_fingerprint(&self) -> Option<Fingerprint> {
        *self.last_accepted.lock().expect("no panics while held")
    }

    /// The full Tailscale name the peer gave in its last hello.
    pub(crate) fn tailscale_name(&self) -> Option<String> {
        self.tailscale_name.lock().expect("no panics while held").clone()
    }

    pub(crate) async fn post<B: Serialize, T: DeserializeOwned>(&self, path: &str, body: &B) -> Result<T> {
        self.json(self.client.post(self.url(path)?).json(body)).await
    }

    pub(crate) async fn poke(&self) -> Result<()> {
        let request = self.client.post(self.url("sync/poke")?).timeout(POKE_TIMEOUT);
        self.send(request).await.map(drop)
    }

    fn address(&self) -> String {
        format!(
            "{}:{}",
            self.base.host_str().unwrap_or_default(),
            self.base.port_or_known_default().unwrap_or(SYNC_PORT)
        )
    }

    fn url(&self, path: &str) -> Result<Url> {
        self.base.join(path).map_err(|e| Error::Sync(e.to_string()))
    }

    async fn send(&self, request: reqwest::RequestBuilder) -> Result<reqwest::Response> {
        request.send().await.map_err(|e| {
            let address = self.address();
            match PinRefused::behind(&e) {
                Some(refused @ PinRefused::NotPaired) => {
                    Error::Sync(format!("{address}: {refused}; pair the two devices first"))
                }
                Some(refused @ PinRefused::NotThatDevice) => {
                    Error::Unreachable(format!("{address}: {refused}; its address may have changed"))
                }
                Some(refused @ PinRefused::Removed) => {
                    Error::Sync(format!("{address}: {refused}; sync it again to bring it back"))
                }
                Some(refused @ PinRefused::Swapped) => {
                    Error::Sync(format!("{address}: {refused}; nothing was saved, try again"))
                }
                None if e.is_connect() => Error::Unreachable(format!(
                    "couldn't reach {address}: is `kura serve --sync` running there? ({})",
                    cause(&e)
                )),
                None => failed(&e),
            }
        })
    }

    async fn json<T: DeserializeOwned>(&self, request: reqwest::RequestBuilder) -> Result<T> {
        let response = self.send(request).await?;
        let status = response.status();
        let body = read_capped(response).await?;
        self.read_reply(status, &body)
    }

    fn read_reply<T: DeserializeOwned>(&self, status: StatusCode, body: &[u8]) -> Result<T> {
        if status == StatusCode::NOT_FOUND {
            return Err(Error::Sync(format!(
                "{} doesn't speak sync: is it an older Kura, or not Kura?",
                self.address()
            )));
        }
        if !status.is_success() {
            let error = serde_json::from_slice::<ErrorBody>(body).ok();
            let message =
                error.as_ref().map_or_else(|| String::from_utf8_lossy(body).into_owned(), |e| e.message.clone());
            let message = printable(&message);
            if status == StatusCode::FORBIDDEN && !message.is_empty() {
                return Err(Error::Refused { message });
            }
            if error.as_ref().is_some_and(|e| e.code == "history_diverged") {
                let why = message.strip_prefix("sync failed: ").unwrap_or(&message);
                return Err(Error::HistoryDiverged(format!("the peer refused: {why}")));
            }
            return Err(Error::Sync(match (error.as_ref().map(|e| e.code.as_str()), message.as_str()) {
                (Some("sync_failed"), _) => {
                    format!("the peer refused: {}", message.strip_prefix("sync failed: ").unwrap_or(&message))
                }
                (_, "") if status.is_redirection() => {
                    format!("the peer answered {status}, a redirect: check the URL, Kura doesn't follow redirects")
                }
                (_, "") => format!("the peer answered {status} with no explanation"),
                _ => format!("the peer answered {status}: {message}"),
            }));
        }
        serde_json::from_slice(body).map_err(|e| {
            Error::Sync(format!("{} answered with something that isn't Kura's sync data: {e}", self.address()))
        })
    }
}

fn sync_url(address: &str) -> Result<Url> {
    let ParsedAddress { mut url, named_port } = parse_address(address)?;
    if named_port.is_none() {
        url.set_port(Some(SYNC_PORT)).map_err(|()| not_an_address(address))?;
    }
    Ok(url)
}

fn not_an_address(address: &str) -> Error {
    Error::Invalid(InvalidInput {
        field: "address",
        reason: format!("'{address}' is not a device address, such as 192.168.0.59"),
    })
}

struct ParsedAddress {
    url: Url,
    named_port: Option<u16>,
}

fn parse_address(address: &str) -> Result<ParsedAddress> {
    if address.contains('/') {
        return Err(not_an_address(address));
    }
    let base = Url::parse(&format!("https://{address}/")).map_err(|_| not_an_address(address))?;
    if base.host().is_none() || base.path() != "/" {
        return Err(not_an_address(address));
    }
    // `Url` drops a default port, so `:443` reads as no port: look at the input.
    let named_port = base.port().or_else(|| address.ends_with(":443").then_some(443));
    Ok(ParsedAddress { url: base, named_port })
}

pub(crate) fn host_and_port(address: &str) -> Result<(String, Option<u16>)> {
    let ParsedAddress { url, named_port } = parse_address(address)?;
    Ok((url.host_str().unwrap_or_default().to_owned(), named_port))
}

async fn read_capped(response: reqwest::Response) -> Result<Vec<u8>> {
    let mut body = Vec::new();
    let mut chunks = response.bytes_stream();
    while let Some(chunk) = chunks.next().await {
        let chunk = chunk.map_err(|e| failed(&e))?;
        if body.len() + chunk.len() > MAX_REPLY {
            return Err(Error::Sync(format!("the peer's reply is larger than {} MiB", MAX_REPLY >> 20)));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

fn printable(text: &str) -> String {
    let words: Vec<&str> =
        text.split(|c: char| c.is_control() || c.is_whitespace()).filter(|w| !w.is_empty()).collect();
    let joined = words.join(" ");
    match joined.char_indices().nth(MAX_SHOWN_ERROR) {
        Some((cut, _)) => format!("{}…", &joined[..cut]),
        None => joined,
    }
}

fn cause(err: &reqwest::Error) -> String {
    let mut source = err.source();
    let mut last = err.to_string();
    while let Some(s) = source {
        last = s.to_string();
        source = s.source();
    }
    last
}

fn failed(err: &reqwest::Error) -> Error {
    Error::Sync(format!("{err}: {}", cause(err)))
}

impl Peer for HttpPeer {
    async fn hello(&self) -> Result<Hello> {
        let Greeting { hello, tailscale_name } = self.json(self.client.get(self.url("sync/hello")?)).await?;
        *self.tailscale_name.lock().expect("no panics while held") = tailscale_name;
        Ok(hello)
    }

    async fn pull(&self, have: &VersionVector, limit: usize, cursor: Option<&SnapshotCursor>) -> Result<PullReply> {
        let body = PullRequest { have: have.clone(), limit: Some(limit), snapshot_after: cursor.cloned() };
        self.json(self.client.post(self.url("sync/pull")?).json(&body)).await
    }

    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        let response = self.send(self.client.get(self.url(&format!("sync/files/{hash}"))?)).await?;
        match response.status() {
            StatusCode::NOT_FOUND => Ok(None),
            status if status.is_success() => Ok(Some(Source::stream(response.bytes_stream(), None))),
            status => Err(Error::Sync(format!("the peer answered {status} for {hash}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_address_with_an_ipv6_zone_is_refused_so_discovery_passes_link_local_addresses_over() {
        assert!(sync_url("[fe80::1%en0]:7879").is_err());
        assert!(sync_url("[fe80::1%254]:7879").is_err());
        assert_eq!(sync_url("[2001:db8::7]:7879").unwrap().as_str(), "https://[2001:db8::7]:7879/");
    }

    fn reply_of(len: usize) -> reqwest::Response {
        reqwest::Response::from(axum::http::Response::new(vec![0u8; len]))
    }

    #[tokio::test]
    async fn a_peer_is_kept_until_it_fails_or_its_address_changes() {
        let tmp = tempfile::tempdir().unwrap();
        let device = Device::open(tmp.path()).unwrap();
        let fingerprint = device.key.fingerprint();
        let whom = Some(fingerprint);
        let peers = Peers::default();
        let get = |address: &str| peers.get(whom, address, || HttpPeer::connect_pinned(address, &device, fingerprint));

        let first = get("127.0.0.1:7879").unwrap();
        assert!(Arc::ptr_eq(&first, &get("127.0.0.1:7879").unwrap()), "built again");
        assert!(!Arc::ptr_eq(&first, &get("127.0.0.1:7880").unwrap()), "kept at the old address");

        peers.forget(whom, "127.0.0.1:7880");
        let rebuilt = get("127.0.0.1:7880").unwrap();
        assert!(!Arc::ptr_eq(&first, &rebuilt));
        assert_eq!(peers.0.lock().unwrap().len(), 1, "the old address is dropped");
    }

    #[tokio::test]
    async fn a_reply_over_the_cap_is_refused_and_a_small_one_is_read() {
        assert_eq!(read_capped(reply_of(1024)).await.unwrap().len(), 1024);
        let err = read_capped(reply_of(MAX_REPLY + 1)).await.unwrap_err();
        assert!(err.to_string().contains("larger than 64 MiB"), "{err}");
    }
}
