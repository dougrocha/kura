use std::{
    path::Path,
    sync::atomic::{AtomicUsize, Ordering},
};

use kura_core::{
    Hello, ImageFilter, ImageHash, ImageName, Library, LibraryPaths, Limits, Peer, PullReply, Result, Source, Tag,
    VersionVector,
};

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 7, 0])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}
fn tag(s: &str) -> Tag {
    Tag::parse(s).unwrap()
}
fn name(s: &str) -> ImageName {
    ImageName::parse(s).unwrap()
}
/// Pages of 5 edits, so a backlog of a few dozen spans several pages.
const SMALL_PAGES: Limits = Limits { max_image_bytes: 50 * 1024 * 1024, keep_ops: 1000, pull_page: 5 };

async fn open(root: &Path) -> Library {
    Library::open_with(LibraryPaths::under(root), SMALL_PAGES).await.unwrap()
}
async fn open_trimming(root: &Path) -> Library {
    let limits = Limits { keep_ops: 0, ..SMALL_PAGES };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}
async fn add(lib: &Library, seed: u8, as_name: &str) -> kura_core::Image {
    lib.add(Source::bytes(png(seed), None), name(as_name), &[], None).await.unwrap().into_image()
}
async fn names(lib: &Library) -> Vec<String> {
    let mut n: Vec<String> =
        lib.list(&ImageFilter::all()).await.unwrap().iter().map(|i| i.name().to_string()).collect();
    n.sort();
    n
}
fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_dir(&entry.path(), &target);
        } else if entry.file_name() != "kura.lock" {
            std::fs::copy(entry.path(), &target).unwrap();
        }
    }
}

/// A (restored from a backup that missed A2 and later) pulls from B, which made a later rename.
/// Returns (A's names, B's names, whether A was reborn and how many values it re-sent)
async fn restore_scenario(b_trims: bool, backlog: usize) -> (Vec<String>, Vec<String>, (bool, usize)) {
    let tmp = tempfile::tempdir().unwrap();
    let live = tmp.path().join("a");
    let backup = tmp.path().join("backup");
    let a = open(&live).await;
    let old_id = a.sync_status().await.unwrap().replica;
    let b = if b_trims { open_trimming(&tmp.path().join("b")).await } else { open(&tmp.path().join("b")).await };
    let cat = add(&a, 1, "cat").await;
    copy_dir(&live, &backup);
    let _ = a.rename(cat.hash(), name("kitty")).await.unwrap(); // A op 2
    b.pull_from(&a).await.unwrap();
    let _ = b.rename(cat.hash(), name("tabby")).await.unwrap(); // B's later edit
    a.close().await;

    if backlog > 0 {
        // a third device C whose id sorts before A's, with a big backlog B holds and A lacks
        let mut n = 0;
        let c = loop {
            let c = open(&tmp.path().join(format!("c{n}"))).await;
            if c.sync_status().await.unwrap().replica < old_id {
                break c;
            }
            n += 1;
        };
        let img = add(&c, 9, "bird").await;
        for i in 0..backlog {
            if i % 2 == 0 {
                let _ = c.tag(img.hash(), &[tag("x")]).await.unwrap();
            } else {
                let _ = c.untag(img.hash(), &tag("x")).await.unwrap();
            }
        }
        b.pull_from(&c).await.unwrap();
    }

    std::fs::remove_dir_all(&live).unwrap();
    copy_dir(&backup, &live);
    let a = open(&live).await;
    let report = a.pull_from(&b).await.unwrap();
    b.pull_from(&a).await.unwrap();
    a.pull_from(&b).await.unwrap();
    (names(&a).await, names(&b).await, (report.reborn, report.reasserted))
}

#[tokio::test]
async fn a_restore_against_a_trimmed_peer_keeps_the_later_rename() {
    let (a, b, reborn) = restore_scenario(true, 0).await;
    // B trimmed A's history, so A drops all of its own and re-sends the one value no
    // edit it now holds carries: a duplicate, never a loss.
    assert_eq!(reborn, (true, 1));
    assert_eq!(a, ["tabby"]);
    assert_eq!(b, ["tabby"]);
}

#[tokio::test]
async fn a_restore_against_a_big_backlog_keeps_the_later_rename() {
    let (a, b, reborn) = restore_scenario(false, 21).await;
    assert_eq!(reborn, (true, 0), "nothing written since the restore, nothing to re-send");
    assert_eq!(a.iter().filter(|n| *n == "tabby").count(), 1);
    assert_eq!(b.iter().filter(|n| *n == "tabby").count(), 1);
}

