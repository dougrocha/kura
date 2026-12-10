use std::{
    future::Future,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use futures::future::BoxFuture;
use jiff::Timestamp;
use kura_core::{ConfigFile, ImageFilter, ImageName, Library, LibraryPaths, Peer, Source, Tag};
use kura_server::{
    HttpPeer,
    device::{Device, Fingerprint, PairedDevice},
    pair::{Code, open_window, pair_with},
    sync::{Context, SyncEvent, SyncStatus, Syncing, keep_in_sync, start},
    tailnet::{Link, Node as TsNode, NodeId, Tailnet, Tailscale, UserId},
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

/// A Tailscale that says what the test tells it. Test addresses are on loopback, so
/// "an address a tailnet hands out" is a loopback address, unless the test says otherwise.
#[derive(Clone)]
struct Fake(Arc<std::sync::Mutex<FakeState>>);

struct FakeState {
    me: TsNode,
    peers: Vec<TsNode>,
    /// Why Tailscale isn't running, when it isn't.
    off: Option<String>,
    /// Whether peers' addresses count as tailnet addresses (condition 4).
    in_range: bool,
    status_calls: usize,
}

impl Fake {
    fn new(me: &TsNode, peers: &[TsNode]) -> Self {
        let state = FakeState { me: me.clone(), peers: peers.to_vec(), off: None, in_range: true, status_calls: 0 };
        Self(Arc::new(std::sync::Mutex::new(state)))
    }

    /// A Tailscale that isn't there.
    fn off() -> Self {
        let fake = Self::new(&ts_node(1, "nobody"), &[]);
        fake.state().off = Some("Tailscale isn't installed".into());
        fake
    }

    fn state(&self) -> std::sync::MutexGuard<'_, FakeState> {
        self.0.lock().unwrap()
    }

    fn peer(&self, name: &str, change: impl FnOnce(&mut TsNode)) {
        change(self.state().peers.iter_mut().find(|p| p.name == name).expect("no such peer"));
    }
}

impl Tailscale for Fake {
    fn status(&self) -> BoxFuture<'_, Tailnet> {
        Box::pin(async move {
            let mut state = self.state();
            state.status_calls += 1;
            match &state.off {
                Some(why) => Tailnet::Off { why: why.clone(), installed: false },
                None => Tailnet::Running {
                    me: state.me.clone(),
                    login: "me@example.com".into(),
                    peers: state.peers.clone(),
                },
            }
        })
    }

    fn whois(&self, ip: IpAddr) -> BoxFuture<'_, Option<TsNode>> {
        Box::pin(async move {
            let state = self.state();
            state.peers.iter().chain([&state.me]).find(|n| n.ips.contains(&ip)).cloned()
        })
    }

    fn is_tailnet_ip(&self, _: IpAddr) -> bool {
        self.state().in_range
    }
}

/// A node of the fake tailnet, at 127.0.0.`n`, signed in as user 1.
fn ts_node(n: u8, name: &str) -> TsNode {
    TsNode {
        id: NodeId(format!("node{n}")),
        user: UserId(1),
        name: name.into(),
        ips: vec![IpAddr::V4(Ipv4Addr::new(127, 0, 0, n))],
        tagged: false,
        online: true,
    }
}

/// Whether this machine answers on 127.0.0.2 to 127.0.0.9, where the tailnet
/// tests put their devices. Linux answers on all of 127.0.0.0/8; macOS only on
/// 127.0.0.1 until `just loopback` adds the rest, so there those tests skip.
fn loopback_aliases() -> bool {
    if cfg!(target_os = "macos") && std::net::TcpListener::bind("127.0.0.9:0").is_err() {
        eprintln!("skipped: 127.0.0.2-9 aren't on lo0; run `just loopback` to run this test");
        return false;
    }
    true
}

/// A port that is free on 127.0.0.2 to 127.0.0.9: the tailnet dials every peer on its own port.
fn shared_port() -> u16 {
    loop {
        let port = std::net::TcpListener::bind("127.0.0.2:0").unwrap().local_addr().unwrap().port();
        if (3..10).all(|n| std::net::TcpListener::bind((Ipv4Addr::new(127, 0, 0, n), port)).is_ok()) {
            return port;
        }
    }
}

/// A library with its own device, serving sync on a free local port.
struct Node {
    lib: Library,
    device: Arc<Device>,
    address: String,
    /// The control socket.
    control: PathBuf,
    /// The node's sync, which pulls from its paired devices by itself only when started with `start`.
    syncing: Option<Syncing>,
    /// Its view of the tailnet, and the settings file `sync.tailscale` is in.
    tailscale: Fake,
    settings: ConfigFile,
}

impl Node {
    async fn start(root: &Path) -> Self {
        let (paths, link, tailscale, settings) = Self::open(root, Fake::off());
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let lib = Library::open(paths).await.unwrap();
        let local = "127.0.0.1:0".parse().unwrap();
        let server = kura_server::sync::listen(local, device.clone(), lib.clone(), None, link).await.unwrap();
        Self {
            lib,
            device,
            address: server.address.to_string(),
            control: server.control.clone(),
            syncing: Some(server),
            tailscale,
            settings,
        }
    }

