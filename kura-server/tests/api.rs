use axum::{
    Router,
    body::Body,
    http::{Method, Request, StatusCode, header},
};
use http_body_util::BodyExt;
use kura_core::{Library, LibraryPaths, Limits};
use serde_json::{Value, json};
use tower::ServiceExt;

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 0, 0])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

async fn app() -> (Router, tempfile::TempDir) {
    let tmp = tempfile::tempdir().unwrap();
    let lib =
        Library::open_with(LibraryPaths::under(tmp.path()), Limits { flush_pictures: false, ..Limits::default() })
            .await
            .unwrap();
    (kura_server::router(lib), tmp)
}

struct Reply {
    status: StatusCode,
    headers: axum::http::HeaderMap,
    body: Vec<u8>,
}

impl Reply {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }
}

async fn send(app: &Router, method: Method, uri: &str, body: impl Into<Body>) -> Reply {
    let request = Request::builder()
        .method(method)
        .uri(uri)
        .header(header::CONTENT_TYPE, "application/json")
        .body(body.into())
        .unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let body = response.into_body().collect().await.unwrap().to_bytes().to_vec();
    Reply { status, headers, body }
}

async fn add_image(app: &Router, query: &str, body: impl Into<Body>) -> String {
    let reply = send(app, Method::POST, &format!("/images?{query}"), body).await;
    reply.json()["hash"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn an_upload_is_found_by_name_conflicts_on_a_taken_name_and_is_deleted() {
    let (app, _tmp) = app().await;

    let reply = send(&app, Method::POST, "/images?name=Cat&tags=funny,cats", png(1)).await;
    assert_eq!(reply.status, StatusCode::CREATED);
    let hash = reply.json()["hash"].as_str().unwrap().to_owned();

    let reply = send(&app, Method::GET, "/images/cat/file", Body::empty()).await;
    assert_eq!(reply.status, StatusCode::TEMPORARY_REDIRECT);
    assert_eq!(reply.headers[header::LOCATION], format!("/images/{hash}/file"));

    let reply = send(&app, Method::POST, "/images?name=cat", png(2)).await;
    assert_eq!(reply.status, StatusCode::CONFLICT);
    assert_eq!(reply.json()["code"], "name_taken");

    let reply = send(&app, Method::DELETE, "/images/cat", Body::empty()).await;
    assert_eq!(reply.status, StatusCode::NO_CONTENT);
    let reply = send(&app, Method::GET, &format!("/images/{hash}"), Body::empty()).await;
    assert_eq!(reply.status, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn imports_refuse_private_addresses() {
    let (app, _tmp) = app().await;

    let reply = send(&app, Method::POST, "/imports", r#"{"url":"/etc/passwd"}"#).await;
    assert_eq!(reply.status, StatusCode::BAD_REQUEST);

    for url in ["http://127.0.0.1:7878/health", "http://localhost/x.png", "http://100.100.100.100/x.png"] {
        let reply = send(&app, Method::POST, "/imports", json!({ "url": url }).to_string()).await;
        assert_eq!(reply.status, StatusCode::FORBIDDEN, "{url}");
        assert_eq!(reply.json()["code"], "fetch_forbidden");
    }
}

async fn get_with(app: &Router, uri: &str, headers: &[(header::HeaderName, &str)]) -> Reply {
    let mut request = Request::builder().uri(uri);
    for (name, value) in headers {
        request = request.header(name, *value);
    }
    let response = app.clone().oneshot(request.body(Body::empty()).unwrap()).await.unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let body = response.into_body().collect().await.unwrap().to_bytes().to_vec();
    Reply { status, headers, body }
}

#[tokio::test]
async fn files_are_cacheable_and_resumable() {
    let (app, _tmp) = app().await;
    let bytes = png(1);
    let hash = add_image(&app, "name=cat", bytes.clone()).await;
    let url = format!("/images/{hash}/file");
    let etag = format!("\"{hash}\"");

    let cached = get_with(&app, &url, &[(header::IF_NONE_MATCH, &etag)]).await;
    assert_eq!(cached.status, StatusCode::NOT_MODIFIED);
    assert!(cached.body.is_empty());

    let len = bytes.len();
    let part = get_with(&app, &url, &[(header::RANGE, "bytes=10-19")]).await;
    assert_eq!(part.status, StatusCode::PARTIAL_CONTENT);
    assert_eq!(part.headers[header::CONTENT_RANGE], format!("bytes 10-19/{len}"));
    assert_eq!(part.body, &bytes[10..20]);

    let beyond = get_with(&app, &url, &[(header::RANGE, &format!("bytes={len}-"))]).await;
    assert_eq!(beyond.status, StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(beyond.headers[header::CONTENT_RANGE], format!("bytes */{len}"));
}

#[tokio::test]
async fn the_change_feed_sends_bytes_as_soon_as_it_opens() {
    let (app, _tmp) = app().await;
    let request = Request::builder().uri("/events").body(Body::empty()).unwrap();
    let mut body = app.oneshot(request).await.unwrap().into_body();
    let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
    assert!(
        first.starts_with(b": open"),
        "the first bytes should be the opening comment, not a keep-alive 15 s later: {first:?}"
    );
}
