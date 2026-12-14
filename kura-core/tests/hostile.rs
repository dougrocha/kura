mod common;

use std::path::Path;

use common::copy_dir;
use kura_core::{
    Hello, ImageFilter, ImageHash, ImageName, Library, LibraryPaths, Limits, Op, Peer, PullReply, RawEdit,
    SnapshotCursor, Source, Timestamp, VersionVector,
};
use serde_json::{Value, json};

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 3, 9])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

async fn open(root: &Path) -> Library {
    common::open_paths(LibraryPaths::under(root)).await.unwrap()
}

async fn add(lib: &Library, seed: u8, name: &str) -> kura_core::Image {
    lib.add(Source::bytes(png(seed), None), ImageName::parse(name).unwrap(), &[], None).await.unwrap().into_image()
}

async fn names(lib: &Library) -> Vec<String> {
    lib.list(&ImageFilter::all()).await.unwrap().iter().map(|i| i.name().to_string()).collect()
}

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

    async fn pull(
        &self,
        have: &VersionVector,
        limit: usize,
        cursor: Option<&SnapshotCursor>,
    ) -> kura_core::Result<PullReply> {
        let mut value = serde_json::to_value(self.inner.pull(have, limit, cursor).await?).unwrap();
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

/// Opens a library whose clock stands still at `now`. A copy shares its original's
/// sync clock, so on the real clock an edit on each lands in the same millisecond
/// only now and then; standing both clocks at one instant makes that collision
/// happen on every run.
async fn at(paths: LibraryPaths, now: fn() -> Timestamp) -> Library {
    Library::open_with(paths, Limits { now, ..common::quick() }).await.unwrap()
}

fn one_instant() -> Timestamp {
    Timestamp::from_second(1_700_000_000).unwrap()
}

/// A library, and a copy of its folder that keeps its own sync marks, both reading
/// [`one_instant`], after `before` was added to the original.
async fn original_and_copy(tmp: &Path, before: &str) -> (Library, Library, ImageHash) {
    let original = at(LibraryPaths::under(tmp.join("a")), one_instant).await;
    let hash = add(&original, 7, before).await.hash().clone();
    original.close().await;
    copy_dir(&tmp.join("a"), &tmp.join("b"));
    let a = at(LibraryPaths::under(tmp.join("a")), one_instant).await;
    let b = at(LibraryPaths { marks: tmp.join("b-marks"), ..LibraryPaths::under(tmp.join("b")) }, one_instant).await;
    (a, b, hash)
}

async fn sync_both_ways(a: &Library, b: &Library) {
    b.pull_from(a).await.unwrap();
    a.pull_from(b).await.unwrap();
    b.pull_from(a).await.unwrap();
}

#[tokio::test]
async fn a_copy_and_its_original_keep_both_edits_made_in_the_same_millisecond() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, _) = original_and_copy(tmp.path(), "before").await;
    let _ = add(&a, 8, "on-a").await;
    let _ = add(&b, 9, "on-b").await;

    sync_both_ways(&a, &b).await;
    for lib in [&a, &b] {
        let mut got = names(lib).await;
        got.sort();
        assert_eq!(got, ["before", "on-a", "on-b"]);
    }
}

#[tokio::test]
async fn a_copy_and_its_original_agree_on_one_name_given_in_the_same_millisecond() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, hash) = original_and_copy(tmp.path(), "before").await;
    let _ = a.rename(hash.clone(), ImageName::parse("named-on-a").unwrap()).await.unwrap();
    let _ = b.rename(hash, ImageName::parse("named-on-b").unwrap()).await.unwrap();

    sync_both_ways(&a, &b).await;
    let (on_a, on_b) = (names(&a).await, names(&b).await);
    assert_eq!(on_a, on_b, "the two libraries show different names");
    assert!(on_a == ["named-on-a"] || on_a == ["named-on-b"], "{on_a:?}");
}

