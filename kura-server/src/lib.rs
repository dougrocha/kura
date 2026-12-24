//! | Method | Path                        | Does                                              |
//! |--------|-----------------------------|---------------------------------------------------|
//! | GET    | /health                     | liveness check                                    |
//! | GET    | /images?tag=                | list images, newest first                         |
//! | POST   | /images?name=&tags=a,b      | upload the raw image as the body (streamed)       |
//! | POST   | /imports                    | add from a public URL: `{"url","name"?,"tags"?}`  |
//! | GET    | /images/{id}                | one image; `id` is a hash or a name               |
//! | PATCH  | /images/{id}                | rename: `{"name"}`                                |
//! | DELETE | /images/{id}                | delete                                            |
//! | GET    | /images/{id}/file           | the file; a name redirects to the hash URL        |
//! | GET    | /images/{id}/thumbnail      | `?size=grid` (256 px) or `preview` (1000 px)      |
//! | POST   | /images/{id}/tags           | add a tag: `{"tag"}`                              |
//! | DELETE | /images/{id}/tags/{tag}     | remove a tag (succeeds if it wasn't there)        |
//! | GET    | /search?q=                  | ranked search over names, tags and captions       |
//! | PUT    | /images/{id}/captions/{src} | set a caption: `{"text","engine"?}`, src `ocr`\|`manual` |
//! | DELETE | /images/{id}/captions/{src} | clear one source's caption (succeeds if none)     |
//! | GET    | /tags                       | every tag with its image count                    |
//! | GET    | /events?since=              | Server-Sent Events: every edit as it happens      |
//! | GET    | /config                     | the shared config file (only with `--config-api`) |
//! | PATCH  | /config                     | change one setting: `{"key","value"}`, null unsets |
//!
//! Once it is ready for requests, the server prints one machine-readable line to
//! stdout, `kura-server ready {"url":"http://127.0.0.1:PORT","sync":{...}}`, where
//! `sync` is `{"control":"<socket path>"}`, `{"off":"<why>"}`, or missing when
//! `--sync` wasn't given. The Mac app reads that line and no other.
//!
//! Adding bytes that are already stored answers 200 with the existing image
//! instead of 201, so uploads are safe to retry. Every error, including a
//! malformed request or an unknown path, is a JSON `wire::ErrorBody`.
//! Hash file URLs send `ETag` and `Cache-Control: immutable`, and honor
//! `If-None-Match` (304) and single `Range` requests (206).
//!
//! Websites open in a browser on this machine can reach the server too, so it
//! answers 403 when the page that sent the request came from anywhere else (by
//! `Origin` and `Sec-Fetch-Site`; following a link here is fine), or when `Host`
//! is a name a website could point at this machine. IP addresses, `localhost`
//! and each `--allow-host` are answered. Names such as `pc`, `pc.local` and
//! `pc.example.ts.net` aren't, because the local network can decide where they
//! point.

mod clock;
mod config;
pub mod control;
pub mod device;
pub mod discover;
mod error;
mod extract;
mod file;
mod origin;
pub mod pair;
mod peer;
mod reach;
mod routes;
pub mod sync;
pub mod tailnet;
mod tls;
mod wire;

pub use peer::{HttpPeer, SYNC_PORT};
pub use reach::{LOOPBACK_ONLY, allow_network_unless_loopback_only};

use std::{future::IntoFuture, net::SocketAddr, sync::Arc, time::Duration};

use axum::{
    Router,
    extract::Request,
    middleware::{self, Next},
    response::{IntoResponse, Response},
};
use kura_core::{Library, LibraryPaths, plural};
use serde::Serialize;

const REQUEST_ID: &str = "kura-request";

#[derive(Debug, Clone, clap::Args)]
pub struct ServeArgs {
    /// Address to listen on. Keep it on localhost and put `tailscale serve`
    /// or another proxy in front to share it, with `--allow-host` and its name.
    #[arg(short, long, default_value = "127.0.0.1:7878")]
    pub bind: SocketAddr,

    /// Also answer to this name, such as `pc`, `pc.local` or `pc.example.ts.net`;
    /// repeat it for more. IP addresses and `localhost` always work.
    #[arg(long, value_name = "NAME", value_parser = origin::host_name)]
    pub allow_host: Vec<String>,

    /// Also serve sync to paired devices, over TLS on `--sync-bind`.
    #[arg(long)]
    pub sync: bool,

    /// Where to listen for sync. Every address by default, so devices on your
    /// network can reach it; the sync routes refuse devices that aren't paired.
    #[arg(long, default_value_t = sync::DEFAULT_BIND, requires = "sync")]
    pub sync_bind: SocketAddr,

    #[arg(long, hide = true, default_value_t = sync::DEFAULT_PULL_INTERVAL.as_secs(), value_parser = clap::value_parser!(u64).range(1..), requires = "sync")]
    pub sync_every: u64,

    #[arg(long, hide = true)]
    pub exit_with_stdin: bool,

    #[arg(long, hide = true)]
    pub config_api: bool,

    #[arg(skip)]
    pub control_on: sync::ControlOn,
}

