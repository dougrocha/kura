//! TLS for the sync port: TLS 1.3 only, and both sides send their device
//! certificate.
//!
//! Neither side trusts a certificate authority. A certificate is trusted when
//! its fingerprint is in `paired.json`, or when Tailscale says the device
//! showing it is one of the user's own (see the `tailnet` module):
//! - the client checks the server's while connecting, so it never sends a
//!   request to a device it didn't pair with (or, when told to reach one device,
//!   to any other). Over Tailscale, WireGuard fixes which node answers an
//!   address, so the client takes any certificate that wasn't removed;
//! - the server takes any client certificate during the handshake, and the
//!   sync routes refuse callers that aren't trusted (`sync::require_trusted`).
//!   Whether Tailscale vouches for the caller is asked once per connection,
//!   right after the handshake.
//!
//! On both sides rustls still checks the handshake signature, which proves the
//! other side holds the key behind the certificate it sent. Without that check,
//! anyone could replay a paired device's certificate.

use std::{
    io,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{Extension, Router};
use hyper_util::{
    rt::{TokioExecutor, TokioIo, TokioTimer},
    server::conn::auto,
    service::TowerToHyperService,
};
use rustls::{
    ClientConfig, DigitallySignedStruct, DistinguishedName, Error as TlsError, ServerConfig, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{CryptoProvider, WebPkiSupportedAlgorithms, aws_lc_rs, verify_tls13_signature},
    pki_types::{CertificateDer, ServerName, UnixTime},
    server::danger::{ClientCertVerified, ClientCertVerifier},
    version::TLS13,
};
use tokio::{net::TcpListener, sync::Semaphore};
use tokio_rustls::TlsAcceptor;

use crate::{
    device::{BlockedDevices, DeviceKey, Fingerprint, PairedDevices},
    tailnet::{Link, Node},
};

/// How long a client gets to finish the TLS handshake, so a stalled one can't
/// hold a connection open.
const HANDSHAKE: Duration = Duration::from_secs(10);

/// How long a connection gets to send each request's headers, so one that goes
/// quiet after the handshake can't hold its place.
const HEADER_READ: Duration = Duration::from_secs(10);

/// Connections served at once; the rest wait to be accepted.
const MAX_CONNECTIONS: usize = 64;

/// The client verifier's error when the server isn't paired. `HttpPeer` looks
/// for it to say so plainly.
pub(crate) const NOT_PAIRED: &str = "that device isn't paired with this one";

/// The client verifier's error when the device answering isn't the one it was
/// told to reach.
pub(crate) const NOT_THAT_DEVICE: &str = "the device answering isn't the one you named";

/// The client verifier's error when the device answering was removed.
pub(crate) const REMOVED: &str = "you removed that device";

/// The pairing client's error when a later connection shows another certificate.
pub(crate) const SWAPPED: &str = "the device answering changed partway through pairing";

/// The device on the other end of a sync connection: its certificate's
/// fingerprint, the address it connected from, and, when Tailscale vouches
/// that it is another of the user's devices, its node.
#[derive(Debug, Clone)]
pub(crate) struct Caller {
    pub(crate) fingerprint: Fingerprint,
    pub(crate) address: SocketAddr,
    pub(crate) node: Option<Node>,
}

fn provider() -> Arc<CryptoProvider> {
    Arc::new(aws_lc_rs::default_provider())
}

fn tls_error(e: TlsError) -> kura_core::Error {
    kura_core::Error::Setup(format!("sync TLS setup: {e}"))
}

pub(crate) fn server_config(device: &DeviceKey) -> kura_core::Result<ServerConfig> {
    let provider = provider();
    let verifier = AnyClient { algorithms: provider.signature_verification_algorithms };
    ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&TLS13])
        .map_err(tls_error)?
        .with_client_cert_verifier(Arc::new(verifier))
        .with_single_cert(vec![device.cert()], device.key())
        .map_err(tls_error)
}

/// Which servers a client trusts.
#[derive(Debug)]
pub(crate) enum Pin {
    /// Any paired device.
    Paired(PairedDevices),
    /// One paired device, named by the caller from `paired.json`.
    Exactly(Fingerprint),
    /// Whichever device answers a Tailscale address, unless it was removed.
    Tailnet(BlockedDevices),
    /// Whichever certificate the first connection shows, and only that one
    /// after it: a pairing attempt, which proves who the server is afterwards.
    FirstSeen,
}

/// A client config that trusts servers by `pin`, and notes in `seen` the
/// fingerprint of the server it accepted.
pub(crate) fn client_config(
    device: &DeviceKey,
    pin: Pin,
    seen: Arc<Mutex<Option<Fingerprint>>>,
) -> kura_core::Result<ClientConfig> {
    let provider = provider();
    let verifier = PinnedServer { pin, seen, algorithms: provider.signature_verification_algorithms };
    ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&TLS13])
        .map_err(tls_error)?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_client_auth_cert(vec![device.cert()], device.key())
        .map_err(tls_error)
}