    /// Like [`Node::start`], but also pulling from paired devices every `every`.
    async fn start_syncing(root: &Path, every: Duration) -> Self {
        Self::start_on("127.0.0.1:0".parse().unwrap(), root, Fake::off(), every).await
    }

    /// A node `me` of a tailnet with `others`, pulling every `every`, listening on `me`'s address at `port`.
    async fn on_tailnet(root: &Path, me: &TsNode, others: &[TsNode], port: u16, every: Duration) -> Self {
        let local = SocketAddr::new(me.ips[0], port);
        Self::start_on(local, root, Fake::new(me, others), every).await
    }

    async fn start_on(local: SocketAddr, root: &Path, fake: Fake, every: Duration) -> Self {
        let (paths, link, tailscale, settings) = Self::open(root, fake);
        let device_dir = paths.device.clone();
        // A node restarted on the folder and port it just left has to wait for the old one to go.
        let mut tries = 0;
        let (lib, syncing) = loop {
            let started = async {
                let lib = Library::open(paths.clone()).await?;
                let syncing = start(lib.clone(), &device_dir, local, every, link.clone()).await?;
                Ok::<_, kura_core::Error>((lib, syncing))
            };
            match started.await {
                Ok(started) => break started,
                Err(_) if tries < 50 => {
                    tries += 1;
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
                Err(e) => panic!("{e}"),
            }
        };
        Self {
            lib,
            device: syncing.device().clone(),
            address: syncing.address.to_string(),
            control: syncing.control.clone(),
            syncing: Some(syncing),
            tailscale,
            settings,
        }
    }

    fn open(root: &Path, fake: Fake) -> (LibraryPaths, Link, Fake, ConfigFile) {
        let settings = ConfigFile::at(root.join("config.toml"));
        let link = Link::new(fake.clone(), settings.clone());
        (LibraryPaths::under(root), link, fake, settings)
    }

    /// Stops this node, as quitting does, and gives its folder back.
    fn stop(self) {
        drop(self.syncing);
    }

    fn events(&self) -> tokio::sync::broadcast::Receiver<SyncEvent> {
        self.syncing.as_ref().unwrap().status().events()
    }

    /// The next event the pull loop reports, which has to come soon.
    async fn next_event(&mut self) -> Option<SyncEvent> {
        let syncing = self.syncing.as_mut().unwrap();
        tokio::time::timeout(Duration::from_secs(5), syncing.next_event()).await.expect("no event in 5 s")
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

    /// A pairing code from this node's server, asked for the way `kura sync pair` does.
    async fn window(&self) -> Code {
        open_window(&self.device.dir).await.unwrap().code.parse().unwrap()
    }

    /// A request on this node's control socket, the way the Mac app makes it.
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

/// Whether `check` comes true within `timeout`, asking every 20 ms.
async fn eventually<Fut: Future<Output = bool>>(timeout: Duration, mut check: impl FnMut() -> Fut) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        if check().await {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Waits for events from `events` until `lib` shows `name`; the first `Synced` seen is returned.
async fn synced_until_it_shows(
    events: &mut tokio::sync::broadcast::Receiver<SyncEvent>,
    lib: &Library,
    name: &str,
) -> Option<SyncEvent> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut first = None;
    while !names(lib).await.iter().any(|(n, _)| n == name) {
        match tokio::time::timeout_at(deadline, events.recv()).await {
            Ok(Ok(event @ SyncEvent::Synced { .. })) => first = first.or(Some(event)),
            Ok(Ok(_) | Err(_)) => {}
            Err(_) => return None,
        }
    }
    first
}

#[tokio::test]
async fn paired_devices_keep_each_other_in_sync_by_themselves() {
    let tmp = tempfile::tempdir().unwrap();
    let every = Duration::from_millis(100);
    let mac = Node::start_syncing(&tmp.path().join("mac"), every).await;
    let arsene = Node::start_syncing(&tmp.path().join("arsene"), every).await;
    mac.trust(&arsene);
    arsene.trust(&mac);
    let (mut to_mac, mut to_arsene) = (mac.events(), arsene.events());

    let cat = mac
        .lib
        .add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None)
        .await
        .unwrap()
        .into_image();
    let event = synced_until_it_shows(&mut to_arsene, &arsene.lib, "cat").await;
    let Some(SyncEvent::Synced { device, edits, files }) = event else { panic!("arsene never got the cat: {event:?}") };
    assert_eq!(device, mac.device.key.name());
    assert!(edits > 0 && files == 1, "{edits} edit(s), {files} file(s)");

    let _ = arsene.lib.rename(cat.hash(), ImageName::parse("grumpy").unwrap()).await.unwrap();
    let event = synced_until_it_shows(&mut to_mac, &mac.lib, "grumpy").await;
    assert!(
        matches!(&event, Some(SyncEvent::Synced { device, .. }) if device == arsene.device.key.name()),
        "the mac never got the new name: {event:?}"
    );
}

#[tokio::test]
async fn unpaired_devices_are_refused_both_ways() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    arsene.trust(&mac);

    // The mac never paired with arsene: it refuses arsene's requests...
    let err = arsene.lib.pull_from(&arsene.to(&mac)).await.unwrap_err();
    let refusal = err.to_string();
    assert!(
        refusal.contains(&arsene.fingerprint().short()) && refusal.contains("pair the two devices first"),
        "{refusal}"
    );
    assert!(!refusal.contains("answered 403"), "{refusal}");
    // ...and won't send its own to arsene.
    let err = mac.lib.pull_from(&mac.to(&arsene)).await.unwrap_err();
    assert!(err.to_string().contains("isn't paired with this one"), "{err}");

    // Unpairing takes effect on a server that's already running.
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

    // The raw client below gets an answer when it shows a real certificate and key...
    assert!(hello(&mac.address, arsene.cert(), arsene.private_key()).await.starts_with("HTTP/1.1 200"));
    assert!(hello(&mac.address, thief.cert(), thief.private_key()).await.starts_with("HTTP/1.1 403"));
    // ...but none with arsene's certificate and the thief's key.
    let reply = hello(&mac.address, arsene.cert(), thief.private_key()).await;
    assert!(!reply.starts_with("HTTP"), "{reply}");
}

#[tokio::test]
async fn pairing_with_the_code_lets_both_devices_sync() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    // arsene listens on a port of its own and says so, so the mac records where it really is.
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