#[tokio::test]
async fn a_copy_keeps_its_same_millisecond_edit_when_the_original_answers_with_a_snapshot() {
    let tmp = tempfile::tempdir().unwrap();
    let trimming = |paths| Library::open_with(paths, Limits { now: one_instant, keep_ops: 0, ..common::quick() });
    let original = trimming(LibraryPaths::under(tmp.path().join("a"))).await.unwrap();
    let _ = add(&original, 7, "before").await;
    original.close().await;
    copy_dir(&tmp.path().join("a"), &tmp.path().join("b"));
    let a = trimming(LibraryPaths::under(tmp.path().join("a"))).await.unwrap();
    let b = trimming(LibraryPaths { marks: tmp.path().join("b-marks"), ..LibraryPaths::under(tmp.path().join("b")) })
        .await
        .unwrap();
    let _ = add(&a, 8, "on-a").await;
    let _ = add(&b, 9, "on-b").await;
    // Once a third library holds a's edits, a trims them, so it answers the copy
    // with a snapshot whose history starts at a's colliding edit.
    let c = trimming(LibraryPaths::under(tmp.path().join("c"))).await.unwrap();
    c.pull_from(&a).await.unwrap();
    a.pull_from(&c).await.unwrap();

    let first = b.pull_from(&a).await.unwrap();
    assert!(first.snapshot && first.reborn, "{first:?}");
    a.pull_from(&b).await.unwrap();
    b.pull_from(&a).await.unwrap();
    for lib in [&a, &b] {
        let mut got = names(lib).await;
        got.sort();
        assert_eq!(got, ["before", "on-a", "on-b"]);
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
    let a = open(&tmp.path().join("a")).await;
    let t = Timestamp::from_second(1_700_000_000).unwrap();
    let _ = a.add(Source::bytes(png(1), None), ImageName::parse("cat").unwrap(), &[], Some(t)).await.unwrap();
    let years: [fn(&mut Value); 2] = [|r| redate(r, "-009999-01-01T00:00:00Z"), |r| redate(r, "9999-12-31T23:59:59Z")];
    for (i, reply) in years.into_iter().enumerate() {
        let b = open(&tmp.path().join(format!("b{i}"))).await;
        let result = b.pull_from(&Liar { inner: &a, hello: keep, reply }).await;
        assert!(result.is_ok(), "{result:?}");
    }
}

async fn open_trimming(root: &Path) -> Library {
    let limits = Limits { keep_ops: 0, ..common::quick() };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

async fn trimmed_with_one_image(tmp: &Path) -> Library {
    let (mine, other) = (open_trimming(&tmp.join("trimmed")).await, open(&tmp.join("other")).await);
    let _ = add(&mine, 5, "cat").await;
    other.pull_from(&mine).await.unwrap();
    mine.pull_from(&other).await.unwrap();
    assert_eq!(mine.sync_status().await.unwrap().ops_held, 0, "trimmed, so a new device gets a snapshot");
    mine
}

#[tokio::test]
async fn a_snapshot_doc_with_a_stamp_ahead_of_the_snapshots_vector_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_one_image(tmp.path()).await;
    let mine = open(&tmp.path().join("mine")).await;

    let honest = Liar { inner: &theirs, hello: keep, reply: keep };
    assert!(mine.pull_from(&honest).await.unwrap().snapshot, "the unbumped snapshot is taken");

    let mine = open(&tmp.path().join("fresh")).await;
    let liar = Liar {
        inner: &theirs,
        hello: keep,
        reply: |reply| {
            let Some(snapshot) = reply.get_mut("snapshot") else { return };
            let stamp = &mut snapshot["docs"][0][1]["name"]["stamp"];
            let (wall, rest) = stamp.as_str().and_then(|s| s.split_once('.')).expect("a stamp is wall.counter.replica");
            let wall = u64::from_str_radix(wall, 16).unwrap();
            *stamp = json!(format!("{:016x}.{rest}", wall + 1));
        },
    };
    let err = mine.pull_from(&liar).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert!(names(&mine).await.is_empty());
}

fn unknown_kind(reply: &mut Value) {
    ops(reply)[0]["body"] = json!({"kind": "sparkle", "image": "x"});
}

#[tokio::test]
async fn an_op_of_an_unknown_kind_is_stored_and_passed_on_but_not_applied() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = open(&tmp.path().join("theirs")).await;
    let _ = add(&theirs, 6, "cat").await;
    let (mine, third) = (open(&tmp.path().join("mine")).await, open(&tmp.path().join("third")).await);

    let report = mine.pull_from(&Liar { inner: &theirs, hello: keep, reply: unknown_kind }).await.unwrap();
    assert_eq!((report.applied, report.skipped), (0, 1));
    assert!(names(&mine).await.is_empty(), "not applied");
    assert_eq!(mine.sync_status().await.unwrap().ops_held, 1, "stored");

    let report = third.pull_from(&mine).await.unwrap();
    assert_eq!((report.applied, report.skipped), (0, 1), "passed on");
    assert_eq!(third.sync_status().await.unwrap().vector, mine.sync_status().await.unwrap().vector);
}

#[tokio::test]
async fn an_op_body_over_the_size_limit_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = open(&tmp.path().join("theirs")).await;
    let _ = add(&theirs, 6, "cat").await;
    let mine = open(&tmp.path().join("mine")).await;
    let liar = Liar {
        inner: &theirs,
        hello: keep,
        reply: |reply| ops(reply)[0]["body"] = json!({"kind": "sparkle", "padding": "x".repeat(64 * 1024)}),
    };
    let err = mine.pull_from(&liar).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert_eq!(mine.sync_status().await.unwrap().ops_held, 0, "nothing was stored");
}

