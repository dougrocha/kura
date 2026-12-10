use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use futures::future::BoxFuture;
use jiff::Timestamp;
use kura_core::{ConfigFile, ImageFilter, ImageName, Library, LibraryPaths, Peer, Source, Tag};
use kura_server::{
    HttpPeer,
    device::{Device, Fingerprint, PairedDevice},
    pair::{Code, open_window, pair_with},
    sync::{Syncing, start},
    tailnet::{Link, Node as TsNode, Tailnet, Tailscale},
};
use rustls::{
    ClientConfig, DigitallySignedStruct, SignatureScheme,
    client::{
        ResolvesClientCert,
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    },
    crypto::{CryptoProvider, aws_lc_rs},
    pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime, pem::PemObject},
    sign::CertifiedKey,
    version::TLS13,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 1, 2])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

struct NoTailscale;

impl Tailscale for NoTailscale {
    fn status(&self) -> BoxFuture<'_, Tailnet> {
        Box::pin(async { Tailnet::Off { why: "Tailscale isn't installed".into(), installed: false } })
    }

    fn whois(&self, _: std::net::IpAddr) -> BoxFuture<'_, Option<TsNode>> {
        Box::pin(async { None })
    }
}

struct Node {
    lib: Library,
    device: Arc<Device>,
    address: String,
    control: PathBuf,
    _syncing: Option<Syncing>,
}

impl Node {
    async fn start(root: &Path) -> Self {
        let (paths, link) = Self::open(root);
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let lib = Library::open(paths).await.unwrap();
        let local = "127.0.0.1:0".parse().unwrap();
        let server = kura_server::sync::listen(local, device.clone(), lib.clone(), None, link).await.unwrap();
        Self {
            lib,
            device,
            address: server.address.to_string(),
            control: server.control.clone(),
            _syncing: Some(server),
        }
    }

    async fn start_syncing(root: &Path, every: Duration) -> Self {
        let (paths, link) = Self::open(root);
        let lib = Library::open(paths.clone()).await.unwrap();
        let local = "127.0.0.1:0".parse().unwrap();
        let syncing = start(lib.clone(), &paths.device, local, every, link).await.unwrap();
        Self {
            lib,
            device: syncing.device().clone(),
            address: syncing.address.to_string(),
            control: syncing.control.clone(),
            _syncing: Some(syncing),
        }
    }

    fn open(root: &Path) -> (LibraryPaths, Link) {
        let settings = ConfigFile::at(root.join("config.toml"));
        (LibraryPaths::under(root), Link::new(NoTailscale, settings))
    }

    fn fingerprint(&self) -> Fingerprint {
        self.device.key.fingerprint()
    }

    fn trust(&self, other: &Node) {
        let paired = PairedDevice {
            fingerprint: other.fingerprint(),
            name: other.device.key.name().into(),
            paired_at: Timestamp::now(),
            address: Some(other.address.clone()),
        };
        self.device.paired.add(paired).unwrap();
    }

    fn to(&self, other: &Node) -> HttpPeer {
        HttpPeer::connect(&other.address, &self.device).unwrap()
    }

    async fn window(&self) -> Code {
        open_window(&self.device.dir).await.unwrap().code.parse().unwrap()
    }

    async fn control(&self, method: reqwest::Method, path: &str, body: Option<serde_json::Value>) -> Control {
        let client = reqwest::Client::builder().unix_socket(self.control.as_path()).no_proxy().build().unwrap();
        let mut request = client.request(method, format!("http://kura{path}"));
        if let Some(body) = body {
            request = request.json(&body);
        }
        let response = request.send().await.unwrap();
        let status = response.status().as_u16();
        Control { status, body: response.json().await.unwrap_or(serde_json::Value::Null) }
    }

    fn cert(&self) -> CertificateDer<'static> {
        CertificateDer::from_pem_file(self.device.dir.join("device.pem")).unwrap()
    }

    fn private_key(&self) -> PrivateKeyDer<'static> {
        PrivateKeyDer::from_pem_file(self.device.dir.join("device.pem")).unwrap()
    }
}

struct Control {
    status: u16,
    body: serde_json::Value,
}

async fn names(lib: &Library) -> Vec<(String, Vec<String>)> {
    let mut rows: Vec<_> = lib
        .list(&ImageFilter::all())
        .await
        .unwrap()
        .iter()
        .map(|i| (i.name().to_string(), i.tags().iter().map(ToString::to_string).collect()))
        .collect();
    rows.sort();
    rows
}