    // Every test device shares this machine's host name, so only the fingerprint tells them apart.
    let name = arsene.device.key.name().to_owned();
    assert!(mac.device.paired.find(&name).unwrap_err().to_string().contains("matches 2 devices"));
    let hex = arsene.fingerprint().to_string();
    let found = mac.device.paired.find(&hex[..6]).unwrap().unwrap();
    assert_eq!(found.fingerprint, arsene.fingerprint());

    // The address kept for arsene now answers as the other device: refused, though it is paired too.
    mac.device.paired.set_address(arsene.fingerprint(), &other.address).unwrap();
    let stale = mac.device.paired.find(&hex[..6]).unwrap().unwrap();
    let peer = HttpPeer::connect_pinned(&stale.address.unwrap(), &mac.device, stale.fingerprint).unwrap();
    let err = mac.lib.pull_from(&peer).await.unwrap_err().to_string();
    assert!(err.contains("isn't the one you named"), "{err}");
    // By address alone, any paired device will do.
    mac.lib.pull_from(&mac.to(&other)).await.unwrap();
}

#[tokio::test]
async fn a_bad_address_or_a_dead_peer_is_a_sync_error() {
    let tmp = tempfile::tempdir().unwrap();
    let device = Device::open(tmp.path()).unwrap();
    for bad in ["http://arsene", "arsene/sync", "not an address", ""] {
        assert!(HttpPeer::connect(bad, &device).is_err(), "{bad}");
    }
    let lib = Library::open(LibraryPaths::under(tmp.path().join("lib"))).await.unwrap();
    let err = lib.pull_from(&HttpPeer::connect("127.0.0.1:9", &device).unwrap()).await.unwrap_err();
    assert_eq!(err.code(), "sync_failed");
}

/// `GET /sync/hello` from a bare TLS client that shows `cert` but signs with
/// `key`, which Kura's own client would refuse to do. The reply, or nothing.
async fn hello(address: &str, cert: CertificateDer<'static>, key: PrivateKeyDer<'static>) -> String {
    hello_from(None, address, cert, key).await
}

/// Like [`hello`], from the local address `source`, as a device on the tailnet would come.
async fn hello_from(
    source: Option<IpAddr>,
    address: &str,
    cert: CertificateDer<'static>,
    key: PrivateKeyDer<'static>,
) -> String {
    let provider = Arc::new(aws_lc_rs::default_provider());
    let signer = provider.key_provider.load_private_key(key).unwrap();
    let shown = Arc::new(CertifiedKey::new(vec![cert], signer));
    let config = ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&TLS13])
        .unwrap()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(AnyServer(provider)))
        .with_client_cert_resolver(Arc::new(Show(shown)));
    let socket = tokio::net::TcpSocket::new_v4().unwrap();
    if let Some(source) = source {
        socket.bind(SocketAddr::new(source, 0)).unwrap();
    }
    let tcp = socket.connect(address.parse().unwrap()).await.unwrap();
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
async fn the_control_socket_says_which_device_this_is() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;

    let this = mac.control(reqwest::Method::GET, "/sync/device", None).await;
    assert_eq!(this.status, 200);
    assert_eq!(this.body["name"], mac.device.key.name());
    assert_eq!(this.body["fingerprint"], mac.fingerprint().to_string());
    assert_eq!(this.body["short"], mac.fingerprint().short());

    let unknown = mac.control(reqwest::Method::GET, "/sync/nothing", None).await;
    assert_eq!((unknown.status, unknown.body["message"].is_string()), (404, true));
}

