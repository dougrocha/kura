use std::{path::Path, sync::Arc, time::Duration};

use futures::future::BoxFuture;
use jiff::Timestamp;
use kura_core::{ConfigFile, Error, ImageFilter, ImageName, Library, LibraryPaths, Limits, Source, Tag};
use kura_server::{
    HttpPeer,
    device::{Device, Fingerprint, PairedDevice, Removed},
    pair::{Code, open_window, pair_with},
    sync::{ControlAddress, ControlOn, SyncEvent, Syncing, start},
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

fn quick() -> Limits {
    Limits { flush_pictures: false, ..Limits::default() }
}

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
    _syncing: Syncing,
}

impl Node {
    async fn start(root: &Path) -> Self {
        let (paths, link) = Self::open(root);
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let lib = Library::open_with(paths, quick()).await.unwrap();
        let local = "127.0.0.1:0".parse().unwrap();
        let server = kura_server::sync::listen(
            local,
            device.clone(),
            lib.clone(),
            None,
            link,
            kura_server::sync::ControlOn::Socket,
        )
        .await
        .unwrap();
        Self { lib, device, address: server.address.to_string(), _syncing: server }
    }

    fn open(root: &Path) -> (LibraryPaths, Link) {
        let settings = ConfigFile::at(root.join("config.toml"));
        (LibraryPaths::under(root), Link::new(NoTailscale, settings))
    }

    fn fingerprint(&self) -> Fingerprint {
        self.device.key.fingerprint()
    }

    fn trust(&self, other: &Node) {
        self.device.pair_by_code(record(other.fingerprint(), Some(other.address.clone()))).unwrap();
    }

    fn to(&self, other: &Node) -> HttpPeer {
        HttpPeer::connect(&other.address, &self.device).unwrap()
    }

    fn to_address(&self, address: &str) -> HttpPeer {
        HttpPeer::connect(address, &self.device).unwrap()
    }

    async fn window(&self) -> Code {
        open_window(&self.device.dir).await.unwrap().code.parse().unwrap()
    }
}

fn record(fingerprint: Fingerprint, address: Option<String>) -> PairedDevice {
    PairedDevice { fingerprint, name: "device".into(), paired_at: Timestamp::now(), address }
}

fn device(root: &Path, name: &str) -> Device {
    Device::open(&root.join(name)).unwrap()
}

fn cert(device: &Device) -> CertificateDer<'static> {
    CertificateDer::from_pem_file(device.dir.join("device.pem")).unwrap()
}

fn private_key(device: &Device) -> PrivateKeyDer<'static> {
    PrivateKeyDer::from_pem_file(device.dir.join("device.pem")).unwrap()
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
async fn unpaired_devices_are_refused_both_ways() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = Node::start(&tmp.path().join("server")).await;
    server.trust(&mac);

    let err = server.lib.pull_from(&server.to(&mac)).await.unwrap_err();
    assert!(matches!(err, Error::Refused { .. }), "{err:?}");
    let err = mac.lib.pull_from(&mac.to(&server)).await.unwrap_err();
    assert!(matches!(err, Error::Sync(_)), "{err:?}");

    mac.trust(&server);
    server.lib.pull_from(&server.to(&mac)).await.unwrap();
    assert_eq!(mac.device.remove(server.fingerprint(), None, "server").unwrap(), Removed::WasPaired);
    let err = server.lib.pull_from(&server.to(&mac)).await.unwrap_err();
    assert!(matches!(err, Error::Refused { .. }), "{err:?}");
}

#[tokio::test]
async fn a_stolen_certificate_without_its_key_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = device(tmp.path(), "server");
    let thief = device(tmp.path(), "thief");
    mac.device.pair_by_code(record(server.key.fingerprint(), None)).unwrap();

    assert!(hello(&mac.address, cert(&server), private_key(&server)).await.starts_with("HTTP/1.1 200"));
    assert!(hello(&mac.address, cert(&thief), private_key(&thief)).await.starts_with("HTTP/1.1 403"));
    let reply = hello(&mac.address, cert(&server), private_key(&thief)).await;
    assert!(!reply.starts_with("HTTP"), "{reply}");
}

