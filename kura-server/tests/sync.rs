use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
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
}

impl Fake {
    fn new(me: &TsNode, peers: &[TsNode]) -> Self {
        let state = FakeState { me: me.clone(), peers: peers.to_vec(), off: None, in_range: true };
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
            let state = self.state();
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
    _syncing: Option<Syncing>,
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
            _syncing: Some(server),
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
            _syncing: Some(syncing),
            tailscale,
            settings,
        }
    }

    fn open(root: &Path, fake: Fake) -> (LibraryPaths, Link, Fake, ConfigFile) {
        let settings = ConfigFile::at(root.join("config.toml"));
        let link = Link::new(fake.clone(), settings.clone());
        (LibraryPaths::under(root), link, fake, settings)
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

// Tailscale: devices signed in as you find and trust each other with no code.

const EVERY: Duration = Duration::from_millis(100);

/// Two devices of the same user on a fake tailnet, `arsene` at 127.0.0.2 and `macbook`
/// at 127.0.0.3, each pulling from the other, with nothing paired.
struct Pair {
    tmp: tempfile::TempDir,
    arsene_ts: TsNode,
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
        Self { tmp, arsene_ts, arsene, macbook }
    }
}

/// The device rows `node` lists.
async fn rows(node: &Node) -> Vec<serde_json::Value> {
    let listed = node.control(reqwest::Method::GET, "/sync/devices", None).await;
    assert_eq!(listed.status, 200, "{}", listed.body);
    listed.body["paired"].as_array().unwrap().clone()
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

    // 1. sync over Tailscale is on, as the Mac app's switch sets it
    let tailscale = |on: bool| {
        macbook.control(reqwest::Method::PUT, "/sync/settings", Some(serde_json::json!({ "tailscale": on })))
    };
    assert_eq!(tailscale(false).await.status, 200);
    assert!(!accepted(hello().await), "1");
    assert_eq!(tailscale(true).await.status, 200);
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

/// Removing a device seen only over Tailscale blocks its node as well, so a reinstall
/// with a new certificate on that node stays out.
#[tokio::test]
async fn removing_a_tailscale_device_blocks_its_node_too() {
    if !loopback_aliases() {
        return;
    }
    use reqwest::Method;
    let pair = Pair::start().await;
    let (macbook, arsene) = (&pair.macbook, &pair.arsene);
    let reinstalled = Device::open(&pair.tmp.path().join("reinstalled")).unwrap();
    let pem = reinstalled.dir.join("device.pem");
    let hello = || async {
        let (cert, key) = (CertificateDer::from_pem_file(&pem).unwrap(), PrivateKeyDer::from_pem_file(&pem).unwrap());
        hello_from(Some(pair.arsene_ts.ips[0]), &macbook.address, cert, key).await
    };
    assert!(hello().await.starts_with("HTTP/1.1 200"), "Tailscale vouches for any certificate on arsene's node");
    // A round, so the macbook has seen arsene over Tailscale.
    assert_eq!(macbook.control(Method::POST, "/sync/now", None).await.status, 200);

    let gone = format!("/sync/devices/{}", arsene.fingerprint());
    assert_eq!(macbook.control(Method::DELETE, &gone, None).await.status, 204);
    let reply = hello().await;
    assert!(!reply.starts_with("HTTP/1.1 200"), "{reply}");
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