#[tokio::test]
async fn devices_pair_and_unpair_through_the_control_socket() {
    use reqwest::Method;
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;

    let window = mac.control(Method::POST, "/sync/pairing", None).await;
    assert_eq!((window.status, window.body["seconds"].as_u64()), (200, Some(120)));
    // The code is typed with its space, as it is shown.
    let pair = serde_json::json!({ "address": mac.address, "code": window.body["code"] });
    let paired = arsene.control(Method::POST, "/sync/pair", Some(pair)).await;
    assert_eq!(paired.status, 200, "{}", paired.body);
    assert_eq!(paired.body["fingerprint"], mac.fingerprint().to_string());

    let listed = arsene.control(Method::GET, "/sync/devices", None).await;
    let [one] = listed.body["paired"].as_array().unwrap().as_slice() else { panic!("{}", listed.body) };
    assert_eq!(one["fingerprint"], mac.fingerprint().to_string());
    assert_eq!(one["address"], mac.address);
    assert!(one["paired_at"].is_string() && one["last_synced"].is_null() && one["last_error"].is_null());
    let listed = mac.control(Method::GET, "/sync/devices", None).await;
    assert_eq!(listed.body["paired"][0]["fingerprint"], arsene.fingerprint().to_string());

    let gone = format!("/sync/devices/{}", mac.fingerprint());
    assert_eq!(arsene.control(Method::DELETE, &gone, None).await.status, 204);
    assert_eq!(arsene.control(Method::DELETE, &gone, None).await.status, 404);
    assert_eq!(arsene.control(Method::DELETE, "/sync/devices/nope", None).await.status, 400);
    let listed = arsene.control(Method::GET, "/sync/devices", None).await;
    // It is out, and stays out, so it is listed as removed.
    let [removed] = listed.body["paired"].as_array().unwrap().as_slice() else { panic!("{}", listed.body) };
    assert_eq!((removed["blocked"].as_bool(), removed["trust"].as_array().map(Vec::len)), (Some(true), Some(0)));
}

#[tokio::test]
async fn a_wrong_code_over_the_control_socket_is_a_conflict() {
    use reqwest::Method;
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    let code = mac.window().await;
    let wrong = if code.to_string() == "000 000" { "111111" } else { "000000" };

    let pair = |address: &str, code: &str| Some(serde_json::json!({ "address": address, "code": code }));
    let refused = arsene.control(Method::POST, "/sync/pair", pair(&mac.address, wrong)).await;
    assert_eq!(refused.status, 409);
    assert!(refused.body["message"].as_str().unwrap().contains("didn't match"), "{}", refused.body);
    assert_eq!(arsene.control(Method::POST, "/sync/pair", pair(&mac.address, "12")).await.status, 400);
    assert_eq!(arsene.control(Method::POST, "/sync/pair", pair("not an address", wrong)).await.status, 400);
    assert_eq!(arsene.control(Method::POST, "/sync/pair", Some(serde_json::json!({}))).await.status, 400);
    assert!(arsene.device.paired.list().unwrap().is_empty());
}

#[tokio::test]
async fn sync_now_pulls_at_once_and_the_status_shows_it() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let arsene = Node::start(&tmp.path().join("arsene")).await;
    mac.trust(&arsene);
    arsene.trust(&mac);
    // A round an hour from now: only the first, and the one `/sync/now` asks for, happen in this test.
    let status = SyncStatus::default();
    let link = Link::new(Fake::off(), arsene.settings.clone());
    let ctx = Context::new(arsene.device.clone(), link, status.clone(), None);
    let looping = tokio::spawn(keep_in_sync(arsene.lib.clone(), ctx, Duration::from_secs(3600)));
    let first = eventually(Duration::from_secs(3), || async { status.of(mac.fingerprint()).last_synced.is_some() });
    assert!(first.await, "the first round never finished");

    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();
    assert!(arsene.lib.list(&ImageFilter::all()).await.unwrap().is_empty());
    status.sync_now().await.unwrap();
    assert_eq!(names(&arsene.lib).await, names(&mac.lib).await, "sync now answered before its round was done");
    looping.abort();
}

#[tokio::test]
async fn sync_now_over_the_control_socket_answers_after_the_round() {
    use reqwest::Method;
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    // A round an hour from now: only the first, and the one `/sync/now` asks for, happen in this test.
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

#[tokio::test]
async fn sync_now_with_no_pull_loop_fails_at_once() {
    use reqwest::Method;
    let tmp = tempfile::tempdir().unwrap();
    let arsene = Node::start(&tmp.path().join("arsene")).await;

    let started = Instant::now();
    let now = arsene.control(Method::POST, "/sync/now", None).await;
    assert_eq!((now.status, now.body["code"].as_str()), (503, Some("sync_not_running")), "{}", now.body);
    assert!(started.elapsed() < Duration::from_secs(5), "it waited for a round nobody runs");
}

#[tokio::test]
async fn a_device_that_works_again_is_reported_as_recovered() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let mut arsene = Node::start_syncing(&tmp.path().join("arsene"), Duration::from_secs(3600)).await;
    // The mac doesn't trust arsene yet, so it refuses the pull.
    arsene.trust(&mac);
    let status = arsene.syncing.as_ref().unwrap().status().clone();
    status.sync_now().await.unwrap();
    let event = arsene.next_event().await;
    assert!(matches!(event, Some(SyncEvent::Failing { unreachable: false, .. })), "{event:?}");

    mac.trust(&arsene);
    status.sync_now().await.unwrap();
    assert_eq!(arsene.next_event().await, Some(SyncEvent::Recovered { device: mac.device.key.name().to_owned() }));
}

// Tailscale: devices signed in as you find and trust each other with no code.

const EVERY: Duration = Duration::from_millis(100);

/// Two devices of the same user on a fake tailnet, `arsene` at 127.0.0.2 and `macbook`
/// at 127.0.0.3, each pulling from the other, with nothing paired.
struct Pair {
    tmp: tempfile::TempDir,
    port: u16,
    arsene_ts: TsNode,
    macbook_ts: TsNode,
    arsene: Node,
    macbook: Node,
}

