use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicUsize, Ordering},
};

use crate::common::copy_dir;
use kura_core::{
    Hello, ImageFilter, ImageHash, ImageName, Library, LibraryPaths, Limits, Peer, PullReply, ReplicaId, Result,
    SnapshotCursor, Source, Tag, Timestamp, VersionVector,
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
    crate::common::open_paths(LibraryPaths::under(root)).await.unwrap()
}

async fn open_trimming(root: &Path) -> Library {
    Library::open_with(LibraryPaths::under(root), Limits { keep_ops: 0, ..crate::common::quick() }).await.unwrap()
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
async fn two_devices_holding_different_histories_refuse_each_other() {
    let f = forked(false, false).await;
    let (b_before, c_before) = (view(&f.b).await, view(&f.c).await);
    let err = f.c.pull_from(&f.b).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::HistoryDiverged(_)), "{err:?}");
    let err = f.b.pull_from(&f.c).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert_eq!((view(&f.b).await, view(&f.c).await), (b_before, c_before), "a refused pull changes nothing");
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

async fn open_with_clock(root: &Path, now: fn() -> Timestamp) -> Library {
    let limits = Limits { now, replica: Some(ReplicaId::from_bytes([1; 32])), ..crate::common::quick() };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

fn a_minute_fast() -> Timestamp {
    static AT: std::sync::OnceLock<Timestamp> = std::sync::OnceLock::new();
    *AT.get_or_init(|| Timestamp::from_second(Timestamp::now().as_second() + 60).unwrap())
}

#[tokio::test]
async fn a_repair_after_newer_edits_leaves_new_devices_able_to_sync_and_an_unseen_delete_in_force() {
    let f = forked(true, true).await;
    let c_root = f._tmp.path().join("c");
    f.c.close().await;
    let c = open_with_clock(&c_root, a_minute_fast).await;
    let dog = add(&c, 2, "dog").await;
    let offline =
        open_with_clock(&f._tmp.path().join("offline"), || Timestamp::from_second(1_700_000_000).unwrap()).await;
    offline.pull_from(&c).await.unwrap();
    offline.delete(dog.hash()).await.unwrap();

    c.repair_from(&f.b).await.unwrap();
    let new = open(&f._tmp.path().join("new")).await;
    assert!(new.pull_from(&c).await.unwrap().snapshot);
    assert_eq!(view(&new).await, view(&c).await);

    offline.repair_from(&c).await.unwrap();
    c.pull_from(&offline).await.unwrap();
    for lib in [&c, &offline] {
        let rows = view(lib).await;
        assert!(rows.iter().all(|row| row.0 != dog.hash().to_string()), "the delete still wins: {rows:?}");
    }
}

#[tokio::test]
async fn edits_a_repair_re_sent_survive_the_repaired_device_being_restored() {
    let f = forked(false, true).await;
    let (d_root, backup) = (f._tmp.path().join("d"), f._tmp.path().join("d-backup"));
    let d = open_with_clock(&d_root, a_minute_fast).await;
    let dog = add(&d, 2, "dog").await;
    d.close().await;
    copy_dir(&d_root, &backup);

    let d = open_with_clock(&d_root, a_minute_fast).await;
    d.pull_from(&open(&f.x_root).await).await.unwrap();
    assert_eq!(d.repair_from(&f.b).await.unwrap().reasserted, 2);
    let e = open(&f._tmp.path().join("e")).await;
    e.pull_from(&d).await.unwrap();
    d.close().await;

    std::fs::remove_dir_all(&d_root).unwrap();
    copy_dir(&backup, &d_root);
    let d = open_with_clock(&d_root, a_minute_fast).await;
    let _ = d.tag(dog.hash(), &[tag("other")]).await.unwrap();
    d.pull_from(&f.b).await.unwrap();
    e.pull_from(&d).await.unwrap();
    d.pull_from(&e).await.unwrap();
    assert_eq!(view(&d).await, view(&e).await);
    assert!(view(&d).await.iter().any(|row| row.1 == "forky" && row.2 == ["fork", "real"]));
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

struct CutOff<'a> {
    inner: &'a Library,
    pulls: usize,
    seen: AtomicUsize,
}

impl Peer for CutOff<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.inner.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize, cursor: Option<&SnapshotCursor>) -> Result<PullReply> {
        if self.seen.fetch_add(1, Ordering::SeqCst) >= self.pulls {
            return Err(kura_core::Error::Sync("connection lost".into()));
        }
        self.inner.pull(have, limit, cursor).await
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
    assert!(f.c.repair_from(&cut_off(&f.b, 1)).await.is_err());
    assert_eq!(f.c.sync_status().await.unwrap().vector.seq(f.x_id), 1, "the fork was cut");

    let report = f.c.pull_from(&f.b).await.unwrap();
    assert_eq!(report.reasserted, 1, "the fork's tag is sent on as C's own edit");
    f.b.pull_from(&f.c).await.unwrap();
    let rows = view(&f.b).await;
    assert_eq!(rows, view(&f.c).await);
    assert_eq!(rows[0].2, ["fork", "real"]);
}

