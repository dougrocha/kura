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
//! Sync is not on this API. `--sync` opens a second port, 7879 by default, that
//! serves `/sync/hello`, `/sync/pull` and `/sync/files/{hash}` over TLS to
//! paired devices only (see the `sync` module). Pairing, unpairing and the rest
//! of what a person does with their devices go through a Unix socket in the
//! device folder, not through this API (see the `control` module).
//!
//! Adding bytes that are already stored answers 200 with the existing image
//! instead of 201, so uploads are safe to retry. Every error, including a
//! malformed request or an unknown path, is a JSON `wire::ErrorBody`.
//! Hash file URLs send `ETag` and `Cache-Control: immutable`, and honor
//! `If-None-Match` (304) and single `Range` requests (206).

mod config;
mod control;
pub mod device;
pub mod discover;
mod error;
mod extract;
mod file;
pub mod pair;
mod peer;
mod routes;
pub mod sync;
mod tls;
pub mod wire;

pub use peer::{HttpPeer, SYNC_PORT};

use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    time::Duration,
};

use axum::Router;
use kura_core::{Library, LibraryPaths};
use tokio::sync::broadcast::error::RecvError;

#[derive(Debug, Clone, clap::Args)]
pub struct ServeArgs {
    /// Address to listen on. Keep it on localhost and put `tailscale serve`
    /// (or another proxy) in front to share it.
    #[arg(short, long, default_value = "127.0.0.1:7878")]
    pub bind: SocketAddr,

    /// Also serve sync to paired devices, over TLS on `--sync-bind`.
    #[arg(long)]
    pub sync: bool,

    /// Where to listen for sync. Every address by default, so devices on your
    /// network can reach it; the sync routes refuse devices that aren't paired.
    #[arg(long, default_value_t = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), SYNC_PORT), requires = "sync")]
    pub sync_bind: SocketAddr,

    /// Seconds between pulls from paired devices, with `--sync`.
    #[arg(long, hide = true, default_value_t = 60, value_parser = clap::value_parser!(u64).range(1..), requires = "sync")]
    pub sync_every: u64,

    #[arg(long, hide = true)]
    pub exit_with_stdin: bool,

    #[arg(long, hide = true)]
    pub config_api: bool,
}

pub async fn run(paths: LibraryPaths, args: ServeArgs) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let pictures = paths.pictures.clone();
    let device_dir = paths.device.clone();
    let library = Library::open(paths).await?;
    let health = library.sweep().await?;
    let removed = health.orphan_files.len() + health.stale_staging.len() + health.orphan_thumbnails.len();
    if removed > 0 {
        println!("kura-server: removed {removed} leftover file(s) from earlier crashes");
    }
    if !health.missing_files.is_empty() {
        println!("kura-server: {} image(s) are missing their file; run `kura doctor`", health.missing_files.len());
    }
    if args.exit_with_stdin {
        tokio::spawn(async {
            let _ = tokio::io::copy(&mut tokio::io::stdin(), &mut tokio::io::sink()).await;
            std::process::exit(0);
        });
    }
    let mut app = router(library.clone());
    // Held until the server stops: dropping it takes this device off the network.
    let mut syncing = None;
    if args.sync {
        // Sync failing to start, say because another Kura holds the port,
        // leaves the library itself served: the app still works without it.
        let started = match device::Device::open(&device_dir) {
            Ok(device) => {
                sync::start(library.clone(), device, args.sync_bind, Duration::from_secs(args.sync_every)).await
            }
            Err(e) => Err(e),
        };
        match started {
            Ok(started) => {
                println!(
                    "kura-server: sync on {} for paired devices, as {} ({})",
                    started.address(),
                    started.name(),
                    started.short()
                );
                println!("kura-server: sync control at {}", started.control().display());
                if let Some(e) = started.not_announced() {
                    eprintln!("kura-server: devices nearby can't find this one: {e}");
                }
                let mut events = started.events();
                tokio::spawn(async move {
                    loop {
                        match events.recv().await {
                            Ok(sync::SyncEvent::Synced { device, edits, files }) => {
                                println!("kura-server: synced with {device}: {edits} edit(s), {files} file(s)");
                            }
                            Ok(sync::SyncEvent::Failing { device, why }) => {
                                eprintln!("kura-server: can't sync with {device}: {why}");
                            }
                            Err(RecvError::Lagged(_)) => {}
                            Err(RecvError::Closed) => break,
                        }
                    }
                });
                syncing = Some(started);
            }
            Err(e) => eprintln!("kura-server: sync is off: {e}"),
        }
    }
    let listener = tokio::net::TcpListener::bind(args.bind).await?;
    println!("kura-server listening on http://{}", listener.local_addr()?);
    if args.config_api {
        app = app.merge(config::router(config::ConfigState { file: kura_core::ConfigFile::locate()?, pictures }));
    }
    axum::serve(listener, app).await?;
    drop(syncing);
    Ok(())
}

pub fn router(library: Library) -> Router {
    routes::router().with_state(library)
}
