use std::{
    future::Future,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use jiff::Timestamp;
use kura_core::{ImageFilter, ImageName, Library, LibraryPaths, Peer, Source, Tag};
use kura_server::{
    HttpPeer,
    device::{Device, Fingerprint, PairedDevice},
    pair::{Code, open_window, pair_with},
    sync::{SyncEvent, SyncStatus, Syncing, keep_in_sync, start},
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

/// A library with its own device, serving sync on a free local port.
struct Node {
    lib: Library,
    device: Arc<Device>,
    address: String,
    /// The control socket.
    control: PathBuf,
    /// Set when the node pulls from its paired devices by itself.
    syncing: Option<Syncing>,
}

impl Node {
    async fn start(root: &Path) -> Self {
        let paths = LibraryPaths::under(root);
        let device = Arc::new(Device::open(&paths.device).unwrap());
        let lib = Library::open(paths).await.unwrap();
        let server =
            kura_server::sync::listen("127.0.0.1:0".parse().unwrap(), device.clone(), lib.clone(), None).await.unwrap();
        Self { lib, device, address: server.address.to_string(), control: server.control, syncing: None }
    }

    /// Like [`Node::start`], but also pulling from paired devices every `every`.
    async fn start_syncing(root: &Path, every: Duration) -> Self {
        let paths = LibraryPaths::under(root);
        let device_dir = paths.device.clone();
        let lib = Library::open(paths).await.unwrap();
        let local = "127.0.0.1:0".parse().unwrap();
        let syncing = start(lib.clone(), &device_dir, local, every).await.unwrap();
        Self {
            lib,
            device: syncing.device().clone(),
            address: syncing.address().to_string(),
            control: syncing.control().to_owned(),
            syncing: Some(syncing),
        }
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

    let code = mac.window().await;
    let them = pair_with(&mac.address, &arsene.device, code).await.unwrap();
    assert_eq!(them.fingerprint, mac.fingerprint());
    let kept = mac.device.paired.find(&arsene.fingerprint().to_string()[..8]).unwrap().unwrap();
    assert_eq!(kept.address.as_deref(), Some("127.0.0.1:7879"));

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
        let err = pair_with(&mac.address, &arsene.device, wrong).await.unwrap_err().to_string();
        assert!(err.contains("didn't match") && err.contains("last try") == last, "{err}");
    }
    let err = pair_with(&mac.address, &arsene.device, code).await.unwrap_err().to_string();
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
    assert!(listed.body["paired"].as_array().unwrap().is_empty());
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
    let looping = tokio::spawn(keep_in_sync(
        arsene.lib.clone(),
        arsene.device.clone(),
        Duration::from_secs(3600),
        status.clone(),
        None,
    ));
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
