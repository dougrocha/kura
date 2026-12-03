//! The sync port: `/sync/*` over TLS, for paired devices only.

use std::{fs, io, net::SocketAddr};

use axum::{
    Extension, Json, Router,
    extract::{Request, State},
    http::{HeaderMap, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use kura_core::{Hello, ImageHash, Library, PullReply, PullRequest};
use tokio::net::{TcpListener, UnixListener};

use crate::{
    device::{self, Device, PairedDevices},
    error::{ApiError, ApiResult},
    extract::{Json as JsonBody, Path},
    file,
    pair::{self, Pairing},
    tls::{self, Caller},
};

/// A running sync port.
pub struct SyncServer {
    pub address: SocketAddr,
}

/// Starts serving `library` on `address`: sync to paired devices, and pairing
/// to anyone while a window is open. Also takes requests to open a pairing
/// window on a Unix socket in the device folder.
pub async fn listen(address: SocketAddr, device: &Device, library: Library) -> kura_core::Result<SyncServer> {
    let config = tls::server_config(&device.key)?;
    let listener = TcpListener::bind(address).await.map_err(|e| bind_error(address, e))?;
    let local = listener.local_addr().map_err(|e| bind_error(address, e))?;

    let socket = device::socket_path(&device.dir);
    // A socket file left by an earlier run would refuse the bind.
    match fs::remove_file(&socket) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(socket_error(&socket, e)),
    }
    let opener = UnixListener::bind(&socket).map_err(|e| socket_error(&socket, e))?;

    let pairing = Pairing::new(device);
    let gate = Gate { paired: device.paired.clone(), name: device.key.name().to_owned() };
    let app = router(gate).merge(pair::router(pairing.clone())).with_state(library);
    tokio::spawn(tls::serve(listener, config, app));
    tokio::spawn(async move {
        if let Err(e) = axum::serve(opener, pair::window_router(pairing)).await {
            eprintln!("kura-server: the pairing socket stopped: {e}");
        }
    });
    Ok(SyncServer { address: local })
}

fn bind_error(address: SocketAddr, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for sync on {address}: {e}"))
}

fn socket_error(socket: &std::path::Path, e: io::Error) -> kura_core::Error {
    kura_core::Error::Setup(format!("can't listen for pairing requests on {}: {e}", socket.display()))
}

/// What the sync routes check a caller against.
#[derive(Clone)]
struct Gate {
    paired: PairedDevices,
    /// This device's name, for the refusal.
    name: String,
}

fn router(gate: Gate) -> Router<Library> {
    Router::new()
        .route("/sync/hello", get(hello))
        .route("/sync/pull", post(pull))
        .route("/sync/files/{hash}", get(file))
        .route_layer(middleware::from_fn_with_state(gate, require_paired))
}

async fn require_paired(
    State(gate): State<Gate>,
    Extension(caller): Extension<Caller>,
    request: Request,
    next: Next,
) -> Response {
    match gate.paired.trusts(caller.fingerprint) {
        Ok(true) => next.run(request).await,
        // The caller isn't paired, so its name is unknown: its fingerprint stands in.
        Ok(false) => ApiError::request(
            StatusCode::FORBIDDEN,
            "not_paired",
            format!("{} isn't paired with {}; pair the two devices first", caller.fingerprint.short(), gate.name),
        )
        .into_response(),
        Err(e) => {
            eprintln!("kura-server: {e}");
            ApiError::request(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal",
                "this device couldn't check its paired devices",
            )
            .into_response()
        }
    }
}

async fn hello(State(lib): State<Library>) -> ApiResult<Json<Hello>> {
    Ok(Json(lib.sync_hello().await?))
}

async fn pull(State(lib): State<Library>, JsonBody(body): JsonBody<PullRequest>) -> ApiResult<Json<PullReply>> {
    Ok(Json(lib.sync_pull(&body.have, body.limit.unwrap_or(500)).await?))
}

async fn file(State(lib): State<Library>, Path(hash): Path<String>, headers: HeaderMap) -> ApiResult<Response> {
    let hash: ImageHash = hash.parse()?;
    file::respond(lib.open_file(hash).await?, &headers).await
}