#[tokio::test]
async fn pairing_with_the_code_lets_both_devices_sync_and_pairing_again_lifts_a_removal() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = Node::start(&tmp.path().join("server")).await;
    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    let port = server.address.parse::<std::net::SocketAddr>().unwrap().port();
    let them = pair_with(&mac.address, &server.device, mac.window().await, Some(port)).await.unwrap();
    assert_eq!(them.fingerprint, mac.fingerprint());
    let kept = mac.device.paired.find(&server.fingerprint().to_string()[..8]).unwrap().unwrap();
    assert_eq!(kept.address.as_deref(), Some(server.address.as_str()));

    let report = server.lib.pull_from(&server.to(&mac)).await.unwrap();
    assert_eq!(report.files, 1);
    assert_eq!(names(&server.lib).await, names(&mac.lib).await);

    assert_eq!(server.device.remove(mac.fingerprint(), None, "mac").unwrap(), Removed::WasPaired);
    assert!(!server.device.paired.trusts(mac.fingerprint()).unwrap());
    assert_eq!(server.device.blocked.list().unwrap().len(), 1);
    pair_with(&mac.address, &server.device, mac.window().await, None).await.unwrap();
    assert!(server.device.blocked.list().unwrap().is_empty());
    assert!(server.device.paired.trusts(mac.fingerprint()).unwrap());
}

#[tokio::test]
async fn wrong_codes_fail_and_the_third_closes_the_window() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = device(tmp.path(), "server");
    let code = mac.window().await;
    let wrong = if code.to_string() == "000 000" { "111111" } else { "000000" }.parse().unwrap();

    for _ in 0..3 {
        let err = pair_with(&mac.address, &server, wrong, None).await.unwrap_err();
        assert!(matches!(err, Error::Refused { .. }), "{err:?}");
    }
    let err = pair_with(&mac.address, &server, code, None).await.unwrap_err();
    assert!(matches!(err, Error::Refused { .. }), "{err:?}");
    assert!(mac.device.paired.list().unwrap().is_empty() && server.paired.list().unwrap().is_empty());
}

#[tokio::test]
async fn a_named_device_is_reached_only_at_its_own_certificate() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = device(tmp.path(), "server");
    let other = Node::start(&tmp.path().join("other")).await;
    mac.trust(&other);
    other.trust(&mac);

    let peer = HttpPeer::connect_pinned(&other.address, &mac.device, server.key.fingerprint()).unwrap();
    let err = mac.lib.pull_from(&peer).await.unwrap_err();
    assert!(matches!(err, Error::Unreachable(_)), "{err:?}");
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
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let (paths, link) = Node::open(&tmp.path().join("server"));
    let lib = Library::open_with(paths.clone(), quick()).await.unwrap();
    let local = "127.0.0.1:0".parse().unwrap();
    let server = start(lib, &paths.device, local, Duration::from_secs(3600), link, ControlOn::Socket).await.unwrap();
    let theirs = server.device().key.fingerprint();
    server.device().pair_by_code(record(mac.fingerprint(), Some(mac.address.clone()))).unwrap();
    mac.device.pair_by_code(record(theirs, Some(server.address.to_string()))).unwrap();

    let ControlAddress::Socket(socket) = &server.control else { panic!("{}", server.control) };
    let client = reqwest::Client::builder().unix_socket(socket.as_path()).no_proxy().build().unwrap();
    let response = client.post("http://kura/sync/now").send().await.unwrap();
    assert_eq!(response.status(), 200);
    let body: serde_json::Value = response.json().await.unwrap();
    let [one] = body["paired"].as_array().unwrap().as_slice() else { panic!("{body}") };
    assert_eq!(one["fingerprint"], mac.fingerprint().to_string());
    assert!(one["last_synced"].is_string() && one["last_error"].is_null(), "{one}");
}

