use std::{error::Error as _, time::Duration};

use futures::StreamExt;
use kura_core::{Error, Hello, ImageHash, Peer, PullReply, PullRequest, Result, Source, VersionVector};
use reqwest::{Client, StatusCode, Url, redirect::Policy};
use serde::de::DeserializeOwned;

const MAX_REPLY: usize = 64 * 1024 * 1024;
const MAX_SHOWN_ERROR: usize = 1000;

pub struct HttpPeer {
    base: Url,
    client: Client,
}

impl HttpPeer {
    pub fn new(base: &str) -> Result<Self> {
        let given = base;
        let base = if base.contains("://") { base.to_owned() } else { format!("http://{base}") };
        let mut base = Url::parse(&base).map_err(|e| Error::Sync(format!("'{given}' is not a URL: {e}")))?;
        if !matches!(base.scheme(), "http" | "https") {
            return Err(Error::Sync(format!("'{given}' is not an http:// or https:// URL")));
        }
        if !base.path().ends_with('/') {
            base.set_path(&format!("{}/", base.path()));
        }
        let client = Client::builder()
            .connect_timeout(Duration::from_secs(5))
            .read_timeout(Duration::from_secs(30))
            .redirect(Policy::none())
            .build()
            .map_err(|e| failed(&e))?;
        Ok(Self { base, client })
    }

    fn url(&self, path: &str) -> Result<Url> {
        self.base.join(path).map_err(|e| Error::Sync(e.to_string()))
    }

    async fn send(&self, request: reqwest::RequestBuilder) -> Result<reqwest::Response> {
        request.send().await.map_err(|e| {
            if e.is_connect() {
                Error::Sync(format!("couldn't reach {}: is `kura serve` running there? ({})", self.base, cause(&e)))
            } else {
                failed(&e)
            }
        })
    }

    async fn json<T: DeserializeOwned>(&self, request: reqwest::RequestBuilder) -> Result<T> {
        let response = self.send(request).await?;
        let status = response.status();
        let body = read_capped(response).await?;
        if status == StatusCode::NOT_FOUND {
            return Err(Error::Sync(format!("{} doesn't speak sync: is it an older Kura, or not Kura?", self.base)));
        }
        if !status.is_success() {
            let json = serde_json::from_slice::<serde_json::Value>(&body).ok();
            let field = |name: &str| json.as_ref().and_then(|v| v.get(name)?.as_str().map(str::to_owned));
            let message = field("message").unwrap_or_else(|| String::from_utf8_lossy(&body).into_owned());
            let message = printable(&message);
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
        serde_json::from_slice(&body)
            .map_err(|e| Error::Sync(format!("{} answered with something that isn't Kura's sync data: {e}", self.base)))
    }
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
