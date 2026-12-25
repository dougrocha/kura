use std::{path::Path, sync::Arc, time::Duration};

use futures::future::BoxFuture;
use jiff::Timestamp;
use kura_core::{ConfigFile, Error, ImageFilter, ImageName, Library, LibraryPaths, Limits, Source, Tag};
use kura_server::{
    HttpPeer,
    device::{Device, Fingerprint, PairedDevice, Removed},
    pair::{BadLink, Invite, OpenLink, open_link, pair_by_link},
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
            kura_server::discover::Discovery::Off,
            link,
            kura_server::sync::ControlOn::default(),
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

    fn trust(&self, other: &Self) {
        self.device.pair(record(other.fingerprint(), Some(other.address.clone()))).unwrap();
    }

    fn to(&self, other: &Self) -> HttpPeer {
        HttpPeer::connect(&other.address, &self.device).unwrap()
    }

    fn to_address(&self, address: &str) -> HttpPeer {
        HttpPeer::connect(address, &self.device).unwrap()
    }

    async fn open_link(&self) -> OpenLink {
        open_link(&self.device.dir).await.unwrap()
    }

    fn port(&self) -> u16 {
        self.address.parse::<std::net::SocketAddr>().unwrap().port()
    }
}

fn read(link: &str) -> Invite {
    Invite::read(link).unwrap().unwrap()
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
    mac.device.pair(record(server.key.fingerprint(), None)).unwrap();

    assert!(hello(&mac.address, cert(&server), private_key(&server)).await.starts_with("HTTP/1.1 200"));
    assert!(hello(&mac.address, cert(&thief), private_key(&thief)).await.starts_with("HTTP/1.1 403"));
    let reply = hello(&mac.address, cert(&server), private_key(&thief)).await;
    assert!(!reply.starts_with("HTTP"), "{reply}");
}

#[tokio::test]
async fn pairing_by_link_lets_both_devices_sync_and_pairing_again_lifts_a_removal() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = Node::start(&tmp.path().join("server")).await;
    let _ = mac.lib.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();

    let shown = mac.open_link().await;
    let them = pair_by_link(&read(&shown.link), &server.device, server.port()).await.unwrap();
    assert_eq!(them.fingerprint, mac.fingerprint());
    let kept = mac.device.paired.find(&server.fingerprint().to_string()[..8]).unwrap().unwrap();
    assert_eq!(kept.address.as_deref(), Some(server.address.as_str()));

    let report = server.lib.pull_from(&server.to(&mac)).await.unwrap();
    assert_eq!(report.files, 1);
    assert_eq!(names(&server.lib).await, names(&mac.lib).await);

    assert_eq!(server.device.remove(mac.fingerprint(), None, "mac").unwrap(), Removed::WasPaired);
    assert!(!server.device.paired.trusts(mac.fingerprint()).unwrap());
    assert_eq!(server.device.blocked.list().unwrap().len(), 1);
    pair_by_link(&read(&shown.link), &server.device, server.port()).await.unwrap();
    assert!(server.device.blocked.list().unwrap().is_empty());
    assert!(server.device.paired.trusts(mac.fingerprint()).unwrap());
}

#[tokio::test]
async fn a_link_works_for_several_devices_and_stops_once_whoever_shows_it_hangs_up() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let [phone, tablet, late] = ["phone", "tablet", "late"].map(|name| device(tmp.path(), name));
    let shown = mac.open_link().await;
    let invite = read(&shown.link);
    let _ = pair_by_link(&invite, &phone, 1).await.unwrap();
    let _ = pair_by_link(&invite, &tablet, 1).await.unwrap();

    drop(shown);
    let refused = loop {
        match pair_by_link(&invite, &late, 1).await {
            Ok(_) => tokio::task::yield_now().await,
            Err(e) => break e,
        }
    };
    assert!(matches!(refused, Error::Refused { .. }), "{refused:?}");
    assert!(mac.device.paired.trusts(phone.key.fingerprint()).unwrap());
    assert!(mac.device.paired.trusts(tablet.key.fingerprint()).unwrap());
}

