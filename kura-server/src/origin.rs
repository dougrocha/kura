use std::{net::IpAddr, sync::Arc};

use axum::{
    extract::{Request, State},
    http::{HeaderName, Method, StatusCode, header, uri::Authority},
    middleware::Next,
    response::Response,
};

use crate::error::ApiError;

const FETCH_SITE: HeaderName = HeaderName::from_static("sec-fetch-site");
const FETCH_MODE: HeaderName = HeaderName::from_static("sec-fetch-mode");
const FETCH_DEST: HeaderName = HeaderName::from_static("sec-fetch-dest");

pub(crate) async fn refuse_websites(
    State(allowed): State<Arc<[String]>>,
    request: Request,
    next: Next,
) -> Result<Response, ApiError> {
    check(&request, &allowed)?;
    Ok(next.run(request).await)
}

pub(crate) fn host_name(text: &str) -> Result<String, String> {
    match host_and_port(text.strip_suffix('.').unwrap_or(text)) {
        Some((name, None)) if !name.is_empty() => Ok(name),
        _ => Err("give only the name, such as kura.example.com".to_owned()),
    }
}

fn check(request: &Request, allowed: &[String]) -> Result<(), ApiError> {
    let header = |name| request.headers().get(name).map(|value| value.to_str().unwrap_or_default());
    let host = request.uri().authority().map(Authority::as_str).or_else(|| header(header::HOST));

    if let Some(host) = host
        && !host_and_port(host).is_some_and(|(name, _)| is_local(&name) || allowed.contains(&name))
    {
        let message = format!(
            "Kura doesn't answer to the name {host:?}; if it is yours, start Kura with --allow-host and that name"
        );
        return Err(ApiError::request(StatusCode::FORBIDDEN, "unknown_host", message));
    }

    let same_origin = header(header::ORIGIN).is_none_or(|origin| host.is_some_and(|host| is_same(origin, host)));
    let same_site = matches!(header(FETCH_SITE), None | Some("same-origin" | "none"));
    let opened_as_a_page = matches!(*request.method(), Method::GET | Method::HEAD)
        && header(FETCH_MODE) == Some("navigate")
        && header(FETCH_DEST) == Some("document");
    if same_origin && (same_site || opened_as_a_page) {
        return Ok(());
    }
    Err(ApiError::request(StatusCode::FORBIDDEN, "cross_site", "websites can't use this Kura"))
}

fn host_and_port(text: &str) -> Option<(String, Option<u16>)> {
    let authority: Authority = text.parse().ok()?;
    Some((authority.host().to_ascii_lowercase(), authority.port_u16()))
}

fn is_local(name: &str) -> bool {
    let address = name.strip_prefix('[').and_then(|name| name.strip_suffix(']')).unwrap_or(name);
    address.parse::<IpAddr>().is_ok() || name == "localhost"
}

fn is_same(origin: &str, host: &str) -> bool {
    let (default_port, origin) = match origin.split_once("://") {
        Some(("http", rest)) => (80, rest),
        Some(("https", rest)) => (443, rest),
        _ => return false,
    };
    let place = |text| host_and_port(text).map(|(name, port)| (name, port.unwrap_or(default_port)));
    place(origin).is_some_and(|origin| Some(origin) == place(host))
}

#[cfg(test)]
mod tests {
    use axum::body::Body;

    use super::*;

