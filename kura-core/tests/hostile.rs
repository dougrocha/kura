use std::path::Path;

use kura_core::{
    Hello, ImageFilter, ImageHash, ImageName, Library, LibraryPaths, Peer, PullReply, Source, Timestamp, VersionVector,
};
use serde_json::{Value, json};

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 3, 9])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

async fn open(root: &Path) -> Library {
    Library::open(LibraryPaths::under(root)).await.unwrap()
}

async fn add(lib: &Library, seed: u8, name: &str) -> kura_core::Image {
    lib.add(Source::bytes(png(seed), None), ImageName::parse(name).unwrap(), &[], None).await.unwrap().into_image()
}

async fn names(lib: &Library) -> Vec<String> {
    lib.list(&ImageFilter::all()).await.unwrap().iter().map(|i| i.name().to_string()).collect()
}

/// A real library behind a peer that rewrites its replies, and serves no files.
struct Liar<'a> {
    inner: &'a Library,
    hello: fn(&mut Value),
    reply: fn(&mut Value),
}

impl Peer for Liar<'_> {
    async fn hello(&self) -> kura_core::Result<Hello> {
        let mut value = serde_json::to_value(self.inner.hello().await?).unwrap();
        (self.hello)(&mut value);
        Ok(serde_json::from_value(value).unwrap())
    }

    async fn pull(&self, have: &VersionVector, limit: usize) -> kura_core::Result<PullReply> {
        let mut value = serde_json::to_value(self.inner.pull(have, limit).await?).unwrap();
        (self.reply)(&mut value);
        Ok(serde_json::from_value(value).unwrap())
    }

    async fn file(&self, _: &ImageHash) -> kura_core::Result<Option<Source>> {
        Ok(None)
    }
}

fn ops(reply: &mut Value) -> &mut Vec<Value> {
    reply["ops"]["ops"].as_array_mut().expect("an ops reply")
}

fn keep(_: &mut Value) {}

#[tokio::test]
async fn a_page_bigger_than_asked_for_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let (mine, theirs) = (open(&tmp.path().join("mine")).await, open(&tmp.path().join("theirs")).await);
    let _ = add(&theirs, 6, "one").await;
    let liar = Liar {
        inner: &theirs,
        hello: keep,
        reply: |reply| {
            let op = ops(reply)[0].clone();
            for seq in 2..=501 {
                let mut extra = op.clone();
                extra["seq"] = json!(seq);
                ops(reply).push(extra);
            }
        },
    };
    assert!(mine.pull_from(&liar).await.is_err());
}

#[tokio::test]
async fn a_copy_of_a_library_can_sync_with_it() {
    let tmp = tempfile::tempdir().unwrap();
    let original = open(&tmp.path().join("a")).await;
    let _ = add(&original, 7, "before").await;
    original.close().await;
    copy(&tmp.path().join("a"), &tmp.path().join("b"));
    let marks = tmp.path().join("b-marks");
    let (a, b) = (
        open(&tmp.path().join("a")).await,
        Library::open(LibraryPaths { marks, ..LibraryPaths::under(tmp.path().join("b")) }).await.unwrap(),
    );
    let _ = add(&a, 8, "on-a").await;
    let _ = add(&b, 9, "on-b").await;

    let first = b.pull_from(&a).await;
    let second = a.pull_from(&b).await;
    assert!(first.is_ok() || second.is_ok(), "{first:?} {second:?}");
    for _ in 0..2 {
        let _ = b.pull_from(&a).await;
        let _ = a.pull_from(&b).await;
    }
    let mut want = vec!["before", "on-a", "on-b"];
    want.sort_unstable();
    for lib in [&a, &b] {
        let mut got = names(lib).await;
        got.sort();
        assert_eq!(got, want);
    }
}

fn copy(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).unwrap();
        }
    }
}

fn redate(reply: &mut Value, to: &str) {
    for op in ops(reply) {
        *op = serde_json::from_str(&op.to_string().replace("2023-11-14T22:13:20Z", to)).unwrap();
    }
}

#[tokio::test]
async fn odd_created_at_values_are_survived() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b) = (open(&tmp.path().join("a")).await, open(&tmp.path().join("b")).await);
    let t = Timestamp::from_second(1_700_000_000).unwrap();
    let _ = a.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], Some(t)).await.unwrap();
    let _ = b.add(Source::bytes(png(2), None), ImageName::parse("dog").unwrap(), &[], Some(t)).await.unwrap();
    let years: [fn(&mut Value); 2] = [|r| redate(r, "-009999-01-01T00:00:00Z"), |r| redate(r, "9999-12-31T23:59:59Z")];
    for reply in years {
        let _ = b.pull_from(&Liar { inner: &a, hello: keep, reply }).await;
    }
}