#[tokio::test]
async fn a_device_in_the_middle_never_hears_the_secret_and_a_guessed_one_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let middle = Node::start(&tmp.path().join("middle")).await;
    let phone = device(tmp.path(), "phone");
    let shown = mac.open_link().await;

    let diverted = shown.link.replace(&mac.address, &middle.address);
    let err = pair_by_link(&read(&diverted), &phone, 1).await.unwrap_err();
    assert!(matches!(err, Error::Unreachable(_)), "{err:?}");
    assert!(middle.device.paired.list().unwrap().is_empty());

    let both = diverted.replace("&key", &format!("&address={}&key", mac.address));
    assert_eq!(pair_by_link(&read(&both), &phone, 1).await.unwrap().fingerprint, mac.fingerprint());

    let guesser = device(tmp.path(), "guesser");
    let guessed = format!("{}{}", &shown.link[..shown.link.len() - 20], "A".repeat(20));
    let err = pair_by_link(&read(&guessed), &guesser, 1).await.unwrap_err();
    assert!(matches!(err, Error::Refused { .. }), "{err:?}");
    assert!(!mac.device.paired.trusts(guesser.key.fingerprint()).unwrap());
    assert!(guesser.paired.list().unwrap().is_empty());
}

#[tokio::test]
async fn a_device_refuses_its_own_link_and_an_old_one() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let shown = mac.open_link().await;
    let err = pair_by_link(&read(&shown.link), &mac.device, mac.port()).await.unwrap_err();
    assert_eq!(err.code(), "invalid_input");
    assert!(mac.device.paired.list().unwrap().is_empty());

    let old = "kura://pair?address=127.0.0.1:1&code=007406";
    assert_eq!(Invite::read(old).unwrap().unwrap_err(), BadLink::OlderKura);
    let body = serde_json::json!({ "address": old });
    let answer = control(&mac._syncing.control, reqwest::Method::POST, "/sync/pair").json(&body).send().await.unwrap();
    let answer: serde_json::Value = answer.json().await.unwrap();
    assert_eq!(answer["code"], "old_link", "{answer}");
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
    let server = start(lib, &paths.device, local, Duration::from_secs(3600), link, ControlOn::default()).await.unwrap();
    let theirs = server.device().key.fingerprint();
    server.device().pair(record(mac.fingerprint(), Some(mac.address.clone()))).unwrap();
    mac.device.pair(record(theirs, Some(server.address.to_string()))).unwrap();

    let response = control(&server.control, reqwest::Method::POST, "/sync/now").send().await.unwrap();
    assert_eq!(response.status(), 200);
    let body: serde_json::Value = response.json().await.unwrap();
    let [one] = body["paired"].as_array().unwrap().as_slice() else { panic!("{body}") };
    assert_eq!(one["fingerprint"], mac.fingerprint().to_string());
    assert!(one["last_synced"].is_string() && one["last_error"].is_null(), "{one}");
}

#[tokio::test]
async fn a_missing_picture_doesnt_stop_a_device_from_pulling_the_others() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Node::start(&tmp.path().join("mac")).await;
    let server = Node::start(&tmp.path().join("server")).await;
    mac.trust(&server);
    server.trust(&mac);
    let add = async |seed, name| {
        mac.lib.add(Source::bytes(png(seed), None), ImageName::parse(name).unwrap(), &[], None).await.unwrap()
    };
    let lost = add(1, "lost").await.into_image();
    let _ = add(2, "kept").await;
    std::fs::remove_file(mac.lib.path_of(&lost)).unwrap();

    server.lib.pull_from(&server.to(&mac)).await.unwrap();
    assert_eq!(names(&server.lib).await, [("kept".to_owned(), vec![])]);
    let _ = add(1, "lost").await;
    server.lib.pull_from(&server.to(&mac)).await.unwrap();
    assert_eq!(names(&server.lib).await, names(&mac.lib).await);
}

#[tokio::test]
async fn the_control_routes_on_loopback_answer_only_with_the_token() {
    let tmp = tempfile::tempdir().unwrap();
    let (paths, link) = Node::open(&tmp.path().join("phone"));
    let lib = Library::open_with(paths.clone(), quick()).await.unwrap();
    let local = "127.0.0.1:0".parse().unwrap();
    let phone = start(lib, &paths.device, local, Duration::from_secs(3600), link, ControlOn::Loopback).await.unwrap();
    let (token, port) = loopback(&phone.control);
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
    let (token, port) = loopback(&phone.control);
    let at = format!("127.0.0.1:{port}");
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let control =
        |method: reqwest::Method, path: &str| http.request(method, format!("http://{at}{path}")).bearer_auth(token);

    let shown = open_link(&paths.device).await.unwrap();
    pair_by_link(&read(&shown.link), &mac.device, mac.port()).await.unwrap();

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
    let syncing = start(lib.clone(), &paths.device, local, every, link, ControlOn::default()).await.unwrap();
    (lib, syncing)
}