impl Pair {
    async fn start() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let (arsene_ts, macbook_ts, port) = (ts_node(2, "arsene"), ts_node(3, "macbook"), shared_port());
        let arsene =
            Node::on_tailnet(&tmp.path().join("arsene"), &arsene_ts, std::slice::from_ref(&macbook_ts), port, EVERY)
                .await;
        let macbook =
            Node::on_tailnet(&tmp.path().join("macbook"), &macbook_ts, std::slice::from_ref(&arsene_ts), port, EVERY)
                .await;
        Self { tmp, port, arsene_ts, macbook_ts, arsene, macbook }
    }

    /// The macbook again, as after quitting and opening Kura.
    async fn restart_macbook(&mut self) {
        let placeholder = Node::start(&self.tmp.path().join("placeholder")).await;
        std::mem::replace(&mut self.macbook, placeholder).stop();
        let (me, others) = (&self.macbook_ts, [self.arsene_ts.clone()]);
        self.macbook = Node::on_tailnet(&self.tmp.path().join("macbook"), me, &others, self.port, EVERY).await;
    }
}

async fn add(node: &Node, name: &str, seed: u8) {
    let _ = node.lib.add(Source::bytes(png(seed), None), ImageName::parse(name).unwrap(), &[], None).await.unwrap();
}

async fn has(node: &Node, name: &str) -> bool {
    names(&node.lib).await.iter().any(|(n, _)| n == name)
}

/// Waits until both devices have finished a round that started after now, so
/// whatever changed before it has been seen by both.
async fn settle(pair: &Pair) {
    round(&pair.macbook).await;
    round(&pair.arsene).await;
}

/// Asks `node` for a round and waits for it.
async fn round(node: &Node) {
    node.syncing.as_ref().unwrap().status().sync_now().await.unwrap();
}

/// The device rows `node` lists.
async fn rows(node: &Node) -> Vec<serde_json::Value> {
    let listed = node.control(reqwest::Method::GET, "/sync/devices", None).await;
    assert_eq!(listed.status, 200, "{}", listed.body);
    listed.body["paired"].as_array().unwrap().clone()
}

#[tokio::test]
async fn devices_signed_in_as_you_sync_with_no_code_and_say_so_once() {
    if !loopback_aliases() {
        return;
    }
    let tmp = tempfile::tempdir().unwrap();
    let (arsene_ts, macbook_ts, port) = (ts_node(2, "arsene"), ts_node(3, "macbook"), shared_port());
    let arsene =
        Node::on_tailnet(&tmp.path().join("arsene"), &arsene_ts, std::slice::from_ref(&macbook_ts), port, EVERY).await;
    add(&arsene, "cat", 1).await;
    let mut macbook = Node::on_tailnet(&tmp.path().join("macbook"), &macbook_ts, &[arsene_ts], port, EVERY).await;

    assert_eq!(macbook.next_event().await, Some(SyncEvent::Joined { device: "arsene".into() }));
    let first = macbook.next_event().await;
    assert!(matches!(first, Some(SyncEvent::Synced { ref device, files: 1, .. }) if device == "arsene"), "{first:?}");
    assert_eq!(names(&macbook.lib).await, names(&arsene.lib).await);
    // Nothing was paired or blocked: Tailscale vouches each time, and Kura keeps no record of it.
    for node in [&arsene, &macbook] {
        assert!(node.device.paired.list().unwrap().is_empty() && node.device.blocked.list().unwrap().is_empty());
        assert!(!node.device.dir.join("paired.json").exists() && !node.device.dir.join("blocked.json").exists());
    }

    // Later changes arrive without another Joined.
    add(&arsene, "dog", 2).await;
    let next = macbook.next_event().await;
    assert!(matches!(next, Some(SyncEvent::Synced { files: 1, .. })), "{next:?}");

    let [row] = rows(&macbook).await.try_into().unwrap();
    assert_eq!(row["name"], "arsene");
    assert_eq!(row["fingerprint"], arsene.fingerprint().to_string());
    assert_eq!(row["trust"], serde_json::json!(["tailnet"]));
    assert_eq!((row["blocked"].as_bool(), row["paired_at"].is_null()), (Some(false), true));
    assert_eq!(row["address"], format!("127.0.0.2:{port}"));
    assert!(row["last_synced"].is_string() && row["last_error"].is_null(), "{row}");

    let this = macbook.control(reqwest::Method::GET, "/sync/device", None).await;
    assert_eq!(this.body["port"], port);
    assert_eq!(
        this.body["tailscale"],
        serde_json::json!({
            "enabled": true, "login": "me@example.com", "name": "macbook",
            "address": format!("macbook:{port}"), "ips": ["127.0.0.3"]
        })
    );
}

