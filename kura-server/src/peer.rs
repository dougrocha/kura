use std::{
    error::Error as _,
    net::IpAddr,
    sync::{Arc, Mutex},
    time::Duration,
};

use futures::StreamExt;
use kura_core::{Error, Hello, ImageHash, InvalidInput, Peer, PullReply, PullRequest, Result, Source, VersionVector};
use reqwest::{Client, StatusCode, Url, redirect::Policy};
use serde::{Serialize, de::DeserializeOwned};

use crate::{
    device::{Device, Fingerprint},
    tls::{self, NOT_PAIRED, NOT_THAT_DEVICE, REMOVED, SWAPPED},
};

/// The sync port `kura serve --sync` listens on when an address names none.
pub const SYNC_PORT: u16 = 7879;

const MAX_REPLY: usize = 64 * 1024 * 1024;
const MAX_SHOWN_ERROR: usize = 1000;

pub struct HttpPeer {
    base: Url,
    client: Client,
    /// The server certificate the last connection accepted.
    seen: Arc<Mutex<Option<Fingerprint>>>,
}

impl HttpPeer {
    /// Whichever paired device is at `address`, such as `192.168.0.59` or
    /// `arsene:7879`. The connection fails unless that device is in
    /// `device.paired`, and the device refuses it unless this one is in its own list.
    pub fn connect(address: &str, device: &Device) -> Result<Self> {
        Self::with_pin(address, device, tls::Pin::Paired(device.paired.clone()))
    }

    /// Like [`connect`](Self::connect), but the connection fails unless the
    /// device at `address` is the one with `fingerprint`.
    pub fn connect_pinned(address: &str, device: &Device, fingerprint: Fingerprint) -> Result<Self> {
        Self::with_pin(address, device, tls::Pin::Exactly(fingerprint))
    }

    /// Whichever device answers `address`, a Tailscale address, unless it was
    /// removed. The connection leaves from `local`, this device's own Tailscale
    /// address: if Tailscale stops, it fails, rather than reaching whoever
    /// answers that address on a local network. WireGuard fixes which node
    /// answers a tailnet address, and the device checks, on its side, that the
    /// caller is signed in as the same user.
    pub(crate) fn connect_tailnet(address: &str, device: &Device, local: IpAddr) -> Result<Self> {
        Self::build(address, device, tls::Pin::Tailnet(device.blocked.clone()), Some(local))
    }

    pub(crate) fn with_pin(address: &str, device: &Device, pin: tls::Pin) -> Result<Self> {
        Self::build(address, device, pin, None)
    }

    pub(crate) fn with_pin_from(address: &str, device: &Device, pin: tls::Pin, local: IpAddr) -> Result<Self> {
        Self::build(address, device, pin, Some(local))
    }

    fn build(address: &str, device: &Device, pin: tls::Pin, local: Option<IpAddr>) -> Result<Self> {
        let base = sync_url(address)?;
        let seen = Arc::new(Mutex::new(None));
        let client = Client::builder()
            .tls_backend_preconfigured(tls::client_config(&device.key, pin, seen.clone())?)
            .local_address(local)
            .no_proxy()
            .connect_timeout(Duration::from_secs(5))
            .read_timeout(Duration::from_secs(30))
            .redirect(Policy::none())
            .build()
            .map_err(|e| failed(&e))?;
        Ok(Self { base, client, seen })
    }

    /// The device that answered the last connection, once there has been one.
    pub fn fingerprint(&self) -> Option<Fingerprint> {
        *self.seen.lock().expect("no panics while held")
    }

    /// Posts `body` as JSON to `path` and reads the JSON reply.
    pub(crate) async fn post<B: Serialize, T: DeserializeOwned>(&self, path: &str, body: &B) -> Result<T> {
        self.json(self.client.post(self.url(path)?).json(body)).await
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
            let why = cause(&e);
            if why.contains(NOT_PAIRED) {
                Error::Sync(format!("{}: {NOT_PAIRED}; pair the two devices first", self.address()))
            } else if why.contains(NOT_THAT_DEVICE) {
                // The device we want isn't at this address any more, so look for it elsewhere.
                Error::Unreachable(format!("{}: {NOT_THAT_DEVICE}; its address may have changed", self.address()))
            } else if why.contains(REMOVED) {
                Error::Sync(format!("{}: {REMOVED}; sync it again to bring it back", self.address()))
            } else if why.contains(SWAPPED) {
                Error::Sync(format!("{}: {SWAPPED}; nothing was saved, try again", self.address()))
            } else if e.is_connect() {
                Error::Unreachable(format!(
                    "couldn't reach {}: is `kura serve --sync` running there? ({why})",
                    self.address()
                ))
            } else {
                failed(&e)
            }
        })
    }

    /// Sends `request` and reads the JSON reply.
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
            let json = serde_json::from_slice::<serde_json::Value>(body).ok();
            let field = |name: &str| json.as_ref().and_then(|v| v.get(name)?.as_str().map(str::to_owned));
            let message = field("message").unwrap_or_else(|| String::from_utf8_lossy(body).into_owned());
            let message = printable(&message);
            if status == StatusCode::FORBIDDEN && !message.is_empty() {
                let code = field("code").map_or_else(String::new, |code| printable(&code));
                return Err(Error::Refused { status: status.as_u16(), code, message });
            }
            return Err(Error::Sync(match (field("code").as_deref(), message.as_str()) {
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
    let (mut base, port_named) = parse_address(address)?;
    if !port_named {
        base.set_port(Some(SYNC_PORT)).map_err(|()| not_an_address(address))?;
    }
    Ok(base)
}

fn not_an_address(address: &str) -> Error {
    Error::Invalid(InvalidInput {
        field: "address",
        reason: format!("'{address}' is not a device address, such as 192.168.0.59"),
    })
}

/// `address` as a URL, and whether it names a port.
fn parse_address(address: &str) -> Result<(Url, bool)> {
    if address.contains('/') {
        return Err(not_an_address(address));
    }
    let base = Url::parse(&format!("https://{address}/")).map_err(|_| not_an_address(address))?;
    if base.host().is_none() || base.path() != "/" {
        return Err(not_an_address(address));
    }
    // `Url` drops a default port, so `:443` reads as no port: look at the input.
    let port_named = base.port().is_some() || address.ends_with(":443");
    Ok((base, port_named))
}

/// The host of `address` and the port it names, if it names one.
pub(crate) fn host_and_port(address: &str) -> Result<(String, Option<u16>)> {
    let (base, port_named) = parse_address(address)?;
    let host = base.host_str().unwrap_or_default().to_owned();
    Ok((host, port_named.then(|| base.port_or_known_default().unwrap_or(443))))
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

/// A peer's error text, safe to print: control characters, newlines included, become
/// spaces, runs of spaces collapse, and anything past [`MAX_SHOWN_ERROR`] is cut.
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
        self.json(self.client.get(self.url("sync/hello")?)).await
    }

    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        let body = PullRequest { have: have.clone(), limit: Some(limit) };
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
    fn the_sync_port_is_added_only_when_the_address_names_none() {
        let port = |address| sync_url(address).unwrap().port_or_known_default();
        assert_eq!(port("arsene"), Some(SYNC_PORT));
        assert_eq!(port("arsene:8000"), Some(8000));
        assert_eq!(port("arsene:443"), Some(443));
    }
}