#[tokio::test]
async fn the_control_routes_on_loopback_answer_only_with_the_token() {
    let tmp = tempfile::tempdir().unwrap();
    let (paths, link) = Node::open(&tmp.path().join("phone"));
    let lib = Library::open_with(paths.clone(), quick()).await.unwrap();
    let local = "127.0.0.1:0".parse().unwrap();
    let phone = start(lib, &paths.device, local, Duration::from_secs(3600), link, ControlOn::Loopback).await.unwrap();
    let ControlAddress::Loopback { token, port } = &phone.control else { panic!("{}", phone.control) };
    let at = format!("127.0.0.1:{port}");
    assert!(!paths.device.join("sync.sock").exists());

    let url = format!("http://{at}/sync/device");
    let client = reqwest::Client::builder().no_proxy().build().unwrap();
    for wrong in [None, Some("Bearer nope")] {
        let mut request = client.get(&url);
        if let Some(wrong) = wrong {
            request = request.header("Authorization", wrong);
        }
        assert_eq!(request.send().await.unwrap().status(), 401);
    }
    let response = client.get(&url).bearer_auth(token).send().await.unwrap();
    assert_eq!(response.status(), 200);
}

#[tokio::test]
async fn edits_made_on_a_device_with_loopback_control_reach_the_mac_and_come_back() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let (paths, link) = Node::open(&tmp.path().join("phone"));
    let phone_lib = Library::open_with(paths.clone(), quick()).await.unwrap();
    let local = "127.0.0.1:0".parse().unwrap();
    let phone = start(phone_lib.clone(), &paths.device, local, Duration::from_secs(3600), link, ControlOn::Loopback)
        .await
        .unwrap();
    let ControlAddress::Loopback { token, port } = &phone.control else { panic!("{}", phone.control) };
    let at = format!("127.0.0.1:{port}");
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let control =
        |method: reqwest::Method, path: &str| http.request(method, format!("http://{at}{path}")).bearer_auth(token);

    let opened: serde_json::Value =
        control(reqwest::Method::POST, "/sync/pairing").send().await.unwrap().json().await.unwrap();
    let mac_port = mac.address.parse::<std::net::SocketAddr>().unwrap().port();
    pair_with(
        &phone.address.to_string(),
        &mac.device,
        opened["code"].as_str().unwrap().parse().unwrap(),
        Some(mac_port),
    )
    .await
    .unwrap();

    let tag = |t: &str| Tag::parse(t).unwrap();
    let hash = phone_lib
        .add(Source::bytes(png(7), None), ImageName::parse("snap").unwrap(), &[tag("cat")], None)
        .await
        .unwrap()
        .image()
        .hash()
        .clone();
    let to_phone = mac.lib.pull_from(&mac.to_address(&phone.address.to_string())).await.unwrap();
    assert_eq!(to_phone.files, 1);
    assert_eq!(names(&mac.lib).await, [("snap".to_string(), vec!["cat".to_string()])]);

    let _ = phone_lib.rename(hash.clone(), ImageName::parse("renamed").unwrap()).await.unwrap();
    let _ = phone_lib.tag(hash.clone(), &[tag("dog"), tag("bird")]).await.unwrap();
    let _ = phone_lib.untag(hash.clone(), &tag("cat")).await.unwrap();
    mac.lib.pull_from(&mac.to_address(&phone.address.to_string())).await.unwrap();
    assert_eq!(names(&mac.lib).await, [("renamed".to_string(), vec!["bird".to_string(), "dog".to_string()])]);

    let _ = mac.lib.rename(hash.clone(), ImageName::parse("from-mac").unwrap()).await.unwrap();
    let round: serde_json::Value =
        control(reqwest::Method::POST, "/sync/now").send().await.unwrap().json().await.unwrap();
    assert!(round["paired"][0]["last_error"].is_null(), "{round}");
    assert_eq!(names(&phone_lib).await, names(&mac.lib).await);

    let _ = phone_lib.delete(hash).await.unwrap();
    mac.lib.pull_from(&mac.to_address(&phone.address.to_string())).await.unwrap();
    assert!(names(&mac.lib).await.is_empty());
}

struct OwnName(Tailnet);

impl Tailscale for OwnName {
    fn status(&self) -> BoxFuture<'_, Tailnet> {
        Box::pin(async { self.0.clone() })
    }

    fn whois(&self, _: std::net::IpAddr) -> BoxFuture<'_, Option<TsNode>> {
        Box::pin(async { None })
    }
}

async fn start_syncing(root: &Path, every: Duration) -> (Library, Syncing) {
    let (paths, link) = Node::open(root);
    start_syncing_over(paths, link, every).await
}