// ---- a peer that never makes progress
struct Stuck<'a>(&'a Library, AtomicUsize);
impl Peer for Stuck<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.0.hello().await
    }
    async fn pull(&self, _have: &VersionVector, _limit: usize) -> Result<PullReply> {
        self.1.fetch_add(1, Ordering::SeqCst);
        Ok(PullReply::Ops { ops: vec![], complete: false })
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.0.file(hash).await
    }
}

#[tokio::test]
async fn a_peer_that_never_completes_is_an_error() {
    let tmp = tempfile::tempdir().unwrap();
    let a = open(&tmp.path().join("a")).await;
    let b = open(&tmp.path().join("b")).await;
    add(&b, 1, "cat").await;
    let stuck = Stuck(&b, AtomicUsize::new(0));
    let _t = std::time::Instant::now();
    let r = a.pull_from(&stuck).await;
    assert!(r.is_err(), "a peer that never completes and never sends ops should be an error, not success");
}

// ---- double recovery: two pulls (CLI + serve loop) both see the restore
struct Hook<'a> {
    inner: &'a Library,
    me: &'a Library,
    fired: AtomicUsize,
    r1: std::sync::Mutex<Option<kura_core::ReplicaId>>,
}
impl Peer for Hook<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.inner.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        let reply = self.inner.pull(have, limit).await?;
        // while the first recovery waits for this reply, a second pull runs to the end
        if self.fired.fetch_add(1, Ordering::SeqCst) == 0 {
            let _second = self.me.pull_from(self.inner).await.unwrap();
            let r1 = self.me.sync_status().await.unwrap().replica;
            self.r1.lock().unwrap().replace(r1);
        }
        Ok(reply)
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

#[tokio::test]
async fn two_pulls_recovering_at_once_rebirth_once() {
    let tmp = tempfile::tempdir().unwrap();
    let live = tmp.path().join("a");
    let a = open(&live).await;
    let b = open(&tmp.path().join("b")).await;
    let cat = add(&a, 1, "cat").await;
    copy_dir(&live, &tmp.path().join("backup"));
    let _ = a.tag(cat.hash(), &[tag("lost")]).await.unwrap();
    b.pull_from(&a).await.unwrap();
    a.close().await;
    std::fs::remove_dir_all(&live).unwrap();
    copy_dir(&tmp.path().join("backup"), &live);
    let a = open(&live).await;
    let _original = a.sync_status().await.unwrap().replica;
    let _ = a.tag(cat.hash(), &[tag("after-restore")]).await.unwrap(); // a post-restore edit, forked

    let hook = Hook { inner: &b, me: &a, fired: AtomicUsize::new(0), r1: Default::default() };
    let _first = a.pull_from(&hook).await.unwrap();
    let status = a.sync_status().await.unwrap();
    let r1 = hook.r1.lock().unwrap().unwrap();
    assert_eq!(status.replica, r1, "the second recovery must notice the first already took a new id");
}

// ---- stale peer rows block trimming forever
// ---- two first pulls at once
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn two_first_pulls_at_once() {
    let mut failures = 0;
    for _round in 0..5 {
        let tmp = tempfile::tempdir().unwrap();
        let a = open(&tmp.path().join("a")).await;
        let b = open(&tmp.path().join("b")).await;
        for i in 0..5 {
            add(&b, i, &format!("img{i}")).await;
        }
        let (x, y) = tokio::join!(a.pull_from(&b), a.pull_from(&b));
        if x.is_err() || y.is_err() {
            eprintln!("{x:?} {y:?}");
            failures += 1;
        }
    }
    assert_eq!(failures, 0);
}

// ---- peer that fails on its Nth pull / file
struct Flaky<'a> {
    inner: &'a Library,
    pulls: AtomicUsize,
    fail_pull_at: usize,
    no_files: std::sync::atomic::AtomicBool,
}
impl Peer for Flaky<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.inner.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        if self.pulls.fetch_add(1, Ordering::SeqCst) + 1 == self.fail_pull_at {
            return Err(kura_core::Error::Sync("peer died".into()));
        }
        self.inner.pull(have, limit).await
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        if self.no_files.load(Ordering::SeqCst) {
            return Ok(None);
        }
        self.inner.file(hash).await
    }
}