#[tokio::test]
async fn a_removed_device_stays_removed_across_rounds_and_restarts_until_synced_again() {
    if !loopback_aliases() {
        return;
    }
    use reqwest::Method;
    let mut pair = Pair::start().await;
    add(&pair.arsene, "cat", 1).await;
    settle(&pair).await;
    assert!(has(&pair.macbook, "cat").await);

    let gone = format!("/sync/devices/{}", pair.arsene.fingerprint());
    assert_eq!(pair.macbook.control(Method::DELETE, &gone, None).await.status, 204);
    let [row] = rows(&pair.macbook).await.try_into().unwrap();
    assert_eq!((row["blocked"].as_bool(), row["name"].as_str()), (Some(true), Some("arsene")), "{row}");
    assert_eq!(row["trust"], serde_json::json!([]));
    let blocked = pair.macbook.device.blocked.list().unwrap();
    assert_eq!(blocked.len(), 1);
    assert_eq!(blocked[0].node, Some(pair.arsene_ts.id.clone()), "the node is blocked too, for a reinstall");

    // Rounds go by, and neither device gets the other's new images.
    settle(&pair).await;
    add(&pair.arsene, "dog", 2).await;
    add(&pair.macbook, "fish", 3).await;
    for _ in 0..3 {
        round(&pair.macbook).await;
        round(&pair.arsene).await;
    }
    assert!(!has(&pair.macbook, "dog").await && !has(&pair.arsene, "fish").await);
    let arsene_view = rows(&pair.arsene).await;
    let why = arsene_view[0]["last_error"].as_str().unwrap_or_default().to_owned();
    assert!(why.contains("pair the two devices first"), "arsene was told: {arsene_view:?}");

    // Quitting and opening Kura doesn't bring it back.
    pair.restart_macbook().await;
    round(&pair.macbook).await;
    round(&pair.arsene).await;
    assert!(!has(&pair.macbook, "dog").await && !has(&pair.arsene, "fish").await);
    assert_eq!(rows(&pair.macbook).await.len(), 1);

    // Sync Again needs no code for a device of yours on Tailscale.
    let again = serde_json::json!({ "address": "arsene" });
    let synced = pair.macbook.control(Method::POST, "/sync/pair", Some(again)).await;
    assert_eq!(synced.status, 200, "{}", synced.body);
    assert_eq!(synced.body["fingerprint"], pair.arsene.fingerprint().to_string());
    assert!(pair.macbook.device.blocked.list().unwrap().is_empty());
    // Arsene backed off while it was refused, so it is asked to go now.
    settle(&pair).await;
    assert!(has(&pair.macbook, "dog").await && has(&pair.arsene, "fish").await);
}

#[tokio::test]
async fn a_device_that_changes_login_is_refused_at_its_next_connection_on_every_route() {
    if !loopback_aliases() {
        return;
    }
    let pair = Pair::start().await;
    add(&pair.arsene, "cat", 1).await;
    settle(&pair).await;
    assert!(has(&pair.macbook, "cat").await);

    // Tailscale now says arsene is signed in as someone else.
    pair.macbook.tailscale.peer("arsene", |p| p.user = UserId(2));
    settle(&pair).await;
    add(&pair.arsene, "dog", 2).await;
    add(&pair.macbook, "fish", 3).await;
    for _ in 0..3 {
        round(&pair.macbook).await;
        round(&pair.arsene).await;
    }
    // The macbook doesn't pull from it, and refuses its pulls, though nothing was stored.
    assert!(!has(&pair.macbook, "dog").await, "macbook pulled dog");
    assert!(!has(&pair.arsene, "fish").await, "arsene pulled fish");
    let raw =
        hello_from(Some(pair.arsene_ts.ips[0]), &pair.macbook.address, pair.arsene.cert(), pair.arsene.private_key())
            .await;
    assert!(raw.starts_with("HTTP/1.1 403"), "{raw}");

    // Signed in as you again, it is trusted again, with nothing to restore.
    pair.macbook.tailscale.peer("arsene", |p| p.user = UserId(1));
    assert!(
        eventually(Duration::from_secs(5), || async {
            round(&pair.macbook).await;
            has(&pair.macbook, "dog").await
        })
        .await
    );
}

#[tokio::test]
async fn with_sync_over_tailscale_off_nothing_gets_in_through_tailscale_and_on_brings_it_back() {
    if !loopback_aliases() {
        return;
    }
    use reqwest::Method;
    let pair = Pair::start().await;
    add(&pair.arsene, "cat", 1).await;
    settle(&pair).await;
    assert!(has(&pair.macbook, "cat").await);

    let off =
        pair.macbook.control(Method::PUT, "/sync/settings", Some(serde_json::json!({ "tailscale": false }))).await;
    assert_eq!((off.status, off.body["tailscale"]["enabled"].as_bool()), (200, Some(false)), "{}", off.body);
    assert_eq!(pair.macbook.settings.get("sync.tailscale").unwrap().as_deref(), Some("false"));
    settle(&pair).await;
    add(&pair.arsene, "dog", 2).await;
    add(&pair.macbook, "fish", 3).await;
    for _ in 0..3 {
        round(&pair.macbook).await;
        round(&pair.arsene).await;
    }
    assert!(!has(&pair.macbook, "dog").await && !has(&pair.arsene, "fish").await);
    let raw =
        hello_from(Some(pair.arsene_ts.ips[0]), &pair.macbook.address, pair.arsene.cert(), pair.arsene.private_key())
            .await;
    assert!(raw.starts_with("HTTP/1.1 403"), "{raw}");
    // Off, the macbook doesn't call `tailscale status` for the rounds it skips.
    let calls = pair.macbook.tailscale.state().status_calls;
    round(&pair.macbook).await;
    assert_eq!(pair.macbook.tailscale.state().status_calls, calls);

    let on = pair.macbook.control(Method::PUT, "/sync/settings", Some(serde_json::json!({ "tailscale": true }))).await;
    assert_eq!(on.body["tailscale"]["enabled"], true);
    // The devices that were refused while it was off wait their turn, or are asked to go now.
    settle(&pair).await;
    assert!(has(&pair.macbook, "dog").await && has(&pair.arsene, "fish").await);

    let bad =
        pair.macbook.control(Method::PUT, "/sync/settings", Some(serde_json::json!({ "tailscale": "maybe" }))).await;
    assert_eq!(bad.status, 400);
}

