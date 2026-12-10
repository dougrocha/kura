use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicUsize, Ordering},
};

use kura_core::{
    Hello, ImageFilter, ImageHash, ImageName, Library, LibraryPaths, Limits, Peer, PullReply, ReplicaId, Result,
    Source, Tag, VersionVector,
};

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 1, 5])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

fn tag(s: &str) -> Tag {
    Tag::parse(s).unwrap()
}

fn name(s: &str) -> ImageName {
    ImageName::parse(s).unwrap()
}

async fn open(root: &Path) -> Library {
    Library::open(LibraryPaths::under(root)).await.unwrap()
}

async fn open_trimming(root: &Path) -> Library {
    Library::open_with(LibraryPaths::under(root), Limits { keep_ops: 0, ..Limits::default() }).await.unwrap()
}

async fn add(lib: &Library, seed: u8, as_name: &str) -> kura_core::Image {
    lib.add(Source::bytes(png(seed), None), name(as_name), &[], None).await.unwrap().into_image()
}

type Row = (String, String, Vec<String>);

async fn view(lib: &Library) -> Vec<Row> {
    let mut rows: Vec<Row> = lib
        .list(&ImageFilter::all())
        .await
        .unwrap()
        .iter()
        .map(|i| (i.hash().to_string(), i.name().to_string(), i.tags().iter().map(ToString::to_string).collect()))
        .collect();
    rows.sort();
    rows
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_dir(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).unwrap();
        }
    }
}

/// X, B and C all hold `cat`. X is backed up, renames cat to "kitty" and tags it
/// "real", and B takes that. X is then restored, marks and all, so it doesn't notice,
/// and tags cat "fork": C takes that. B and C now hold different histories of X.
struct Forked {
    _tmp: tempfile::TempDir,
    x_root: PathBuf,
    x_id: ReplicaId,
    b: Library,
    c: Library,
    cat: kura_core::Image,
}

async fn forked(trimming_b: bool, fork_renames: bool) -> Forked {
    let tmp = tempfile::tempdir().unwrap();
    let (x_root, backup) = (tmp.path().join("x"), tmp.path().join("backup"));
    let x = open(&x_root).await;
    let x_id = x.sync_status().await.unwrap().replica;
    let b = if trimming_b { open_trimming(&tmp.path().join("b")).await } else { open(&tmp.path().join("b")).await };
    let c = open(&tmp.path().join("c")).await;
    let cat = add(&x, 1, "cat").await;
    b.pull_from(&x).await.unwrap();
    c.pull_from(&x).await.unwrap();
    x.close().await;
    copy_dir(&x_root, &backup);

    let x = open(&x_root).await;
    let _ = x.rename(cat.hash(), name("kitty")).await.unwrap();
    let _ = x.tag(cat.hash(), &[tag("real")]).await.unwrap();
    b.pull_from(&x).await.unwrap();
    x.close().await;

    std::fs::remove_dir_all(&x_root).unwrap();
    copy_dir(&backup, &x_root);
    let x = open(&x_root).await;
    assert_eq!(x.sync_status().await.unwrap().replica, x_id, "the restore went unnoticed");
    let _ = x.tag(cat.hash(), &[tag("fork")]).await.unwrap();
    if fork_renames {
        let _ = x.rename(cat.hash(), name("forky")).await.unwrap();
    }
    c.pull_from(&x).await.unwrap();
    x.close().await;
    Forked { _tmp: tmp, x_root, x_id, b, c, cat }
}

#[tokio::test]
async fn two_devices_holding_different_histories_refuse_each_other_and_say_how_to_repair() {
    let f = forked(false, false).await;
    let err = f.c.pull_from(&f.b).await.unwrap_err();
    assert!(err.to_string().contains("kura sync repair"), "{err}");
    let err = f.b.pull_from(&f.c).await.unwrap_err();
    assert!(err.to_string().contains("kura sync repair"), "{err}");
}

#[tokio::test]
async fn a_repair_takes_the_peers_history_and_keeps_the_forks_edits() {
    let f = forked(false, false).await;
    let report = f.c.repair_from(&f.b).await.unwrap();
    assert_eq!(report.repaired, [f.x_id]);
    assert_eq!(report.reasserted, 1, "the fork's tag is sent on as C's own edit");

    f.b.pull_from(&f.c).await.unwrap();
    f.c.pull_from(&f.b).await.unwrap();
    let rows = view(&f.b).await;
    assert_eq!(rows, view(&f.c).await);
    assert_eq!(rows, [(f.cat.hash().to_string(), "kitty".to_owned(), vec!["fork".to_owned(), "real".to_owned()])]);

    let again = f.c.repair_from(&f.b).await.unwrap();
    assert!(again.repaired.is_empty() && again.reasserted == 0, "{again:?}");
}

