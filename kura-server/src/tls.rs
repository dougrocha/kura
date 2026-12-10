//! rustls hands the handshake signature check to these custom verifiers too:
//! `verify_tls13_signature` must stay a real check, which proves the other side
//! holds the key behind the certificate it sent. Without it, anyone could
//! replay a paired device's certificate.

use std::{
    error::Error as StdError,
    fmt, io,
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
use tokio::{
    net::{TcpListener, TcpStream},
    sync::Semaphore,
};
use tokio_rustls::{TlsAcceptor, server::TlsStream};

use crate::{
    device::{BlockedDevices, DeviceKey, Fingerprint, PairedDevices},
    tailnet::{Arrival, Link, Vouched},
};

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);

const MAX_CONNECTIONS: usize = 64;

#[derive(Debug, Clone)]
pub(crate) struct Caller {
    pub(crate) fingerprint: Fingerprint,
    pub(crate) address: SocketAddr,
    pub(crate) vouched: Option<Vouched>,
}

/// Why a client refused the certificate the server showed. It travels inside
/// the rustls error, so [`PinRefused::behind`] can find it again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PinRefused {
    NotPaired,
    NotThatDevice,
    Removed,
    Swapped,
}

impl fmt::Display for PinRefused {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::NotPaired => "that device isn't paired with this one",
            Self::NotThatDevice => "the device answering isn't the one you named",
            Self::Removed => "you removed that device",
            Self::Swapped => "the device answering changed partway through pairing",
        })
    }
}

impl StdError for PinRefused {}

impl From<PinRefused> for TlsError {
    fn from(refused: PinRefused) -> Self {
        Self::Other(rustls::OtherError(Arc::new(refused)))
    }
}

impl PinRefused {
    pub(crate) fn behind(error: &(dyn StdError + 'static)) -> Option<Self> {
        let mut link = Some(error);
        while let Some(error) = link {
            if let Some(refused) = Self::carried_by(error) {
                return Some(refused);
            }
            link = error.source();
        }
        None
    }

    fn carried_by(error: &(dyn StdError + 'static)) -> Option<Self> {
        let mut inner = error;
        while let Some(wrapper) = inner.downcast_ref::<io::Error>() {
            inner = wrapper.get_ref()?;
        }
        let tls = inner.downcast_ref::<TlsError>()?;
        let TlsError::Other(other) = tls else { return None };
        other.0.downcast_ref::<Self>().copied()
    }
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

#[derive(Debug)]
pub(crate) enum Pin {
    Paired(PairedDevices),
    Exactly(Fingerprint),
    /// Any certificate that wasn't removed: WireGuard fixes which node answers
    /// a tailnet address.
    Tailnet(BlockedDevices),
    FirstSeen,
}

pub(crate) fn client_config(
    device: &DeviceKey,
    pin: Pin,
    last_accepted: Arc<Mutex<Option<Fingerprint>>>,
) -> kura_core::Result<ClientConfig> {
    let provider = provider();
    let verifier = PinnedServer { pin, last_accepted, algorithms: provider.signature_verification_algorithms };
    ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&TLS13])
        .map_err(tls_error)?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_client_auth_cert(vec![device.cert()], device.key())
        .map_err(tls_error)
}

pub(crate) async fn serve(listener: TcpListener, config: ServerConfig, app: Router, link: Link) -> ! {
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
                crate::clock::sleep(Duration::from_secs(1)).await;
                continue;
            }
        };
        let (acceptor, app, link) = (acceptor.clone(), app.clone(), link.clone());
        tokio::spawn(async move {
            let _slot = slot;
            let Some(handshaken) = Handshaken::accept(&acceptor, tcp, address).await else { return };
            let (caller, tls) = handshaken.vouched_by(&link).await;
            let service = TowerToHyperService::new(app.layer(Extension(caller)));
            let mut http = auto::Builder::new(TokioExecutor::new()).http1_only();
            http.http1().timer(TokioTimer::new()).header_read_timeout(HEADER_READ_TIMEOUT);
            let _ = http.serve_connection(TokioIo::new(tls), service).await;
        });
    }
}

struct Handshaken {
    tls: TlsStream<TcpStream>,
    local: SocketAddr,
    address: SocketAddr,
    fingerprint: Fingerprint,
}

impl Handshaken {
    async fn accept(acceptor: &TlsAcceptor, tcp: TcpStream, address: SocketAddr) -> Option<Self> {
        let local = tcp.local_addr().ok()?;
        let tls = tokio::time::timeout(HANDSHAKE_TIMEOUT, acceptor.accept(tcp)).await.ok()?.ok()?;
        let fingerprint = Fingerprint::of(tls.get_ref().1.peer_certificates()?.first()?);
        Some(Self { tls, local, address, fingerprint })
    }

    async fn vouched_by(self, link: &Link) -> (Caller, TlsStream<TcpStream>) {
        let vouched = link.vouch(Arrival::new(self.local, self.address)).await.ok();
        (Caller { fingerprint: self.fingerprint, address: self.address, vouched }, self.tls)
    }
}

fn is_per_connection(e: &io::Error) -> bool {
    matches!(e.kind(), io::ErrorKind::ConnectionAborted | io::ErrorKind::ConnectionReset | io::ErrorKind::Interrupted)
}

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

/// rustls verifier callbacks are synchronous, so the read can't await
/// `spawn_blocking`. `block_in_place` panics outside a multi-threaded runtime,
/// so there the read runs in place.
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
    last_accepted: Arc<Mutex<Option<Fingerprint>>>,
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
        let unreadable = |e: kura_core::Error| TlsError::General(e.to_string());
        let mut accepted = self.last_accepted.lock().expect("no panics while held");
        match &self.pin {
            Pin::Paired(paired) => match may_block(|| paired.trusts(fingerprint)) {
                Ok(true) => *accepted = Some(fingerprint),
                Ok(false) => return Err(PinRefused::NotPaired.into()),
                Err(e) => return Err(unreadable(e)),
            },
            Pin::Exactly(wanted) if *wanted == fingerprint => *accepted = Some(fingerprint),
            Pin::Exactly(_) => return Err(PinRefused::NotThatDevice.into()),
            Pin::Tailnet(blocked) => match may_block(|| blocked.blocks(fingerprint, None)) {
                Ok(false) => *accepted = Some(fingerprint),
                Ok(true) => return Err(PinRefused::Removed.into()),
                Err(e) => return Err(unreadable(e)),
            },
            Pin::FirstSeen if *accepted.get_or_insert(fingerprint) == fingerprint => {}
            Pin::FirstSeen => return Err(PinRefused::Swapped.into()),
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