#[tokio::test]
async fn each_of_the_eight_conditions_broken_alone_refuses() {
    if !loopback_aliases() {
        return;
    }
    let pair = Pair::start().await;
    let (macbook, arsene) = (&pair.macbook, &pair.arsene);
    let from = pair.arsene_ts.ips[0];
    let hello = || async { hello_from(Some(from), &macbook.address, arsene.cert(), arsene.private_key()).await };
    let state = || macbook.tailscale.state();
    let accepted = |reply: String| reply.starts_with("HTTP/1.1 200");
    assert!(accepted(hello().await), "the baseline is accepted");

    // 1. sync over Tailscale is on
    macbook.settings.set("sync.tailscale", "false").unwrap();
    assert!(!accepted(hello().await), "1");
    macbook.settings.unset("sync.tailscale").unwrap();
    assert!(accepted(hello().await));

    // 2. Tailscale is running
    state().off = Some("Tailscale is turned off".into());
    assert!(!accepted(hello().await), "2");
    state().off = None;
    assert!(accepted(hello().await));

    // 3. the connection came in on one of this device's Tailscale addresses
    let ips = std::mem::replace(&mut state().me.ips, vec!["127.0.0.9".parse().unwrap()]);
    assert!(!accepted(hello().await), "3");
    state().me.ips = ips;
    assert!(accepted(hello().await));

    // 4. the caller's address is one a tailnet hands out
    state().in_range = false;
    assert!(!accepted(hello().await), "4");
    state().in_range = true;
    assert!(accepted(hello().await));

    // 5. the caller is signed in as the same user
    macbook.tailscale.peer("arsene", |p| p.user = UserId(2));
    assert!(!accepted(hello().await), "5");
    macbook.tailscale.peer("arsene", |p| p.user = UserId(1));
    assert!(accepted(hello().await));

    // 6. it isn't a tagged node
    macbook.tailscale.peer("arsene", |p| p.tagged = true);
    assert!(!accepted(hello().await), "6");
    macbook.tailscale.peer("arsene", |p| p.tagged = false);
    assert!(accepted(hello().await));

    // 7. it isn't this device (another account on this machine)
    let me = state().me.id.clone();
    macbook.tailscale.peer("arsene", |p| p.id = me);
    assert!(!accepted(hello().await), "7");
    macbook.tailscale.peer("arsene", |p| p.id = pair.arsene_ts.id.clone());
    assert!(accepted(hello().await));

    // Tailscale not knowing the address at all refuses too.
    let known = state().peers.pop().unwrap();
    assert!(!accepted(hello().await), "unknown to whois");
    state().peers.push(known);
    assert!(accepted(hello().await));

    // 8. neither its certificate nor its node was removed
    let blocked = |fingerprint, node| kura_server::device::Blocked {
        fingerprint,
        node,
        name: "arsene".into(),
        at: Timestamp::now(),
    };
    macbook.device.blocked.add(blocked(arsene.fingerprint(), None)).unwrap();
    assert!(!accepted(hello().await), "8, by certificate");
    macbook.device.blocked.lift_certificate(arsene.fingerprint()).unwrap();
    assert!(accepted(hello().await));
    let other = Device::open(&pair.tmp.path().join("other")).unwrap().key.fingerprint();
    macbook.device.blocked.add(blocked(other, Some(pair.arsene_ts.id.clone()))).unwrap();
    assert!(!accepted(hello().await), "8, by node");
    macbook.device.blocked.lift_node(&pair.arsene_ts.id).unwrap();
    assert!(accepted(hello().await));
}