async fn start_syncing_over(paths: LibraryPaths, link: Link, every: Duration) -> (Library, Syncing) {
    let lib = Library::open_with(paths.clone(), quick()).await.unwrap();
    let local = "127.0.0.1:0".parse().unwrap();
    let syncing = start(lib.clone(), &paths.device, local, every, link, ControlOn::Socket).await.unwrap();
    (lib, syncing)
}

fn pair_both_ways(one: &Syncing, other: &Syncing) {
    let (one_fingerprint, other_fingerprint) = (one.device().key.fingerprint(), other.device().key.fingerprint());
    one.device().pair_by_code(record(other_fingerprint, Some(other.address.to_string()))).unwrap();
    other.device().pair_by_code(record(one_fingerprint, Some(one.address.to_string()))).unwrap();
}

async fn next_synced(syncing: &mut Syncing) -> (u64, u64) {
    // No deadline: an edit that never arrives hangs, and nextest fails the test.
    loop {
        if let Some(SyncEvent::Synced { edits, files, .. }) = syncing.next_event().await {
            return (edits, files);
        }
    }
}

#[tokio::test]
async fn an_edit_reaches_a_paired_device_at_once_when_neither_would_pull_for_an_hour() {
    let tmp = tempfile::tempdir().unwrap();
    let hour = Duration::from_secs(3600);
    let (mac, mac_sync) = start_syncing(&tmp.path().join("mac"), hour).await;
    let (server, mut arsene_sync) = start_syncing(&tmp.path().join("server"), hour).await;
    pair_both_ways(&mac_sync, &arsene_sync);
    mac_sync.status().sync_now().await.unwrap();
    arsene_sync.status().sync_now().await.unwrap();

    let _ = mac.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    assert_eq!(next_synced(&mut arsene_sync).await, (1, 1));
    assert_eq!(names(&server).await, names(&mac).await);
}

#[tokio::test]
async fn an_edit_made_by_another_process_on_the_same_library_pokes_too() {
    let tmp = tempfile::tempdir().unwrap();
    let hour = Duration::from_secs(3600);
    let (mac, mac_sync) = start_syncing(&tmp.path().join("mac"), hour).await;
    let (server, mut arsene_sync) = start_syncing(&tmp.path().join("server"), hour).await;
    pair_both_ways(&mac_sync, &arsene_sync);
    mac_sync.status().sync_now().await.unwrap();
    arsene_sync.status().sync_now().await.unwrap();

    let (paths, _) = Node::open(&tmp.path().join("mac"));
    let cli = Library::open_with(paths, quick()).await.unwrap();
    let _ = cli.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    assert_eq!(next_synced(&mut arsene_sync).await, (1, 1));
    assert_eq!(names(&server).await, names(&mac).await);
}

#[tokio::test]
async fn applying_pulled_edits_is_not_a_local_edit_so_it_pokes_nobody_back() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = Node::start(&tmp.path().join("server")).await;
    mac.trust(&server);
    server.trust(&mac);
    let head = server.lib.local_head().await.unwrap();

    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();
    server.lib.pull_from(&server.to(&mac)).await.unwrap();
    assert_eq!(names(&server.lib).await, names(&mac.lib).await);
    assert_eq!(server.lib.local_head().await.unwrap(), head);

    let _ = server.lib.add(Source::bytes(png(2), None), ImageName::parse("dog").unwrap(), &[], None).await.unwrap();
    let head = server.lib.local_head().await.unwrap();
    mac.lib.pull_from(&mac.to(&server)).await.unwrap();
    assert_eq!(server.lib.local_head().await.unwrap(), head);
}

#[tokio::test]
async fn pairing_with_an_address_nobody_answers_at_says_unreachable_so_the_phone_tries_the_next_one() {
    let tmp = tempfile::tempdir().unwrap();
    let (_lib, phone) = start_syncing(&tmp.path().join("phone"), Duration::from_secs(3600)).await;
    let ControlAddress::Socket(socket) = &phone.control else { panic!("{}", phone.control) };
    let client = reqwest::Client::builder().unix_socket(socket.as_path()).no_proxy().build().unwrap();
    let nobody = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().to_string();

    let body = serde_json::json!({ "address": nobody, "code": "123456" });
    let response = client.post("http://kura/sync/pair").json(&body).send().await.unwrap();
    let status = response.status();
    let answer: serde_json::Value = response.json().await.unwrap();
    assert_eq!((status.as_u16(), answer["code"].as_str()), (502, Some("unreachable")), "{answer}");
}