#[tokio::test]
async fn two_paired_libraries_sync_over_tls() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    mac.trust(&arsene);
    arsene.trust(&mac);
    let cat = mac
        .lib
        .add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[Tag::parse("funny").unwrap()], None)
        .await
        .unwrap()
        .into_image();
    let _ = arsene.lib.add(Source::bytes(png(2), None), ImageName::parse("dog").unwrap(), &[], None).await.unwrap();

    let report = arsene.lib.pull_from(&arsene.to(&mac)).await.unwrap();
    assert_eq!(report.files, 1);
    mac.lib.pull_from(&mac.to(&arsene)).await.unwrap();
    assert_eq!(names(&mac.lib).await, names(&arsene.lib).await);

    let _ = arsene.lib.rename(cat.hash(), ImageName::parse("grumpy").unwrap()).await.unwrap();
    mac.lib.pull_from(&mac.to(&arsene)).await.unwrap();
    assert!(names(&mac.lib).await.iter().any(|(n, _)| n == "grumpy"));

    let to_mac = arsene.to(&mac);
    assert!(to_mac.file(cat.hash()).await.unwrap().is_some());
    let unknown = "0".repeat(64).parse().unwrap();
    assert!(to_mac.file(&unknown).await.unwrap().is_none());
}

#[tokio::test]
async fn unpaired_devices_are_refused_both_ways() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    arsene.trust(&mac);

    let err = arsene.lib.pull_from(&arsene.to(&mac)).await.unwrap_err();
    let refusal = err.to_string();
    assert!(
        refusal.contains(&arsene.fingerprint().short()) && refusal.contains("pair the two devices first"),
        "{refusal}"
    );
    assert!(!refusal.contains("answered 403"), "{refusal}");
    let err = mac.lib.pull_from(&mac.to(&arsene)).await.unwrap_err();
    assert!(err.to_string().contains("isn't paired with this one; pair the two devices first"), "{err}");

    mac.trust(&arsene);
    arsene.lib.pull_from(&arsene.to(&mac)).await.unwrap();
    assert!(mac.device.paired.remove(arsene.fingerprint()).unwrap());
    let err = arsene.lib.pull_from(&arsene.to(&mac)).await.unwrap_err();
    assert!(err.to_string().contains("pair the two devices first"), "{err}");
}

#[tokio::test]
async fn a_stolen_certificate_without_its_key_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let thief = Node::start(&tmp.path().join("thief")).await;
    mac.trust(&arsene);

    assert!(hello(&mac.address, arsene.cert(), arsene.private_key()).await.starts_with("HTTP/1.1 200"));
    assert!(hello(&mac.address, thief.cert(), thief.private_key()).await.starts_with("HTTP/1.1 403"));
    let reply = hello(&mac.address, arsene.cert(), thief.private_key()).await;
    assert!(!reply.starts_with("HTTP"), "{reply}");
}

#[tokio::test]
async fn pairing_with_the_code_lets_both_devices_sync() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    let code = mac.window().await;
    let port = arsene.address.parse::<std::net::SocketAddr>().unwrap().port();
    assert_ne!(port, 7879);
    let them = pair_with(&mac.address, &arsene.device, code, Some(port)).await.unwrap();
    assert_eq!(them.fingerprint, mac.fingerprint());
    let kept = mac.device.paired.find(&arsene.fingerprint().to_string()[..8]).unwrap().unwrap();
    assert_eq!(kept.address.as_deref(), Some(arsene.address.as_str()));

    arsene.lib.pull_from(&arsene.to(&mac)).await.unwrap();
    mac.lib.pull_from(&mac.to(&arsene)).await.unwrap();
    assert_eq!(names(&arsene.lib).await, names(&mac.lib).await);
}

#[tokio::test]
async fn wrong_codes_fail_and_the_third_closes_the_window() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let code = mac.window().await;
    let wrong = if code.to_string() == "000 000" { "111111" } else { "000000" }.parse().unwrap();

    for last in [false, false, true] {
        let err = pair_with(&mac.address, &arsene.device, wrong, None).await.unwrap_err().to_string();
        assert!(err.contains("didn't match") && err.contains("last try") == last, "{err}");
    }
    let err = pair_with(&mac.address, &arsene.device, code, None).await.unwrap_err().to_string();
    assert!(err.contains("isn't waiting to pair"), "{err}");
    assert!(mac.device.paired.list().unwrap().is_empty() && arsene.device.paired.list().unwrap().is_empty());
}