/// Serves `app` on `listener` over TLS until the listener fails. Each
/// connection's requests carry its [`Caller`], with Tailscale asked about it once.
pub(crate) async fn serve(listener: TcpListener, config: ServerConfig, app: Router, link: Link) -> io::Result<()> {
    let acceptor = TlsAcceptor::from(Arc::new(config));
    let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    loop {
        let slot = slots.clone().acquire_owned().await.expect("the semaphore is never closed");
        let (tcp, address) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(e) if is_per_connection(&e) => continue,
            Err(e) => {
                // Out of file descriptors and the like: wait instead of spinning.
                kura_core::warn(format!("sync accept failed: {e}"));
                tokio::time::sleep(Duration::from_secs(1)).await;
                continue;
            }
        };
        let (acceptor, app, link) = (acceptor.clone(), app.clone(), link.clone());
        tokio::spawn(async move {
            let _slot = slot;
            let Ok(local) = tcp.local_addr() else { return };
            let Ok(Ok(tls)) = tokio::time::timeout(HANDSHAKE, acceptor.accept(tcp)).await else { return };
            let Some(cert) = tls.get_ref().1.peer_certificates().and_then(|certs| certs.first()) else { return };
            // Only after the handshake: a scanner that never finishes it costs no `tailscale` run.
            let node = link.vouch(local, address).await;
            let caller = Caller { fingerprint: Fingerprint::of(cert), address, node };
            let service = TowerToHyperService::new(app.layer(Extension(caller)));
            let mut http = auto::Builder::new(TokioExecutor::new()).http1_only();
            http.http1().timer(TokioTimer::new()).header_read_timeout(HEADER_READ);
            let _ = http.serve_connection(TokioIo::new(tls), service).await;
        });
    }
}

fn is_per_connection(e: &io::Error) -> bool {
    matches!(e.kind(), io::ErrorKind::ConnectionAborted | io::ErrorKind::ConnectionReset | io::ErrorKind::Interrupted)
}

/// Takes any client certificate whose handshake signature checks out; the sync
/// routes decide whether the device is paired.
#[derive(Debug)]
struct AnyClient {
    algorithms: WebPkiSupportedAlgorithms,
}

impl ClientCertVerifier for AnyClient {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn verify_client_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _now: UnixTime,
    ) -> Result<ClientCertVerified, TlsError> {
        Ok(ClientCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        Err(TlsError::General("Kura sync speaks TLS 1.3 only".to_owned()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

/// Runs `read`, which reads a file, from a rustls callback. The callback is
/// synchronous and runs inside the handshake future, so it can't await
/// `spawn_blocking`. Instead the worker tells the runtime it is about to block,
/// and the runtime moves the tasks queued on it to another thread first. That
/// needs a multi-threaded runtime, which every `kura` process runs on. On any
/// other (a single-threaded test runtime, or none, as in a one-shot command)
/// there is nowhere to hand off to, so it runs in place.
fn may_block<T>(read: impl FnOnce() -> T) -> T {
    use tokio::runtime::{Handle, RuntimeFlavor};
    match Handle::try_current() {
        Ok(runtime) if runtime.runtime_flavor() == RuntimeFlavor::MultiThread => tokio::task::block_in_place(read),
        _ => read(),
    }
}

#[derive(Debug)]
struct PinnedServer {
    pin: Pin,
    seen: Arc<Mutex<Option<Fingerprint>>>,
    algorithms: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for PinnedServer {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let fingerprint = Fingerprint::of(end_entity);
        let wrong = |why: &str| Err(TlsError::General(why.to_owned()));
        let mut seen = self.seen.lock().expect("no panics while held");
        match &self.pin {
            Pin::Paired(paired) => match may_block(|| paired.trusts(fingerprint)) {
                Ok(true) => *seen = Some(fingerprint),
                Ok(false) => return wrong(NOT_PAIRED),
                Err(e) => return wrong(&e.to_string()),
            },
            Pin::Exactly(wanted) if *wanted == fingerprint => *seen = Some(fingerprint),
            Pin::Exactly(_) => return wrong(NOT_THAT_DEVICE),
            Pin::Tailnet(blocked) => match may_block(|| blocked.blocks(fingerprint, None)) {
                Ok(false) => *seen = Some(fingerprint),
                Ok(true) => return wrong(REMOVED),
                Err(e) => return wrong(&e.to_string()),
            },
            Pin::FirstSeen if *seen.get_or_insert(fingerprint) == fingerprint => {}
            Pin::FirstSeen => return wrong(SWAPPED),
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        Err(TlsError::General("Kura sync speaks TLS 1.3 only".to_owned()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}