#[tokio::test]
async fn a_device_shows_the_tailscale_name_its_peer_reports_when_tailscale_tells_it_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let hour = Duration::from_secs(3600);
    let mac = TsNode {
        id: NodeId("mac".into()),
        user: UserId(1),
        name: "arsene".into(),
        dns_name: Some("arsene.tail828c71.ts.net".into()),
        ips: vec!["100.64.0.1".parse().unwrap()],
        tagged: false,
        online: true,
    };
    let tailnet = Tailnet::Running { me: mac, login: "me@example.com".into(), peers: vec![] };
    let mac_root = tmp.path().join("mac");
    let paths = LibraryPaths::under(&mac_root);
    let link = Link::new(OwnName(tailnet), ConfigFile::at(mac_root.join("config.toml")));
    let (_mac, mac_sync) = start_syncing_over(paths, link, hour).await;
    let (_phone, phone_sync) = start_syncing(&tmp.path().join("phone"), hour).await;
    pair_both_ways(&mac_sync, &phone_sync);

    phone_sync.status().sync_now().await.unwrap();

    let device = phone_sync.device();
    let rows = kura_server::control::rows(
        &device.paired.list().unwrap(),
        &device.blocked.list().unwrap(),
        phone_sync.status(),
        false,
    );
    let names: Vec<_> = rows.iter().map(|row| row.tailscale_name.as_deref()).collect();
    assert_eq!(names, [Some("arsene.tail828c71.ts.net")]);
}

fn problems(syncing: &Syncing) -> Vec<Option<kura_core::Problem>> {
    let device = syncing.device();
    let rows = kura_server::control::rows(
        &device.paired.list().unwrap(),
        &device.blocked.list().unwrap(),
        syncing.status(),
        false,
    );
    rows.iter().map(|row| row.problem).collect()
}

async fn pair_over_control(phone: &Syncing, mac: &Syncing) {
    let ControlAddress::Socket(socket) = &phone.control else { panic!("{}", phone.control) };
    let client = reqwest::Client::builder().unix_socket(socket.as_path()).no_proxy().build().unwrap();
    let code = open_window(&mac.device().dir).await.unwrap().code;
    let body = serde_json::json!({ "address": mac.address.to_string(), "code": code });
    let response = client.post("http://kura/sync/pair").json(&body).send().await.unwrap();
    assert_eq!(response.status(), 200);
}

async fn until_recovered(syncing: &mut Syncing) {
    let recovered = async {
        loop {
            if let Some(SyncEvent::Recovered { .. }) = syncing.next_event().await {
                return;
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(10), recovered).await.expect("no pull after pairing again");
}

#[tokio::test]
async fn pairing_again_clears_a_refusal_on_either_device_at_once() {
    let tmp = tempfile::tempdir().unwrap();
    let hour = Duration::from_secs(3600);
    let (_phone_lib, mut phone) = start_syncing(&tmp.path().join("phone"), hour).await;
    let (_mac_lib, mut mac) = start_syncing(&tmp.path().join("mac"), hour).await;
    let (phone_fp, mac_fp) = (phone.device().key.fingerprint(), mac.device().key.fingerprint());
    pair_both_ways(&phone, &mac);

    mac.device().remove(phone_fp, None, "phone").unwrap();
    phone.status().sync_now().await.unwrap();
    assert_eq!(problems(&phone), [Some(kura_core::Problem::Refused)]);
    pair_over_control(&phone, &mac).await;
    until_recovered(&mut phone).await;
    assert_eq!(problems(&phone), [None]);

    phone.device().remove(mac_fp, None, "mac").unwrap();
    mac.status().sync_now().await.unwrap();
    assert_eq!(problems(&mac), [Some(kura_core::Problem::Refused)]);
    pair_over_control(&phone, &mac).await;
    until_recovered(&mut mac).await;
    assert_eq!(problems(&mac), [None]);
}