#[tokio::test]
async fn a_named_device_is_reached_only_at_its_own_certificate() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let other = Node::start(&tmp.path().join("other")).await;
    mac.trust(&arsene);
    mac.trust(&other);
    other.trust(&mac);

    let name = arsene.device.key.name().to_owned();
    assert!(mac.device.paired.find(&name).unwrap_err().to_string().contains("matches 2 devices"));
    let hex = arsene.fingerprint().to_string();
    let found = mac.device.paired.find(&hex[..6]).unwrap().unwrap();
    assert_eq!(found.fingerprint, arsene.fingerprint());

    mac.device.paired.set_address(arsene.fingerprint(), &other.address).unwrap();
    let stale = mac.device.paired.find(&hex[..6]).unwrap().unwrap();
    let peer = HttpPeer::connect_pinned(&stale.address.unwrap(), &mac.device, stale.fingerprint).unwrap();
    let err = mac.lib.pull_from(&peer).await.unwrap_err().to_string();
    assert!(err.contains("isn't the one you named; its address may have changed"), "{err}");
    mac.lib.pull_from(&mac.to(&other)).await.unwrap();
}

async fn hello(address: &str, cert: CertificateDer<'static>, key: PrivateKeyDer<'static>) -> String {
    let provider = Arc::new(aws_lc_rs::default_provider());
    let signer = provider.key_provider.load_private_key(key).unwrap();
    let shown = Arc::new(CertifiedKey::new(vec![cert], signer));
    let config = ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&TLS13])
        .unwrap()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(AnyServer(provider)))
        .with_client_cert_resolver(Arc::new(Show(shown)));
    let tcp = tokio::net::TcpStream::connect(address).await.unwrap();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
    let Ok(mut tls) = connector.connect(ServerName::try_from("kura").unwrap(), tcp).await else {
        return String::new();
    };
    let _ = tls.write_all(b"GET /sync/hello HTTP/1.1\r\nhost: kura\r\nconnection: close\r\n\r\n").await;
    let mut reply = Vec::new();
    let _ = tls.read_to_end(&mut reply).await;
    String::from_utf8_lossy(&reply).into_owned()
}

#[derive(Debug)]
struct AnyServer(Arc<CryptoProvider>);

impl ServerCertVerifier for AnyServer {
    fn verify_server_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}

#[derive(Debug)]
struct Show(Arc<CertifiedKey>);

impl ResolvesClientCert for Show {
    fn resolve(&self, _: &[&[u8]], _: &[SignatureScheme]) -> Option<Arc<CertifiedKey>> {
        Some(self.0.clone())
    }

    fn has_certs(&self) -> bool {
        true
    }
}

#[tokio::test]
async fn sync_now_over_the_control_socket_answers_after_the_round() {
    use reqwest::Method;
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start_syncing(&tmp.path().join("arsene"), Duration::from_secs(3600)).await;
    mac.trust(&arsene);
    arsene.trust(&mac);
    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    let now = arsene.control(Method::POST, "/sync/now", None).await;
    assert_eq!(now.status, 200, "{}", now.body);
    let [one] = now.body["paired"].as_array().unwrap().as_slice() else { panic!("{}", now.body) };
    assert_eq!(one["fingerprint"], mac.fingerprint().to_string());
    assert!(one["last_synced"].is_string() && one["last_error"].is_null(), "{one}");
    assert_eq!(names(&arsene.lib).await, names(&mac.lib).await, "it answered before the pull was done");
}

async fn rows(node: &Node) -> Vec<serde_json::Value> {
    let listed = node.control(reqwest::Method::GET, "/sync/devices", None).await;
    assert_eq!(listed.status, 200, "{}", listed.body);
    listed.body["paired"].as_array().unwrap().clone()
}

#[tokio::test]
async fn removing_a_code_pair_blocks_it_until_it_is_paired_with_a_code_again() {
    use reqwest::Method;
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let code = mac.window().await;
    pair_with(&mac.address, &arsene.device, code, None).await.unwrap();
    assert!(arsene.device.paired.trusts(mac.fingerprint()).unwrap());

    let gone = format!("/sync/devices/{}", mac.fingerprint());
    assert_eq!(arsene.control(Method::DELETE, &gone, None).await.status, 204);
    assert!(!arsene.device.paired.trusts(mac.fingerprint()).unwrap());
    let blocked = arsene.device.blocked.list().unwrap();
    assert_eq!((blocked.len(), blocked[0].fingerprint), (1, mac.fingerprint()));
    let [row] = rows(&arsene).await.try_into().unwrap();
    assert_eq!(row["blocked"], true);

    let code = mac.window().await;
    pair_with(&mac.address, &arsene.device, code, None).await.unwrap();
    assert!(arsene.device.blocked.list().unwrap().is_empty());
    assert!(arsene.device.paired.trusts(mac.fingerprint()).unwrap());
}