    fn refusal(method: Method, uri: &str, headers: &[(&str, &str)]) -> Option<&'static str> {
        let mut request = Request::builder().method(method).uri(uri);
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        match check(
            &request.body(Body::empty()).unwrap(),
            &["kura.example.com".to_owned(), "den".to_owned(), "den.tail1234.ts.net".to_owned()],
        ) {
            Ok(()) => None,
            Err(ApiError::Request { status: StatusCode::FORBIDDEN, code, .. }) => Some(code),
            Err(_) => panic!("not a 403"),
        }
    }

    #[test]
    fn only_names_that_a_website_cannot_take_are_answered() {
        for host in [
            "127.0.0.1:7878",
            "192.168.0.59",
            "[::1]:7878",
            "localhost:7878",
            "LOCALHOST",
            "kura.example.com",
            "Kura.Example.com:443",
            "den:7878",
            "den.tail1234.ts.net",
        ] {
            assert_eq!(refusal(Method::GET, "/images", &[("host", host)]), None, "{host}");
        }
        for host in [
            "evil.example:7878",
            "pc",
            "pc.local:7878",
            "pc.tail1234.ts.net",
            "2130706433",
            "localhost.",
            "127.0.0.1.evil.example",
            "localhost.evil.example",
            "pc.ts.net.evil.example",
            "evilts.net",
            "evil.kura.example.com",
            "127.0.0.1:7878/",
            "",
        ] {
            assert_eq!(refusal(Method::GET, "/images", &[("host", host)]), Some("unknown_host"), "{host}");
        }
        assert_eq!(refusal(Method::GET, "/images", &[]), None);
        assert_eq!(refusal(Method::GET, "http://evil.example/images", &[]), Some("unknown_host"));
        assert_eq!(refusal(Method::GET, "http://127.0.0.1:7878/images", &[]), None);
    }

    #[test]
    fn a_page_from_another_origin_is_refused() {
        for (origin, host) in [
            ("http://127.0.0.1:7878", "127.0.0.1:7878"),
            ("https://den.tail1234.ts.net", "den.tail1234.ts.net"),
            ("https://den.tail1234.ts.net", "den.tail1234.ts.net:443"),
            ("http://kura.example.com", "KURA.example.com:80"),
        ] {
            assert_eq!(refusal(Method::POST, "/images", &[("origin", origin), ("host", host)]), None, "{origin}");
        }
        for (origin, host) in [
            ("https://evil.example", "127.0.0.1:7878"),
            ("http://127.0.0.1:3000", "127.0.0.1:7878"),
            ("http://localhost:7878", "127.0.0.1:7878"),
            ("http://localhost", "localhost:7878"),
            ("https://other.tail1234.ts.net", "den.tail1234.ts.net"),
            ("chrome-extension://localhost", "localhost"),
            ("null", "127.0.0.1:7878"),
            ("", "127.0.0.1:7878"),
        ] {
            let headers = [("origin", origin), ("host", host)];
            assert_eq!(refusal(Method::POST, "/images", &headers), Some("cross_site"), "{origin}");
        }
        assert_eq!(refusal(Method::POST, "/images", &[("origin", "http://localhost")]), Some("cross_site"));
    }

    #[test]
    fn a_website_may_link_to_kura_but_not_embed_it() {
        let from = |method, site, mode, dest| {
            let headers = [("sec-fetch-site", site), ("sec-fetch-mode", mode), ("sec-fetch-dest", dest)];
            refusal(method, "/images", &headers)
        };
        for site in ["same-origin", "none"] {
            assert_eq!(from(Method::GET, site, "no-cors", "image"), None, "{site}");
        }
        for site in ["cross-site", "same-site"] {
            assert_eq!(from(Method::GET, site, "navigate", "document"), None, "{site}");
            assert_eq!(from(Method::HEAD, site, "navigate", "document"), None, "{site}");
            assert_eq!(from(Method::POST, site, "navigate", "document"), Some("cross_site"), "{site}");
            assert_eq!(from(Method::GET, site, "navigate", "iframe"), Some("cross_site"), "{site}");
            assert_eq!(from(Method::GET, site, "no-cors", "image"), Some("cross_site"), "{site}");
        }
    }

    #[test]
    fn an_allowed_host_is_a_name_alone() {
        assert_eq!(host_name("Kura.Example.com.").as_deref(), Ok("kura.example.com"));
        for wrong in ["https://kura.example.com", "kura.example.com:443", "kura.example.com/", ""] {
            assert!(host_name(wrong).is_err(), "{wrong}");
        }
    }
}
