use kura_core::{ImageFilter, ImageName, Library, LibraryPaths, Peer, Source, Tag};
use kura_server::HttpPeer;

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 1, 2])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

async fn serve(lib: Library) -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, kura_server::router(lib)).await.unwrap() });
    url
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
async fn two_libraries_sync_over_http() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = Library::open(LibraryPaths::under(tmp.path().join("mac"))).await.unwrap();
    let arsene = Library::open(LibraryPaths::under(tmp.path().join("arsene"))).await.unwrap();
    let cat = mac
        .add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[Tag::parse("funny").unwrap()], None)
        .await
        .unwrap()
        .into_image();
    let _ = arsene.add(Source::bytes(png(2), None), ImageName::parse("dog").unwrap(), &[], None).await.unwrap();

    let mac_url = serve(mac.clone()).await;
    let arsene_url = serve(arsene.clone()).await;
    let (to_mac, to_arsene) = (HttpPeer::new(&mac_url).unwrap(), HttpPeer::new(&arsene_url).unwrap());

    let report = arsene.pull_from(&to_mac).await.unwrap();
    assert_eq!(report.files, 1);
    mac.pull_from(&to_arsene).await.unwrap();
    assert_eq!(names(&mac).await, names(&arsene).await);

    let _ = arsene.rename(cat.hash(), ImageName::parse("grumpy").unwrap()).await.unwrap();
    mac.pull_from(&to_arsene).await.unwrap();
    assert!(names(&mac).await.iter().any(|(n, _)| n == "grumpy"));

    assert!(to_mac.file(cat.hash()).await.unwrap().is_some());
    let unknown = "0".repeat(64).parse().unwrap();
    assert!(to_mac.file(&unknown).await.unwrap().is_none());
}

#[tokio::test]
async fn a_bad_url_or_a_dead_peer_is_a_sync_error() {
    assert!(HttpPeer::new("not a url").is_err());
    assert!(HttpPeer::new("ftp://x").is_err());
    let tmp = tempfile::tempdir().unwrap();
    let lib = Library::open(LibraryPaths::under(tmp.path())).await.unwrap();
    let err = lib.pull_from(&HttpPeer::new("http://127.0.0.1:9").unwrap()).await.unwrap_err();
    assert_eq!(err.code(), "sync_failed");
}