#[tokio::test]
async fn serving_a_pull_works_while_another_connection_holds_the_write_lock() {
    use sqlx::{Connection, SqliteConnection};

    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("lib")).await;
    let _ = add(&lib, 6, "cat").await;

    let db = format!("sqlite://{}", tmp.path().join("lib/data/kura.db").display());
    let mut writer = SqliteConnection::connect(&db).await.unwrap();
    sqlx::query("BEGIN IMMEDIATE").execute(&mut writer).await.unwrap();

    let serve = async { lib.sync_pull(&VersionVector::default(), None).await.unwrap() };
    // Waiting for the write lock would end in SQLite's busy error, and the unwrap
    // above fails the test, with no deadline for a slow machine to miss.
    let reply = serve.await;
    assert!(matches!(reply, PullReply::Ops { ref ops, .. } if ops.len() == 1));
    sqlx::query("ROLLBACK").execute(&mut writer).await.unwrap();
}

#[tokio::test]
async fn a_snapshot_that_fails_to_apply_leaves_no_files_behind() {
    use sqlx::{Connection, SqliteConnection};

    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_one_image(tmp.path()).await;
    let mine = open(&tmp.path().join("mine")).await;

    let db = format!("sqlite://{}", tmp.path().join("mine/data/kura.db").display());
    let mut conn = SqliteConnection::connect(&db).await.unwrap();
    sqlx::query("CREATE TRIGGER refuse_images BEFORE INSERT ON images BEGIN SELECT RAISE(ABORT, 'refused'); END")
        .execute(&mut conn)
        .await
        .unwrap();

    assert!(mine.pull_from(&theirs).await.is_err());
    assert!(names(&mine).await.is_empty());
    let found = mine.check().await.unwrap();
    assert!(found.orphan_files.is_empty(), "{:?}", found.orphan_files);
}

async fn open_paging(root: &Path, pull_page: usize) -> Library {
    let limits = Limits { pull_page, ..common::quick() };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

async fn theirs_with(tmp: &Path, images: u8) -> Library {
    let theirs = open(&tmp.join("theirs")).await;
    for seed in 0..images {
        let _ = add(&theirs, seed, &format!("image-{seed}")).await;
    }
    theirs
}

#[tokio::test]
async fn a_pull_of_many_pages_applies_every_page() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = theirs_with(tmp.path(), 5).await;
    let mine = open_paging(&tmp.path().join("mine"), 2).await;

    let report = mine.pull_from(&theirs).await.unwrap();
    assert_eq!(report.applied, 5);
    assert_eq!(mine.sync_status().await.unwrap().vector, theirs.sync_status().await.unwrap().vector);
    assert_eq!(names(&mine).await.len(), 5);
}

struct Tamper<'a> {
    inner: &'a Library,
    ops: fn(&mut Vec<Op<RawEdit>>),
}

impl Peer for Tamper<'_> {
    async fn hello(&self) -> kura_core::Result<Hello> {
        self.inner.hello().await
    }

    async fn pull(
        &self,
        have: &VersionVector,
        limit: usize,
        cursor: Option<&SnapshotCursor>,
    ) -> kura_core::Result<PullReply> {
        let mut reply = self.inner.pull(have, limit, cursor).await?;
        if let PullReply::Ops { ops, .. } = &mut reply {
            (self.ops)(ops);
        }
        Ok(reply)
    }

    async fn file(&self, hash: &ImageHash) -> kura_core::Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

#[tokio::test]
async fn an_op_that_breaks_the_chain_on_a_later_page_is_refused_and_keeps_the_pages_before_it() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = theirs_with(tmp.path(), 5).await;
    let mine = open_paging(&tmp.path().join("mine"), 2).await;
    let liar = Tamper {
        inner: &theirs,
        ops: |ops| {
            for op in ops.iter_mut().filter(|op| op.seq == 3) {
                op.prev = op.hash();
            }
        },
    };

    let err = mine.pull_from(&liar).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert_eq!(mine.sync_status().await.unwrap().ops_held, 2, "the first page was kept, the second refused whole");
    assert_eq!(names(&mine).await.len(), 2);

    mine.pull_from(&theirs).await.unwrap();
    assert_eq!(mine.sync_status().await.unwrap().vector, theirs.sync_status().await.unwrap().vector);
}

#[tokio::test]
async fn an_op_sent_again_with_other_contents_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = theirs_with(tmp.path(), 2).await;
    let mine = open_paging(&tmp.path().join("mine"), 2).await;
    mine.pull_from(&theirs).await.unwrap();
    let _ = add(&theirs, 9, "third").await;

    let liar = Tamper { inner: &theirs, ops: |ops| ops[0].seq = 1 };
    let err = mine.pull_from(&liar).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert_eq!(mine.sync_status().await.unwrap().ops_held, 2);
}

#[tokio::test]
async fn an_op_that_skips_ahead_of_the_log_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = theirs_with(tmp.path(), 3).await;
    let mine = open_paging(&tmp.path().join("mine"), 2).await;
    let liar = Tamper {
        inner: &theirs,
        ops: |ops| {
            ops.remove(0);
        },
    };

    let err = mine.pull_from(&liar).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::Sync(_)), "{err:?}");
    assert_eq!(mine.sync_status().await.unwrap().ops_held, 0);
}
