use std::{
    io,
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    pin::Pin,
    time::Duration,
};

use bytes::Bytes;
use futures::{Stream, TryStreamExt};
use reqwest::Url;
use tokio::io::AsyncRead;
use tokio_util::io::StreamReader;

use crate::error::{Error, FetchFailure, InvalidInput, Result};

pub struct Source {
    pub(crate) reader: Pin<Box<dyn AsyncRead + Send>>,
    pub(crate) hint: Option<String>,
    pub(crate) origin: Origin,
}

pub(crate) enum Origin {
    File(PathBuf),
    Url(String),
    Upload,
}

impl Origin {
    pub(crate) fn read_error(&self, err: io::Error) -> Error {
        match self {
            Self::File(path) => Error::ReadSource { what: format!("'{}'", path.display()), reason: err.to_string() },
            Self::Url(url) => Error::Fetch { url: url.clone(), reason: FetchFailure::Network(err.to_string()) },
            Self::Upload => Error::ReadSource { what: "the upload".into(), reason: err.to_string() },
        }
    }
}

impl Source {
    pub async fn path(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();
        let origin = Origin::File(path.clone());
        let file = tokio::fs::File::open(&path).await.map_err(|e| origin.read_error(e))?;
        Ok(Self { reader: Box::pin(file), hint: path.file_name().map(|n| n.to_string_lossy().into_owned()), origin })
    }

    pub async fn fetch(url: &HttpUrl, policy: &FetchPolicy) -> Result<Self> {
        let fail = |reason| Error::Fetch { url: url.as_str().to_owned(), reason };

        let mut client = reqwest::Client::builder();
        if !policy.allow_private {
            // Connect to the addresses that were checked. Resolving the name
            // again would let a hostile DNS server answer public for the
            // check and private for the request.
            let (host, addrs) = public_addresses(&url.0).await.map_err(fail)?;
            client = client.resolve_to_addrs(host, &addrs);
        }

        let client = client
            .timeout(policy.timeout)
            .redirect(if policy.allow_private {
                reqwest::redirect::Policy::limited(5)
            } else {
                reqwest::redirect::Policy::none()
            })
            .build()
            .map_err(|e| fail(FetchFailure::Network(e.to_string())))?;

        let response = client.get(url.0.clone()).send().await.map_err(|e| {
            fail(if e.is_timeout() { FetchFailure::Timeout } else { FetchFailure::Network(e.to_string()) })
        })?;
        if !response.status().is_success() {
            return Err(fail(FetchFailure::Status(response.status().as_u16())));
        }

        let stream = response.bytes_stream().map_err(io::Error::other);
        Ok(Self {
            reader: Box::pin(StreamReader::new(stream)),
            hint: Some(url.0.path().to_owned()),
            origin: Origin::Url(url.as_str().to_owned()),
        })
    }

    pub fn stream<S, E>(stream: S, hint: Option<String>) -> Self
    where
        S: Stream<Item = std::result::Result<Bytes, E>> + Send + 'static,
        E: Into<Box<dyn std::error::Error + Send + Sync>> + 'static,
    {
        let stream = stream.map_err(io::Error::other);
        Self { reader: Box::pin(StreamReader::new(stream)), hint, origin: Origin::Upload }
    }

    pub fn bytes(data: impl Into<Bytes>, hint: Option<String>) -> Self {
        let data: Bytes = data.into();
        Self { reader: Box::pin(io::Cursor::new(data)), hint, origin: Origin::Upload }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpUrl(Url);

impl HttpUrl {
    pub fn parse(s: &str) -> Result<Self, InvalidInput> {
        let url = Url::parse(s.trim()).map_err(|e| InvalidInput::new("url", e.to_string()))?;
        if !matches!(url.scheme(), "http" | "https") {
            return Err(InvalidInput::new("url", "must start with http:// or https://"));
        }
        if url.host().is_none() {
            return Err(InvalidInput::new("url", "must have a host"));
        }
        Ok(Self(url))
    }

    pub fn as_str(&self) -> &str {
        self.0.as_str()
    }
}

impl std::str::FromStr for HttpUrl {
    type Err = InvalidInput;

    fn from_str(s: &str) -> Result<Self, InvalidInput> {
        Self::parse(s)
    }
}

#[derive(Debug, Clone)]
pub struct FetchPolicy {
    pub timeout: Duration,
    pub allow_private: bool,
}

impl FetchPolicy {
    pub fn trusted_local_user() -> Self {
        Self { timeout: Duration::from_secs(60), allow_private: true }
    }

    pub fn public_only() -> Self {
        Self { timeout: Duration::from_secs(30), allow_private: false }
    }
}

async fn public_addresses(url: &Url) -> std::result::Result<(&str, Vec<SocketAddr>), FetchFailure> {
    let host = url.host_str().ok_or(FetchFailure::Forbidden)?;
    let port = url.port_or_known_default().unwrap_or(80);
    let bare = host.trim_start_matches('[').trim_end_matches(']');
    let addrs: Vec<_> =
        tokio::net::lookup_host((bare, port)).await.map_err(|e| FetchFailure::Network(e.to_string()))?.collect();

    if addrs.is_empty() {
        return Err(FetchFailure::Network("host has no addresses".into()));
    }
    if addrs.iter().any(|addr| !is_public(addr.ip())) {
        return Err(FetchFailure::Forbidden);
    }
    Ok((host, addrs))
}

fn is_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            let cgnat = a == 100 && (64..128).contains(&b);
            !(v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_broadcast()
                || v4.is_documentation()
                || cgnat)
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_public(IpAddr::V4(v4));
            }
            !(v6.is_loopback() || v6.is_unspecified() || v6.is_unique_local() || v6.is_unicast_link_local())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_addresses_are_not_public() {
        for ip in [
            "127.0.0.1",
            "10.1.2.3",
            "192.168.1.1",
            "100.101.102.103",
            "169.254.1.1",
            "::1",
            "fd7a:115c:a1e0::1",
            "::ffff:127.0.0.1",
        ] {
            assert!(!is_public(ip.parse().unwrap()), "{ip}");
        }
        for ip in ["1.1.1.1", "2606:4700:4700::1111"] {
            assert!(is_public(ip.parse().unwrap()), "{ip}");
        }
    }

    #[test]
    fn urls_must_be_http() {
        assert!(HttpUrl::parse("https://example.com/cat.png").is_ok());
        assert!(HttpUrl::parse("/etc/passwd").is_err());
        assert!(HttpUrl::parse("file:///etc/passwd").is_err());
    }
}