#[tokio::test]
async fn a_value_waiting_to_be_sent_is_kept_when_a_peers_snapshot_shows_it() {
    let f = forked(false, false).await;
    let d = open_trimming(&f.x_root.with_file_name("d")).await;
    let _ = add(&d, 2, "dog").await;
    let x = open(&f.x_root).await;
    x.pull_from(&d).await.unwrap();
    d.pull_from(&x).await.unwrap();
    x.close().await;

    assert!(d.repair_from(&cut_off(&f.b, 2)).await.is_err());
    assert_eq!(d.sync_status().await.unwrap().vector.seq(f.x_id), 0, "D gave up its trimmed fork");
    assert!(f.c.repair_from(&cut_off(&f.b, 1)).await.is_err());

    let report = f.c.pull_from(&d).await.unwrap();
    assert!(report.snapshot, "C lacks D's trimmed edit, so D answers with a snapshot");
    assert_eq!(report.reasserted, 1, "the fork's tag is still C's to send");
}

struct FailsFirstPull<'a> {
    inner: &'a Library,
    failed: std::sync::atomic::AtomicBool,
}

impl Peer for FailsFirstPull<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.inner.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize, cursor: Option<&SnapshotCursor>) -> Result<PullReply> {
        if !self.failed.swap(true, Ordering::SeqCst) {
            return Err(kura_core::Error::Sync("connection lost".into()));
        }
        self.inner.pull(have, limit, cursor).await
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

#[tokio::test]
async fn a_peer_failing_for_another_reason_is_not_taken_as_refusing_the_fork() {
    let f = forked(false, false).await;
    let d = open_trimming(&f.x_root.with_file_name("d")).await;
    let _ = add(&d, 2, "dog").await;
    let x = open(&f.x_root).await;
    x.pull_from(&d).await.unwrap();
    d.pull_from(&x).await.unwrap();
    x.close().await;
    let before = d.sync_status().await.unwrap().vector;

    let peer = FailsFirstPull { inner: &f.b, failed: false.into() };
    let err = d.repair_from(&peer).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert_eq!(d.sync_status().await.unwrap().vector, before, "nothing was cut");

    d.repair_from(&f.b).await.unwrap();
    assert_eq!(d.sync_status().await.unwrap().vector.seq(f.x_id), f.b.sync_status().await.unwrap().vector.seq(f.x_id));
}

#[tokio::test]
async fn a_re_sent_value_loses_to_an_edit_made_after_it_on_a_device_that_has_not_synced_since() {
    let f = forked(false, true).await;
    let d = open(&f.x_root.with_file_name("d")).await;
    d.pull_from(&f.b).await.unwrap();
    let _ = d.rename(f.cat.hash(), name("dolly")).await.unwrap();

    let report = f.c.repair_from(&f.b).await.unwrap();
    assert_eq!(report.reasserted, 2, "the fork's tag and its rename");
    d.pull_from(&f.c).await.unwrap();
    f.c.pull_from(&d).await.unwrap();
    f.b.pull_from(&f.c).await.unwrap();

    for lib in [&d, &f.c, &f.b] {
        assert_eq!(
            view(lib).await,
            [(f.cat.hash().to_string(), "dolly".to_owned(), vec!["fork".to_owned(), "real".to_owned()])]
        );
    }
}

async fn open_as(root: &Path, id: u8, now: fn() -> Timestamp) -> Library {
    let limits = Limits { now, replica: Some(ReplicaId::from_bytes([id; 32])), ..crate::common::quick() };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

#[tokio::test]
async fn a_repair_keeps_unseen_history_after_an_offline_delete_of_the_fork() {
    for (repairer, own_edit) in [(0x00, false), (0xff, false), (0x00, true), (0xff, true)] {
        let f = forked(false, true).await;
        let c = open_as(&f._tmp.path().join("repairer"), repairer, Timestamp::now).await;
        c.pull_from(&open(&f.x_root).await).await.unwrap();
        let slow = || Timestamp::from_second(1_700_000_000).unwrap();
        let offline = open_as(&f._tmp.path().join("offline"), 0x80, slow).await;
        offline.pull_from(&c).await.unwrap();
        offline.delete(f.cat.hash()).await.unwrap();
        if own_edit {
            add(&c, 2, "dog").await;
        }

        c.repair_from(&f.b).await.unwrap();
        offline.repair_from(&c).await.unwrap();
        c.pull_from(&offline).await.unwrap();
        let rows = view(&c).await;
        assert_eq!(rows, view(&offline).await);
        // Offline deleted the fork it had seen. Repair then reveals `kitty`/`real` from
        // the history that fork replaced, which that delete never observed.
        let cat = rows.iter().find(|row| row.0 == f.cat.hash().to_string());
        assert_eq!(cat.map(|row| row.1.as_str()), Some("forky"), "{repairer:02x} {own_edit}: {rows:?}");
        assert_eq!(cat.map(|row| row.2.as_slice()), Some(["fork".to_owned(), "real".to_owned()].as_slice()));
    }
}

#[tokio::test]
async fn a_snapshot_that_hides_a_restored_devices_split_history_loses_no_edit() {
    for how in ["pull", "repair", "interrupted repair"] {
        hidden_split(how).await;
    }
}

struct DropsSnapshots<'a>(&'a Library);

impl Peer for DropsSnapshots<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.0.hello().await
    }
    async fn pull(&self, have: &VersionVector, limit: usize, cursor: Option<&SnapshotCursor>) -> Result<PullReply> {
        match self.0.pull(have, limit, cursor).await? {
            PullReply::Snapshot(_) if cursor.is_some() => Err(kura_core::Error::Sync("the connection dropped".into())),
            reply => Ok(reply),
        }
    }
    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.0.file(hash).await
    }
}