#[derive(Serialize)]
struct Ready {
    url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    sync: Option<SyncReady>,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum SyncReady {
    Control(String),
    Off(String),
}

pub async fn run(
    paths: LibraryPaths,
    config_file: kura_core::ConfigFile,
    args: ServeArgs,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    run_reporting(paths, config_file, args, |ready| println!("kura-server ready {ready}")).await
}

pub async fn run_reporting(
    paths: LibraryPaths,
    config_file: kura_core::ConfigFile,
    args: ServeArgs,
    ready: impl FnOnce(String),
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let _warnings = kura_core::set_warning_sink(Box::new(|message| eprintln!("kura-server: {message}")));
    let pictures = paths.pictures.clone();
    let thumbnails = paths.cache.clone();
    let device_dir = paths.device.clone();
    let library = Library::open(paths).await?;
    reach::check(args.bind.ip())?;
    let listener = tokio::net::TcpListener::bind(args.bind).await?;
    let mut app = router(library.clone());
    if args.config_api {
        app = app.merge(config::router(config::ConfigState { file: config_file.clone(), pictures, thumbnails }));
    }
    let allowed: Arc<[String]> = args.allow_host.into();
    let app = app.layer(middleware::from_fn_with_state(allowed, origin::refuse_websites));
    let mut syncing = None;
    let mut sync_ready = None;
    if args.sync {
        let link = tailnet::Link::real(config_file);
        let every = Duration::from_secs(args.sync_every);
        match sync::start(library.clone(), &device_dir, args.sync_bind, every, link, args.control_on).await {
            Ok(started) => {
                println!(
                    "kura-server: sync on {} for paired devices, as {} ({})",
                    started.address,
                    started.name(),
                    started.short()
                );
                #[cfg(unix)]
                if args.control_on == sync::ControlOn::Socket {
                    println!("kura-server: sync control at {}", started.control);
                }
                if let Some(e) = started.not_announced() {
                    eprintln!("kura-server: devices nearby can't find this one: {e}");
                }
                sync_ready = Some(SyncReady::Control(started.control.to_string()));
                syncing = Some(started);
            }
            Err(e) => {
                eprintln!("kura-server: sync is off: {e}");
                sync_ready = Some(SyncReady::Off(e.to_string()));
            }
        }
    }
    let url = format!("http://{}", listener.local_addr()?);
    println!("kura-server listening on {url}");
    ready(serde_json::to_string(&Ready { url, sync: sync_ready })?);
    let sweeping = library.clone();
    tokio::spawn(async move { sweep(&sweeping).await });
    let serving = async {
        tokio::select! {
            served = axum::serve(listener, app).into_future() => served,
            () = stdin_closed(), if args.exit_with_stdin => Ok(()),
        }
    };
    let served = match &mut syncing {
        Some(syncing) => tokio::select! { served = serving => served, () = report(syncing) => Ok(()) },
        None => serving.await,
    };
    drop(syncing);
    Ok(served?)
}

async fn sweep(library: &Library) {
    let health = match library.sweep().await {
        Ok(health) => health,
        Err(e) => return eprintln!("kura-server: couldn't sweep the library: {e}"),
    };
    let removed = health.orphan_files.len() + health.stale_staging.len() + health.orphan_thumbnails.len();
    if removed > 0 {
        println!("kura-server: removed {} from earlier crashes", plural(removed as u64, "leftover file"));
    }
    if !health.missing_files.is_empty() {
        println!(
            "kura-server: {} missing their file; run `kura doctor`",
            plural(health.missing_files.len() as u64, "image")
        );
    }
}

async fn stdin_closed() {
    let _ = tokio::io::copy(&mut tokio::io::stdin(), &mut tokio::io::sink()).await;
}

async fn report(syncing: &mut sync::Syncing) {
    while let Some(event) = syncing.next_event().await {
        match event {
            sync::SyncEvent::Synced { device, edits, files } => {
                println!("kura-server: synced with {device}: {}, {}", plural(edits, "edit"), plural(files, "file"));
            }
            sync::SyncEvent::Failing { device, why, .. } => eprintln!("kura-server: can't sync with {device}: {why}"),
            sync::SyncEvent::Recovered { device } => println!("kura-server: syncing with {device} again"),
            sync::SyncEvent::Joined { device } => println!("kura-server: now syncing with {device} (Tailscale)"),
            sync::SyncEvent::TailscaleOff { why } => {
                eprintln!("kura-server: {why}: syncing paired devices only");
            }
        }
    }
}

pub fn router(library: Library) -> Router {
    routes::router()
        .with_state(library)
        .layer(middleware::from_fn(finish_even_if_the_client_leaves))
        .layer(middleware::from_fn(return_the_request_id))
}

pub(crate) async fn return_the_request_id(request: Request, next: Next) -> Response {
    let id = request.headers().get(REQUEST_ID).cloned();
    let mut response = next.run(request).await;
    if let Some(id) = id {
        response.headers_mut().insert(REQUEST_ID, id);
    }
    response
}

pub(crate) async fn finish_even_if_the_client_leaves(request: Request, next: Next) -> Response {
    let finished = tokio::spawn(next.run(request)).await;
    finished.unwrap_or_else(|e| error::ApiError::from(kura_core::internal("answering a request", e)).into_response())
}