#[tokio::test]
async fn a_code_pair_still_syncs_with_tailscale_off_and_tailscale_adds_nothing_to_it() {
    if !loopback_aliases() {
        return;
    }
    let tmp = tempfile::tempdir().unwrap();
    let (arsene_ts, macbook_ts, port) = (ts_node(2, "arsene"), ts_node(3, "macbook"), shared_port());
    let mut arsene =
        Node::on_tailnet(&tmp.path().join("arsene"), &arsene_ts, std::slice::from_ref(&macbook_ts), port, EVERY).await;
    let macbook = Node::on_tailnet(&tmp.path().join("macbook"), &macbook_ts, &[arsene_ts], port, EVERY).await;
    // Both turned Tailscale off; they were paired with a code.
    for node in [&arsene, &macbook] {
        node.settings.set("sync.tailscale", "false").unwrap();
    }
    arsene.trust(&macbook);
    macbook.trust(&arsene);
    add(&macbook, "cat", 1).await;
    assert!(eventually(Duration::from_secs(5), || async { has(&arsene, "cat").await }).await);
    // It is trusted as a code pair only, and nobody says "joined".
    let [row] = rows(&arsene).await.try_into().unwrap();
    assert_eq!(row["trust"], serde_json::json!(["code"]), "{row}");
    while let Ok(Some(event)) =
        tokio::time::timeout(Duration::from_millis(300), arsene.syncing.as_mut().unwrap().next_event()).await
    {
        assert!(!matches!(event, SyncEvent::Joined { .. }), "{event:?}");
    }

    // With Tailscale on again it is reached that way too, still with no Joined: it was paired.
    arsene.settings.unset("sync.tailscale").unwrap();
    round(&arsene).await;
    let [row] = rows(&arsene).await.try_into().unwrap();
    assert_eq!(row["trust"], serde_json::json!(["code", "tailnet"]), "{row}");
    assert_eq!(row["address"], format!("127.0.0.3:{port}"));
    while let Ok(Some(event)) =
        tokio::time::timeout(Duration::from_millis(300), arsene.syncing.as_mut().unwrap().next_event()).await
    {
        assert!(!matches!(event, SyncEvent::Joined { .. }), "{event:?}");
    }

    // Reached over Tailscale, it is still called by its paired name, so a footer about it clears.
    let paired_name = row["name"].as_str().unwrap().to_owned();
    assert_ne!(paired_name, "macbook", "the test needs the two names to differ");
    add(&macbook, "dog", 2).await;
    round(&arsene).await;
    let mut synced = None;
    while let Ok(Some(event)) =
        tokio::time::timeout(Duration::from_millis(300), arsene.syncing.as_mut().unwrap().next_event()).await
    {
        if let SyncEvent::Synced { device, .. } = event {
            synced = Some(device);
        }
    }
    assert_eq!(synced, Some(paired_name));
}

#[tokio::test]
async fn a_node_without_kura_on_the_tailnet_is_left_alone_quietly() {
    if !loopback_aliases() {
        return;
    }
    let tmp = tempfile::tempdir().unwrap();
    let (arsene_ts, macbook_ts, iphone, port) =
        (ts_node(2, "arsene"), ts_node(3, "macbook"), ts_node(4, "iphone"), shared_port());
    let _arsene =
        Node::on_tailnet(&tmp.path().join("arsene"), &arsene_ts, std::slice::from_ref(&macbook_ts), port, EVERY).await;
    let mut macbook =
        Node::on_tailnet(&tmp.path().join("macbook"), &macbook_ts, &[iphone, arsene_ts], port, EVERY).await;

    assert_eq!(macbook.next_event().await, Some(SyncEvent::Joined { device: "arsene".into() }));
    for _ in 0..3 {
        round(&macbook).await;
    }
    while let Ok(Some(event)) =
        tokio::time::timeout(Duration::from_millis(300), macbook.syncing.as_mut().unwrap().next_event()).await
    {
        assert!(!matches!(event, SyncEvent::Failing { .. }), "{event:?}");
    }
    let listed = rows(&macbook).await;
    assert_eq!(listed.len(), 1, "{listed:?}");
}

#[tokio::test]
async fn syncing_again_without_a_code_works_only_for_your_own_devices() {
    if !loopback_aliases() {
        return;
    }
    use reqwest::Method;
    let pair = Pair::start().await;
    let mut stranger = ts_node(5, "stranger");
    stranger.user = UserId(2);
    let mut tagged = ts_node(6, "server");
    tagged.tagged = true;
    {
        let mut state = pair.macbook.tailscale.state();
        state.peers.extend([stranger, tagged]);
    }
    let pair_with = |address: &str| Some(serde_json::json!({ "address": address }));

    for needs_a_code in ["stranger", "server", "192.168.0.5", "nobody"] {
        let refused = pair.macbook.control(Method::POST, "/sync/pair", pair_with(needs_a_code)).await;
        assert_eq!((refused.status, refused.body["code"].as_str()), (409, Some("code_needed")), "{needs_a_code}");
    }
    // A blank code is no code.
    let blank = serde_json::json!({ "address": "stranger", "code": "  " });
    assert_eq!(pair.macbook.control(Method::POST, "/sync/pair", Some(blank)).await.status, 409);
    // A bad address is a 400, not a request for a code.
    assert_eq!(pair.macbook.control(Method::POST, "/sync/pair", pair_with("not an address")).await.status, 400);

    let ok = pair.macbook.control(Method::POST, "/sync/pair", pair_with("ARSENE")).await;
    assert_eq!(ok.status, 200, "{}", ok.body);
    assert_eq!(ok.body["name"], "arsene");
    // By its address, too.
    let ok = pair.macbook.control(Method::POST, "/sync/pair", pair_with("127.0.0.2")).await;
    assert_eq!(ok.status, 200, "{}", ok.body);
    // With Tailscale off, nothing is vouched for.
    pair.macbook.settings.set("sync.tailscale", "false").unwrap();
    let off = pair.macbook.control(Method::POST, "/sync/pair", pair_with("arsene")).await;
    assert_eq!(off.status, 409);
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

    // A code is the user's say-so: the block goes, and the pairing is back.
    let code = mac.window().await;
    pair_with(&mac.address, &arsene.device, code, None).await.unwrap();
    assert!(arsene.device.blocked.list().unwrap().is_empty());
    assert!(arsene.device.paired.trusts(mac.fingerprint()).unwrap());
}