async fn hidden_split(how: &str) {
    let tmp = tempfile::tempdir().unwrap();
    let (live, backup) = (tmp.path().join("x"), tmp.path().join("x-backup"));
    let early = || Timestamp::from_second(1_700_000_000).unwrap();
    let limits = Limits { keep_ops: 0, now: early, ..crate::common::quick() };
    let x = Library::open_with(LibraryPaths::under(&live), limits).await.unwrap();
    let cat = add(&x, 1, "cat").await;
    x.close().await;
    copy_dir(&live, &backup);
    let x = Library::open_with(LibraryPaths::under(&live), limits).await.unwrap();
    let _ = x.tag(cat.hash(), &[tag("before")]).await.unwrap();
    add(&x, 2, "dog").await;
    let bird = add(&x, 3, "bird").await;
    let phone = open(&tmp.path().join("phone")).await;
    phone.pull_from(&x).await.unwrap();
    x.close().await;

    std::fs::remove_dir_all(&live).unwrap();
    copy_dir(&backup, &live);
    let x = open_trimming(&live).await;
    for later in ["one", "two", "three"] {
        let _ = x.tag(cat.hash(), &[tag(later)]).await.unwrap();
    }
    let added_again = add(&x, 3, "bird").await;
    assert!(added_again.created_at() > bird.created_at());
    let mac = open(&tmp.path().join("mac")).await;
    mac.pull_from(&x).await.unwrap();
    x.pull_from(&mac).await.unwrap();

    if how == "interrupted repair" {
        phone.repair_from(&DropsSnapshots(&x)).await.unwrap_err();
    }
    let report = if how == "repair" { phone.repair_from(&x).await } else { phone.pull_from(&x).await }.unwrap();
    assert!(report.snapshot);
    x.pull_from(&phone).await.unwrap();
    mac.pull_from(&x).await.unwrap();
    let rows = view(&phone).await;
    assert_eq!(rows, view(&x).await);
    assert_eq!(rows, view(&mac).await);
    let mut names: Vec<_> = rows.iter().map(|row| row.1.as_str()).collect();
    names.sort_unstable();
    assert_eq!(names, ["bird", "cat", "dog"]);
    for lib in [&phone, &x, &mac] {
        let images = lib.list(&ImageFilter::all()).await.unwrap();
        let found = images.iter().find(|image| image.hash() == bird.hash()).unwrap();
        assert_eq!(found.created_at(), bird.created_at(), "every device keeps the first date, {how}");
    }
    assert_eq!(rows.iter().find(|row| row.1 == "cat").unwrap().2, ["before", "one", "three", "two"]);
    assert_eq!(phone.pull_from(&x).await.unwrap().reasserted, 0);
}

#[tokio::test]
async fn an_image_kept_by_a_later_edit_reaches_a_restored_device_that_lost_it() {
    let tmp = tempfile::tempdir().unwrap();
    let (live, backup) = (tmp.path().join("x"), tmp.path().join("x-backup"));
    let x = open_trimming(&live).await;
    let cat = add(&x, 1, "cat").await;
    x.close().await;
    copy_dir(&live, &backup);
    let x = open_trimming(&live).await;
    let owl = add(&x, 4, "owl").await;
    let friend = open_with_clock(&tmp.path().join("friend"), a_minute_fast).await;
    friend.pull_from(&x).await.unwrap();
    x.delete(owl.hash()).await.unwrap();
    let _ = friend.rename(owl.hash(), name("kept")).await.unwrap();
    x.pull_from(&friend).await.unwrap();
    let phone = open(&tmp.path().join("phone")).await;
    phone.pull_from(&friend).await.unwrap();
    phone.pull_from(&x).await.unwrap();
    assert_eq!(view(&phone).await.len(), 2);
    x.close().await;

    std::fs::remove_dir_all(&live).unwrap();
    copy_dir(&backup, &live);
    let x = open_trimming(&live).await;
    for later in ["one", "two", "three", "four"] {
        let _ = x.tag(cat.hash(), &[tag(later)]).await.unwrap();
    }
    let mac = open(&tmp.path().join("mac")).await;
    mac.pull_from(&x).await.unwrap();
    x.pull_from(&mac).await.unwrap();

    phone.pull_from(&x).await.unwrap();
    x.pull_from(&phone).await.unwrap();
    assert_eq!(view(&x).await, view(&phone).await);
    assert!(view(&x).await.iter().any(|row| row.1 == "kept"));
    assert!(x.file(owl.hash()).await.unwrap().is_some());
}