async fn assert_every_row_has_its_file(lib: &Library) {
    for image in lib.list(&ImageFilter::all()).await.unwrap() {
        assert!(lib.path_of(&image).exists(), "row {} without its file", image.name());
    }
}

#[tokio::test]
async fn a_pull_cut_off_halfway_recovers() {
    let tmp = tempfile::tempdir().unwrap();
    let a = open(&tmp.path().join("a")).await;
    let b = open(&tmp.path().join("b")).await;
    for i in 0..30u8 {
        add(&b, i, &format!("img{i}")).await;
    }
    for _ in 0..6 {
        let img = b.list(&ImageFilter::all()).await.unwrap()[0].hash().clone();
        let _ = b.tag(img.clone(), &[tag("x")]).await.unwrap();
        let _ = b.untag(img, &tag("x")).await.unwrap();
    }
    let flaky = Flaky { inner: &b, pulls: AtomicUsize::new(0), fail_pull_at: 2, no_files: false.into() };
    let r = a.pull_from(&flaky).await;
    assert!(r.is_err());
    assert_every_row_has_its_file(&a).await;
    let _held = a.sync_status().await.unwrap().ops_held;
    a.pull_from(&b).await.unwrap();
    assert_every_row_has_its_file(&a).await;
    assert_eq!(a.sync_status().await.unwrap().vector, b.sync_status().await.unwrap().vector);
    assert_eq!(names(&a).await, names(&b).await);
}

#[tokio::test]
async fn files_that_arrive_late_are_fetched_by_the_next_pull() {
    let tmp = tempfile::tempdir().unwrap();
    let a = open(&tmp.path().join("a")).await;
    let b = open(&tmp.path().join("b")).await;
    add(&b, 1, "cat").await;
    let flaky = Flaky { inner: &b, pulls: AtomicUsize::new(0), fail_pull_at: 0, no_files: true.into() };
    a.pull_from(&flaky).await.unwrap();
    assert!(names(&a).await.is_empty(), "no row without its file");
    a.pull_from(&b).await.unwrap(); // nothing new to pull, but the file is waiting
    assert_eq!(names(&a).await, ["cat"]);
    assert_every_row_has_its_file(&a).await;
}

// ---- a page that fails after its files were promoted
struct Poison<'a>(&'a Library);
impl Peer for Poison<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.0.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        match self.0.pull(have, limit).await? {
            PullReply::Ops { mut ops, complete } => {
                // a second copy of the first op under the same id, with a different body
                let mut v = serde_json::to_value(&ops[0]).unwrap();
                v["body"]["name"] = "different".into();
                ops.push(serde_json::from_value(v).unwrap());
                Ok(PullReply::Ops { ops, complete })
            }
            other => Ok(other),
        }
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.0.file(hash).await
    }
}

#[tokio::test]
async fn a_failed_page_leaves_no_files_behind() {
    let tmp = tempfile::tempdir().unwrap();
    let a = open(&tmp.path().join("a")).await;
    let b = open(&tmp.path().join("b")).await;
    add(&b, 1, "cat").await;
    let r = a.pull_from(&Poison(&b)).await;
    assert!(r.is_err());
    assert!(names(&a).await.is_empty());
    let pics: Vec<_> = std::fs::read_dir(tmp.path().join("a/pictures"))
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| !n.starts_with('.'))
        .collect();
    assert!(pics.is_empty(), "rolled back, but the promoted file stayed: {pics:?}");
}

#[test]
fn a_library_in_its_own_folder_keeps_its_marks_outside_it() {
    let root = std::path::PathBuf::from("/somewhere/memes");
    let paths = LibraryPaths::resolve(Some(&root), None, &kura_core::Config::default()).unwrap();
    assert!(!paths.marks.starts_with(&root));
    assert!(!paths.device.starts_with(&root));
}

#[test]
fn a_state_folder_holds_the_device_and_its_marks_apart_from_the_library() {
    let root = std::path::PathBuf::from("/somewhere/memes");
    let state = std::path::PathBuf::from("/elsewhere/second-device");
    let paths = LibraryPaths::resolve(Some(&root), Some(&state), &kura_core::Config::default()).unwrap();
    assert!(paths.device.starts_with(&state) && paths.marks.starts_with(&state));
    assert!(paths.data.starts_with(&root));
}
