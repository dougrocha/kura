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
async fn an_answer_carries_the_id_of_its_request_and_none_when_the_request_had_none() {
    let (app, _tmp) = app().await;
    for path in ["/health", "/images", "/nowhere"] {
        let request = Request::get(path).header("kura-request", "77").body(Body::empty()).unwrap();
        let response = app.clone().oneshot(request).await.unwrap();
        assert_eq!(response.headers()["kura-request"], "77", "{path}");
        assert!(!send(&app, Method::GET, path, "").await.headers.contains_key("kura-request"), "{path}");
    }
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

#[tokio::test]
async fn search_answers_name_tag_miss_and_caption_in_the_shape_the_verify_kura_recipe_expects() {
    let (app, _tmp) = app().await;
    let alpha = add_image(&app, "name=alpha&tags=cat", png(1)).await;
    let beta = add_image(&app, "name=beta&tags=dog", png(2)).await;

    let reply = send(&app, Method::GET, "/search?q=alph", Body::empty()).await;
    assert_eq!(reply.status, StatusCode::OK);
    let body = reply.json();
    let seq = body["seq"].as_u64().expect("seq is a number");
    assert_eq!(body, json!({"seq": seq, "hits": [{"hash": alpha}], "images": 2, "unread": 2}));

    let reply = send(&app, Method::GET, "/search?q=%23dog", Body::empty()).await;
    assert_eq!(reply.json()["hits"], json!([{"hash": beta}]));

    let reply = send(&app, Method::GET, "/search?q=volcano", Body::empty()).await;
    assert_eq!(reply.json()["hits"], json!([]));

    let reply = send(&app, Method::PUT, "/images/alpha/captions/manual", r#"{"text":"volcano"}"#).await;
    assert_eq!(reply.status, StatusCode::OK);

    let reply = send(&app, Method::GET, "/search?q=volcano", Body::empty()).await;
    let body = reply.json();
    assert_eq!(
        body["hits"],
        json!([{
            "hash": alpha,
            "snippet": {
                "leading_cut": false,
                "segments": [{"text": "volcano", "matched": true}],
                "trailing_cut": false,
            },
        }])
    );
    assert_eq!((body["images"].clone(), body["unread"].clone()), (json!(2), json!(1)));
}

async fn json_request(app: &Router, method: Method, uri: &str, body: Value) -> Reply {
    send(app, method, uri, body.to_string()).await
}

#[tokio::test]
async fn health_upload_list_edit_error_and_delete_answer_as_documented() {
    let (app, _tmp) = app().await;

    let reply = get_with(&app, "/health", &[]).await;
    assert_eq!((reply.status, reply.body.as_slice()), (StatusCode::OK, b"ok".as_slice()));

    let query = "name=alpha&tags=cat&file_name=one.png";
    let created = send(&app, Method::POST, &format!("/images?{query}"), png(1)).await;
    assert_eq!(created.status, StatusCode::CREATED);
    let image = created.json();
    let hash = image["hash"].as_str().unwrap().to_owned();
    assert_eq!(image["name"], "alpha");
    assert_eq!(image["tags"], json!(["cat"]));
    assert_eq!(image["file_url"], format!("/images/{hash}/file"));

    let again = send(&app, Method::POST, &format!("/images?{query}"), png(1)).await;
    assert_eq!(again.status, StatusCode::OK);
    assert_eq!(again.json()["hash"], hash);

    let listed = get_with(&app, "/images", &[]).await.json();
    let names: Vec<_> = listed.as_array().unwrap().iter().map(|i| (i["name"].clone(), i["tags"].clone())).collect();
    assert_eq!(names, [(json!("alpha"), json!(["cat"]))]);
    let none = get_with(&app, "/images?tag=dog", &[]).await;
    assert_eq!((none.status, none.json()), (StatusCode::OK, json!([])));

    let renamed = json_request(&app, Method::PATCH, &format!("/images/{hash}"), json!({"name": "gamma"})).await;
    assert_eq!(renamed.status, StatusCode::OK);
    assert_eq!(renamed.json()["name"], "gamma");
    let tagged = json_request(&app, Method::POST, &format!("/images/{hash}/tags"), json!({"tag": "bird"})).await;
    assert_eq!(tagged.status, StatusCode::OK);
    assert_eq!(tagged.json()["tags"], json!(["bird", "cat"]));
    let after = get_with(&app, &format!("/images/{hash}"), &[]).await.json();
    assert_eq!((&after["name"], &after["tags"]), (&json!("gamma"), &json!(["bird", "cat"])));

    let missing = get_with(&app, "/images/nope", &[]).await;
    assert_eq!(missing.status, StatusCode::NOT_FOUND);
    assert_eq!(missing.json(), json!({"code": "not_found", "message": "no image matches 'nope'"}));

    let deleted = send(&app, Method::DELETE, &format!("/images/{hash}"), Body::empty()).await;
    assert_eq!(deleted.status, StatusCode::NO_CONTENT);
    assert_eq!(get_with(&app, "/images", &[]).await.json(), json!([]));
}

#[tokio::test]
async fn a_file_carries_its_etag_cache_policy_and_png_header_bytes() {
    let (app, _tmp) = app().await;
    let hash = add_image(&app, "name=cat", png(1)).await;
    let url = format!("/images/{hash}/file");

    let whole = get_with(&app, &url, &[]).await;
    assert_eq!(whole.status, StatusCode::OK);
    assert_eq!(whole.headers[header::ETAG], format!("\"{hash}\""));
    assert_eq!(whole.headers[header::CACHE_CONTROL], "public, max-age=31536000, immutable");

    let head = get_with(&app, &url, &[(header::RANGE, "bytes=0-7")]).await;
    assert_eq!(head.status, StatusCode::PARTIAL_CONTENT);
    assert_eq!(head.body, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
}

async fn feed_events(app: &Router, last_event_id: Option<&str>, count: usize) -> Vec<String> {
    let mut request = Request::builder().uri("/events");
    if let Some(id) = last_event_id {
        request = request.header("last-event-id", id);
    }
    let mut body = app.clone().oneshot(request.body(Body::empty()).unwrap()).await.unwrap().into_body();
    let mut text = String::new();
    let read = async {
        while text.matches("\n\n").count() < count + 1 {
            let frame = body.frame().await.unwrap().unwrap();
            text.push_str(std::str::from_utf8(&frame.into_data().unwrap()).unwrap());
        }
    };
    tokio::time::timeout(std::time::Duration::from_secs(10), read).await.expect("the feed sent its events");
    text.split("\n\n").skip(1).take(count).map(str::to_owned).collect()
}

#[tokio::test]
async fn the_change_feed_names_each_kind_and_replays_after_last_event_id() {
    let (app, _tmp) = app().await;
    let hash = add_image(&app, "name=beta&tags=dog", png(2)).await;
    let reply = json_request(&app, Method::POST, &format!("/images/{hash}/tags"), json!({"tag": "bird"})).await;
    assert_eq!(reply.status, StatusCode::OK);
    let uri = format!("/images/{hash}/captions/manual");
    let caption = json_request(&app, Method::PUT, &uri, json!({"text": "hi"})).await;
    assert_eq!(caption.status, StatusCode::OK);

    let frames = feed_events(&app, Some("0"), 3).await;
    let parsed: Vec<(String, String, Value)> = frames
        .iter()
        .map(|frame| {
            let line = |prefix: &str| frame.lines().find_map(|l| l.strip_prefix(prefix)).unwrap().to_owned();
            (line("id: "), line("event: "), serde_json::from_str(&line("data: ")).unwrap())
        })
        .collect();
    let kinds: Vec<_> = parsed.iter().map(|(_, kind, _)| kind.as_str()).collect();
    assert_eq!(kinds, ["added", "tagged", "captioned"]);
    for (id, kind, data) in &parsed {
        assert_eq!(data["seq"].to_string(), *id);
        assert_eq!(data["kind"], kind.as_str());
        assert_eq!(data["hash"], hash);
        assert!(data["at"].is_string());
    }
    assert_eq!(parsed[0].2["detail"], "beta");
    assert_eq!(parsed[1].2["detail"], "bird");
    assert_eq!(parsed[2].2["detail"], "manual");

    let later = feed_events(&app, Some(&parsed[1].0), 1).await;
    assert!(later[0].contains("event: captioned"), "{later:?}");
}

#[tokio::test]
async fn a_client_that_leaves_doesnt_cut_an_add_or_a_delete_in_half() {
    let (app, tmp) = app().await;
    let names = async || {
        let listed = get_with(&app, "/images", &[]).await.json();
        listed.as_array().unwrap().iter().map(|i| i["name"].as_str().unwrap().to_owned()).collect::<Vec<_>>()
    };
    let leave_during = async |method: Method, uri: String, body: Vec<u8>, polls: usize| {
        let request = Request::builder().method(method).uri(uri).body(Body::from(body)).unwrap();
        let mut asked = Box::pin(app.clone().oneshot(request));
        for _ in 0..polls {
            if futures::poll!(&mut asked).is_ready() {
                break;
            }
            tokio::task::yield_now().await;
        }
    };
    let everything_ends_whole = async {
        for polls in 1..20 {
            leave_during(Method::POST, "/images?name=cat".into(), png(1), polls).await;
            while names().await != ["cat"] {
                tokio::task::yield_now().await;
            }
            leave_during(Method::DELETE, "/images/cat".into(), Vec::new(), polls).await;
            while !names().await.is_empty() {
                tokio::task::yield_now().await;
            }
        }
        let pictures = tmp.path().join("pictures");
        let left = || {
            let staged = std::fs::read_dir(pictures.join(".kura-staging")).unwrap().count();
            staged + std::fs::read_dir(&pictures).unwrap().count() - 1
        };
        while left() > 0 {
            tokio::task::yield_now().await;
        }
    };
    tokio::time::timeout(std::time::Duration::from_secs(30), everything_ends_whole)
        .await
        .expect("something was left half done");
}

#[tokio::test]
async fn a_running_server_refuses_websites_on_every_route() {
    let tmp = tempfile::tempdir().unwrap();
    let args = kura_server::ServeArgs {
        bind: ([127, 0, 0, 1], 0).into(),
        allow_host: vec!["kura.example.com".to_owned()],
        sync: false,
        sync_bind: kura_server::sync::DEFAULT_BIND,
        sync_every: 60,
        exit_with_stdin: false,
        config_api: true,
        control_on: kura_server::sync::ControlOn::Loopback,
    };
    let config = kura_core::ConfigFile::at(tmp.path().join("config.toml"));
    let (ready, url) = tokio::sync::oneshot::channel();
    let paths = LibraryPaths::under(tmp.path());
    let serving = kura_server::run_reporting(paths, config, args, |line| ready.send(line).unwrap());
    let asking = async {
        let ready: Value = serde_json::from_str(&url.await.unwrap()).unwrap();
        let url = ready["url"].as_str().unwrap();
        let client = reqwest::Client::builder().no_proxy().build().unwrap();

        let planted = client.post(format!("{url}/images")).header("origin", "https://evil.example").body(png(1));
        let planted = planted.send().await.unwrap();
        assert_eq!(planted.status(), StatusCode::FORBIDDEN);
        assert_eq!(planted.json::<Value>().await.unwrap()["code"], "cross_site");

        let address: std::net::SocketAddr = url.strip_prefix("http://").unwrap().parse().unwrap();
        let rebound = || reqwest::Client::builder().no_proxy().resolve("evil.example", address);
        for client in [rebound().http1_only(), rebound().http2_prior_knowledge()] {
            let client = client.build().unwrap();
            for path in ["/images", "/config", "/nowhere"] {
                let site = format!("http://evil.example:{}{path}", address.port());
                let renamed = client.get(site).send().await.unwrap();
                assert_eq!(renamed.status(), StatusCode::FORBIDDEN, "{path}");
                assert_eq!(renamed.json::<Value>().await.unwrap()["code"], "unknown_host", "{path}");
            }
            let direct = client.get(format!("{url}/config")).send().await.unwrap();
            assert_eq!(direct.status(), StatusCode::OK);
        }

        let listed = client.get(format!("{url}/images")).header("host", "kura.example.com").send().await.unwrap();
        assert_eq!(listed.json::<Value>().await.unwrap(), json!([]));
    };
    tokio::select! {
        ended = serving => panic!("the server stopped: {ended:?}"),
        () = asking => {}
    }
}