fn pair_both_ways(one: &Syncing, other: &Syncing) {
    let (one_fingerprint, other_fingerprint) = (one.device().key.fingerprint(), other.device().key.fingerprint());
    one.device().pair(record(other_fingerprint, Some(other.address.to_string()))).unwrap();
    other.device().pair(record(one_fingerprint, Some(one.address.to_string()))).unwrap();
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
async fn syncing_now_also_hands_over_an_edit_made_before_the_app_was_opened() {
    let tmp = tempfile::tempdir().unwrap();
    let hour = Duration::from_secs(3600);
    let (paths, _) = Node::open(&tmp.path().join("phone"));
    let before = Library::open_with(paths, quick()).await.unwrap();
    let _ = before.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], None).await.unwrap();
    let (phone, phone_sync) = start_syncing(&tmp.path().join("phone"), hour).await;
    let (server, mut server_sync) = start_syncing(&tmp.path().join("server"), hour).await;
    server_sync.status().sync_now().await.unwrap();
    pair_both_ways(&phone_sync, &server_sync);

    phone_sync.status().sync_now().await.unwrap();

    assert_eq!(next_synced(&mut server_sync).await, (1, 1));
    assert_eq!(names(&server).await, names(&phone).await);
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
async fn pairing_with_an_address_nobody_answers_at_says_unreachable() {
    let tmp = tempfile::tempdir().unwrap();
    let (_lib, phone) = start_syncing(&tmp.path().join("phone"), Duration::from_secs(3600)).await;
    let nobody = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().to_string();

    let link = format!("kura://pair?address={nobody}&key={}", "A".repeat(64));
    let body = serde_json::json!({ "address": link });
    let response = control(&phone.control, reqwest::Method::POST, "/sync/pair").json(&body).send().await.unwrap();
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
        name: "studio".into(),
        dns_name: Some("studio.tail1234.ts.net".into()),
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
    assert_eq!(names, [Some("studio.tail1234.ts.net")]);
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
    let shown = open_link(&mac.device().dir).await.unwrap();
    let body = serde_json::json!({ "address": shown.link });
    let response = control(&phone.control, reqwest::Method::POST, "/sync/pair").json(&body).send().await.unwrap();
    assert_eq!(response.status(), 200);
}

fn control(address: &ControlAddress, method: reqwest::Method, path: &str) -> reqwest::RequestBuilder {
    match address {
        #[cfg(unix)]
        ControlAddress::Socket(socket) => reqwest::Client::builder()
            .unix_socket(socket.as_path())
            .no_proxy()
            .build()
            .unwrap()
            .request(method, format!("http://kura{path}")),
        ControlAddress::Loopback { token, port } => reqwest::Client::builder()
            .no_proxy()
            .build()
            .unwrap()
            .request(method, format!("http://127.0.0.1:{port}{path}"))
            .bearer_auth(token),
    }
}

fn loopback(address: &ControlAddress) -> (&str, u16) {
    match address {
        ControlAddress::Loopback { token, port } => (token, *port),
        #[cfg(unix)]
        ControlAddress::Socket(_) => panic!("{address}"),
    }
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

#[tokio::test]
async fn a_healthy_device_that_pairs_again_is_listed_with_a_newer_time_and_a_sync_leaves_it() {
    let tmp = tempfile::tempdir().unwrap();
    let hour = Duration::from_secs(3600);
    let (_phone_lib, phone) = start_syncing(&tmp.path().join("phone"), hour).await;
    let (_mac_lib, mac) = start_syncing(&tmp.path().join("mac"), hour).await;
    let listed = async |method, path| {
        let list: serde_json::Value = control(&mac.control, method, path).send().await.unwrap().json().await.unwrap();
        let row = &list["paired"][0];
        assert!(row["last_error"].is_null(), "{list}");
        row["paired_at"].as_str().unwrap_or_else(|| panic!("no pairing time in {list}")).parse::<Timestamp>().unwrap()
    };

    pair_over_control(&phone, &mac).await;
    let first = listed(reqwest::Method::GET, "/sync/devices").await;
    assert_eq!(listed(reqwest::Method::POST, "/sync/now").await, first);

    pair_over_control(&phone, &mac).await;
    assert!(listed(reqwest::Method::GET, "/sync/devices").await > first);
}