#[tokio::test]
async fn the_restored_device_then_catches_up_and_everyone_agrees() {
    let f = forked(false, false).await;
    f.c.repair_from(&f.b).await.unwrap();
    f.b.pull_from(&f.c).await.unwrap();

    let x = open(&f.x_root).await;
    let report = x.pull_from(&f.b).await.unwrap();
    assert!(report.reborn);
    assert_ne!(x.sync_status().await.unwrap().replica, f.x_id);
    for _ in 0..2 {
        f.b.pull_from(&x).await.unwrap();
        f.c.pull_from(&f.b).await.unwrap();
        x.pull_from(&f.c).await.unwrap();
    }
    let rows = view(&f.b).await;
    assert_eq!(rows, view(&f.c).await);
    assert_eq!(rows, view(&x).await);
    assert_eq!(rows[0].2, ["fork", "real"]);
}

#[tokio::test]
async fn a_forks_edit_that_a_later_edit_replaced_is_not_sent_again() {
    let f = forked(false, true).await;
    let _ = f.b.rename(f.cat.hash(), name("tabby")).await.unwrap();
    let report = f.c.repair_from(&f.b).await.unwrap();
    assert_eq!(report.reasserted, 1, "only the fork's tag: B's later rename replaced its rename");
    f.b.pull_from(&f.c).await.unwrap();
    let rows = view(&f.c).await;
    assert_eq!(rows, view(&f.b).await);
    assert_eq!((rows[0].1.as_str(), rows[0].2.clone()), ("tabby", vec!["fork".to_owned(), "real".to_owned()]));
}

#[tokio::test]
async fn a_repair_against_a_peer_that_trimmed_still_converges() {
    let f = forked(true, false).await;
    let report = f.c.repair_from(&f.b).await.unwrap();
    assert_eq!(report.repaired, [f.x_id]);
    f.b.pull_from(&f.c).await.unwrap();
    f.c.pull_from(&f.b).await.unwrap();
    let rows = view(&f.b).await;
    assert_eq!(rows, view(&f.c).await);
    assert_eq!(rows[0].1, "kitty");
    assert_eq!(rows[0].2, ["fork", "real"]);
}

/// A peer whose connection drops after `pulls` pull requests: a repair's cut
/// commits, then the pull that would bring in the peer's history never finishes.
struct CutOff<'a> {
    inner: &'a Library,
    pulls: usize,
    seen: AtomicUsize,
}

impl Peer for CutOff<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.inner.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        if self.seen.fetch_add(1, Ordering::SeqCst) >= self.pulls {
            return Err(kura_core::Error::Sync("connection lost".into()));
        }
        self.inner.pull(have, limit).await
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

fn cut_off(inner: &Library, pulls: usize) -> CutOff<'_> {
    CutOff { inner, pulls, seen: AtomicUsize::new(0) }
}

#[tokio::test]
async fn a_repair_cut_off_midway_sends_the_forks_edit_on_the_next_pull() {
    let f = forked(false, false).await;
    // One pull fetches B's history of X for the cut; the pages after it fail.
    assert!(f.c.repair_from(&cut_off(&f.b, 1)).await.is_err());
    assert_eq!(f.c.sync_status().await.unwrap().vector.seq(f.x_id), 1, "the fork was cut");

    let report = f.c.pull_from(&f.b).await.unwrap();
    assert_eq!(report.reasserted, 1, "the fork's tag is sent on as C's own edit");
    f.b.pull_from(&f.c).await.unwrap();
    let rows = view(&f.b).await;
    assert_eq!(rows, view(&f.c).await);
    assert_eq!(rows[0].2, ["fork", "real"]);
}

/// D also took X's fork, then trimmed it. Both C's and D's repairs are cut off, so
/// each shows the fork's tag with no edit behind it. D's snapshot showing the tag
/// is no proof it travels: C still sends it on.
#[tokio::test]
async fn a_value_waiting_to_be_sent_is_kept_when_a_peers_snapshot_shows_it() {
    let f = forked(false, false).await;
    let d = open_trimming(&f.x_root.with_file_name("d")).await;
    let _ = add(&d, 2, "dog").await;
    let x = open(&f.x_root).await;
    x.pull_from(&d).await.unwrap();
    d.pull_from(&x).await.unwrap(); // D takes X's fork and trims everything X holds
    x.close().await;

    // D's cut first asks from its base, which B refuses, then for B's whole run.
    assert!(d.repair_from(&cut_off(&f.b, 2)).await.is_err());
    assert_eq!(d.sync_status().await.unwrap().vector.seq(f.x_id), 0, "D gave up its trimmed fork");
    assert!(f.c.repair_from(&cut_off(&f.b, 1)).await.is_err());

    let report = f.c.pull_from(&d).await.unwrap();
    assert!(report.snapshot, "C lacks D's trimmed edit, so D answers with a snapshot");
    assert_eq!(report.reasserted, 1, "the fork's tag is still C's to send");
}
