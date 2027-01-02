use std::path::Path;

use crate::common::{assert_every_row_has_its_file, copy_dir};
use kura_core::{
    CaptionEdit, CaptionText, Engine, Hello, ImageFilter, ImageName, Library, LibraryPaths, NewName, Peer, PullReply,
    PullReport, SnapshotCursor, Source, Tag, VersionVector,
};
use serde_json::Value;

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

async fn open(root: &Path) -> Library {
    crate::common::open_paths(LibraryPaths::under(root)).await.unwrap()
}

async fn open_trimming(root: &Path) -> Library {
    let limits = kura_core::Limits { keep_ops: 0, ..crate::common::quick() };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

async fn add(lib: &Library, seed: u8, as_name: &str, tags: &[&str]) -> kura_core::Image {
    let tags: Vec<Tag> = tags.iter().map(|t| tag(t)).collect();
    lib.add(Source::bytes(png(seed), None), name(as_name), &tags, None).await.unwrap().into_image()
}

type Row = (String, String, Vec<String>, Option<String>, Vec<u8>);

async fn view(lib: &Library) -> Vec<Row> {
    let mut rows = Vec::new();
    for image in lib.list(&ImageFilter::all()).await.unwrap() {
        let bytes = std::fs::read(lib.path_of(&image)).unwrap();
        rows.push((
            image.hash().to_string(),
            image.name().to_string(),
            image.tags().iter().map(ToString::to_string).collect(),
            image.caption().map(|c| c.outcome().text().to_owned()),
            bytes,
        ));
    }
    rows.sort();
    rows
}

fn names(rows: &[Row]) -> Vec<&str> {
    let mut names: Vec<&str> = rows.iter().map(|r| r.1.as_str()).collect();
    names.sort_unstable();
    names
}

async fn sync_both(a: &Library, b: &Library) {
    a.pull_from(b).await.unwrap();
    b.pull_from(a).await.unwrap();
    a.pull_from(b).await.unwrap();
}

#[tokio::test]
async fn a_new_library_pulls_everything_with_its_files() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    add(&mac, 1, "cat", &["funny"]).await;
    add(&mac, 2, "dog", &[]).await;

    let report = arsene.pull_from(&mac).await.unwrap();
    assert_eq!((report.files, report.snapshot), (2, false));
    assert!(tmp.path().join("arsene/data/kura.db.before-first-sync").exists(), "backed up before the first merge");
    assert_eq!(view(&arsene).await, view(&mac).await);

    let again = arsene.pull_from(&mac).await.unwrap();
    assert_eq!(again, PullReport::default());
}

#[tokio::test]
async fn the_backup_before_the_first_sync_keeps_the_pictures_it_removes() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    let dog = add(&arsene, 2, "dog", &[]).await;
    mac.pull_from(&arsene).await.unwrap();
    mac.delete(dog.hash()).await.unwrap();

    arsene.pull_from(&mac).await.unwrap();
    assert!(arsene.path_of(&dog).exists(), "trash keeps the picture until it is purged");
    assert!(arsene.list(&ImageFilter::all()).await.unwrap().is_empty());

    let kept = tmp.path().join("arsene/data/kura.db.before-first-sync.pictures");
    let file_name = arsene.path_of(&dog).file_name().unwrap().to_owned();
    assert_eq!(std::fs::read(kept.join(file_name)).unwrap(), png(2), "the backup still holds it");
}

#[tokio::test]
async fn edits_on_both_sides_converge() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    let cat = add(&mac, 1, "cat", &["funny"]).await;
    add(&arsene, 2, "dog", &["cute"]).await;
    sync_both(&mac, &arsene).await;

    let _ = mac.rename(cat.hash(), name("grumpy")).await.unwrap();
    let _ = arsene.tag(cat.hash(), &[tag("cats")]).await.unwrap();
    let _ = arsene.untag(cat.hash(), &tag("funny")).await.unwrap();
    let text = CaptionText::normalize("NO.");
    let _ = mac
        .set_caption(cat.hash(), CaptionEdit::Ocr { outcome: text, engine: Engine::parse("vision:1").unwrap() })
        .await
        .unwrap();
    sync_both(&mac, &arsene).await;

    let rows = view(&mac).await;
    assert_eq!(rows, view(&arsene).await);
    let grumpy = rows.iter().find(|r| r.1 == "grumpy").expect("the rename arrived");
    assert_eq!(grumpy.2, ["cats"]);
    assert_eq!(grumpy.3.as_deref(), Some("NO."));
}

#[tokio::test]
async fn a_delete_reaches_every_copy_and_stays() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    let cat = add(&mac, 1, "cat", &[]).await;
    sync_both(&mac, &arsene).await;
    let file = arsene.path_of(&arsene.image(cat.hash()).await.unwrap());

    arsene.delete(cat.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;
    assert!(view(&mac).await.is_empty());
    assert!(file.exists(), "the file stays with the trashed image");

    let phone = open(&tmp.path().join("phone")).await;
    phone.pull_from(&mac).await.unwrap();
    assert!(view(&phone).await.is_empty());

    add(&mac, 1, "cat-again", &[]).await;
    sync_both(&mac, &arsene).await;
    assert_eq!(names(&view(&arsene).await), ["cat-again"]);
}

async fn open_at(root: &Path, now: fn() -> kura_core::Timestamp) -> Library {
    let limits = kura_core::Limits { now, ..crate::common::quick() };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

fn early() -> kura_core::Timestamp {
    kura_core::Timestamp::from_second(1_700_000_000).unwrap()
}

fn late() -> kura_core::Timestamp {
    kura_core::Timestamp::from_second(1_700_000_100).unwrap()
}

#[tokio::test]
async fn an_edit_newer_than_a_delete_brings_the_image_back_everywhere() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_at(&tmp.path().join("mac"), early).await;
    let arsene = open_at(&tmp.path().join("arsene"), late).await;
    let phone = open(&tmp.path().join("phone")).await;
    let mut images = Vec::new();
    for (seed, title) in [(1, "renamed"), (2, "tagged"), (3, "untagged"), (4, "captioned"), (5, "scanned"), (6, "left")]
    {
        images.push(add(&mac, seed, title, &["funny"]).await);
    }
    arsene.pull_from(&mac).await.unwrap();
    phone.pull_from(&mac).await.unwrap();
    for image in &images {
        mac.delete(image.hash()).await.unwrap();
    }
    phone.pull_from(&mac).await.unwrap();
    assert!(view(&phone).await.is_empty(), "nobody has edited them yet");

    let _ = arsene.rename(images[0].hash(), name("new-name")).await.unwrap();
    let _ = arsene.tag(images[1].hash(), &[tag("cats")]).await.unwrap();
    let _ = arsene.untag(images[2].hash(), &tag("funny")).await.unwrap();
    let typed = CaptionEdit::Manual(CaptionText::normalize("typed"));
    let _ = arsene.set_caption(images[3].hash(), typed).await.unwrap();
    let scanned =
        CaptionEdit::Ocr { outcome: CaptionText::normalize("read"), engine: Engine::parse("vision:1").unwrap() };
    let _ = arsene.set_caption(images[4].hash(), scanned).await.unwrap();
    sync_both(&mac, &arsene).await;
    phone.pull_from(&mac).await.unwrap();

    let rows = view(&arsene).await;
    assert_eq!(names(&rows), ["captioned", "new-name", "tagged", "untagged"]);
    assert_eq!(view(&mac).await, rows);
    assert_eq!(view(&phone).await, rows);

    arsene.delete(images[1].hash()).await.unwrap();
    sync_both(&mac, &arsene).await;
    assert_eq!(names(&view(&mac).await), ["captioned", "new-name", "untagged"], "a later delete still deletes");
}

#[tokio::test]
async fn a_delete_newer_than_an_edit_still_deletes() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_at(&tmp.path().join("mac"), early).await;
    let arsene = open_at(&tmp.path().join("arsene"), late).await;
    let cat = add(&mac, 1, "cat", &[]).await;
    arsene.pull_from(&mac).await.unwrap();

    let _ = mac.tag(cat.hash(), &[tag("cats")]).await.unwrap();
    arsene.pull_from(&mac).await.unwrap();
    arsene.delete(cat.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;
    assert!(view(&mac).await.is_empty());
    assert!(view(&arsene).await.is_empty());
}

#[tokio::test]
async fn a_concurrent_edit_survives_a_delete_from_a_device_that_did_not_see_it() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_at(&tmp.path().join("mac"), late).await;
    let arsene = open_at(&tmp.path().join("arsene"), early).await;
    let cat = add(&mac, 1, "cat", &["funny"]).await;
    sync_both(&mac, &arsene).await;

    let _ = arsene.tag(cat.hash(), &[tag("cats")]).await.unwrap();
    let _ = arsene.rename(cat.hash(), name("kitty")).await.unwrap();
    mac.delete(cat.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;

    let rows = view(&mac).await;
    assert_eq!(rows, view(&arsene).await);
    assert_eq!(names(&rows), ["kitty"]);
    assert_eq!(rows[0].2, ["cats", "funny"]);
    assert!(mac.path_of(&mac.image(cat.hash()).await.unwrap()).exists());
}

#[tokio::test]
async fn a_trashed_image_can_be_restored_with_its_name_and_tags() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("lib")).await;
    let cat = add(&lib, 1, "cat", &["funny"]).await;
    let file = lib.path_of(&cat);
    lib.delete(cat.hash()).await.unwrap();
    assert!(lib.list(&ImageFilter::all()).await.unwrap().is_empty());
    let trash = lib.trash().await.unwrap();
    assert_eq!(trash.len(), 1);
    assert_eq!(trash[0].name().as_str(), "cat");
    assert_eq!(trash[0].tags(), &[tag("funny")]);
    assert!(file.exists());

    let restored = lib.restore(cat.hash()).await.unwrap();
    assert_eq!(restored.name().as_str(), "cat");
    assert_eq!(restored.tags(), &[tag("funny")]);
    assert!(lib.trash().await.unwrap().is_empty());
    assert_eq!(names(&view(&lib).await), ["cat"]);
    assert!(file.exists());

    lib.delete(cat.hash()).await.unwrap();
    let restored = lib.restore(name("cat")).await.unwrap();
    assert_eq!(restored.hash(), cat.hash());
}

#[tokio::test]
async fn restore_by_name_refuses_two_trashed_images_with_that_name() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("lib")).await;
    let first = add(&lib, 1, "cat", &[]).await;
    lib.delete(first.hash()).await.unwrap();
    let second = add(&lib, 2, "cat", &[]).await;
    lib.delete(second.hash()).await.unwrap();
    assert_eq!(lib.trash().await.unwrap().len(), 2);
    let err = lib.restore(name("cat")).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::AmbiguousTrash(_)), "{err:?}");
    let restored = lib.restore(first.hash()).await.unwrap();
    assert_eq!(restored.hash(), first.hash());
}

#[tokio::test]
async fn file_cleanup_keeps_files_that_trash_or_a_surviving_version_still_needs() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_at(&tmp.path().join("mac"), late).await;
    let arsene = open_at(&tmp.path().join("arsene"), early).await;
    let cat = add(&mac, 1, "cat", &[]).await;
    let dog = add(&mac, 2, "dog", &[]).await;
    sync_both(&mac, &arsene).await;
    let cat_file = mac.path_of(&cat);
    let dog_file = mac.path_of(&dog);

    mac.delete(cat.hash()).await.unwrap();
    let _ = arsene.rename(dog.hash(), name("puppy")).await.unwrap();
    mac.delete(dog.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;

    assert!(cat_file.exists(), "trashed image file stays");
    assert!(dog_file.exists(), "surviving concurrent edit keeps the file");
    assert!(mac.check().await.unwrap().orphan_files.is_empty());
    mac.sweep().await.unwrap();
    assert!(cat_file.exists());
    assert!(dog_file.exists());
    assert_eq!(names(&view(&mac).await), ["puppy"]);

    mac.purge(cat.hash()).await.unwrap();
    assert!(!cat_file.exists(), "purge releases the file");
    assert!(mac.trash().await.unwrap().is_empty());
}

struct OldRewrite<'a> {
    inner: &'a Library,
}

impl Peer for OldRewrite<'_> {
    async fn hello(&self) -> kura_core::Result<Hello> {
        self.inner.hello().await
    }

    async fn pull(
        &self,
        have: &VersionVector,
        limit: usize,
        cursor: Option<&SnapshotCursor>,
    ) -> kura_core::Result<PullReply> {
        let mut value = serde_json::to_value(self.inner.pull(have, limit, cursor).await?).unwrap();
        strip_new_doc_fields(&mut value);
        Ok(serde_json::from_value(value).unwrap())
    }

    async fn file(&self, hash: &kura_core::ImageHash) -> kura_core::Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

fn strip_new_doc_fields(reply: &mut Value) {
    let Some(docs) = reply.pointer_mut("/snapshot/docs").and_then(Value::as_array_mut) else { return };
    for doc in docs {
        if let Some(fields) = doc.get_mut(1).and_then(Value::as_object_mut) {
            fields.remove("versions");
            fields.remove("removed");
            fields.remove("purged");
        }
    }
}

async fn trim_until_snapshot(lib: &Library, peer: &Library) {
    for _ in 0..3 {
        lib.pull_from(peer).await.unwrap();
        peer.pull_from(lib).await.unwrap();
    }
    assert_eq!(lib.sync_status().await.unwrap().ops_held, 0);
}

#[tokio::test]
async fn a_snapshot_from_an_old_device_keeps_a_concurrent_edit_the_delete_never_saw() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = {
        let limits = kura_core::Limits { keep_ops: 0, now: late, ..crate::common::quick() };
        Library::open_with(LibraryPaths::under(tmp.path().join("mac")), limits).await.unwrap()
    };
    let arsene = open_at(&tmp.path().join("arsene"), early).await;
    let cat = add(&mac, 1, "cat", &["funny"]).await;
    sync_both(&mac, &arsene).await;
    let _ = arsene.rename(cat.hash(), name("kitty")).await.unwrap();
    mac.delete(cat.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;
    assert_eq!(names(&view(&mac).await), ["kitty"]);
    trim_until_snapshot(&mac, &arsene).await;

    let phone = open(&tmp.path().join("phone")).await;
    let report = phone.pull_from(&OldRewrite { inner: &mac }).await.unwrap();
    assert!(report.snapshot);
    assert_eq!(names(&view(&phone).await), ["kitty"]);
}

#[tokio::test]
async fn two_hundred_renames_still_delete_and_sync() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let cat = add(&mac, 1, "cat", &[]).await;
    for n in 0..200 {
        let _ = mac.rename(cat.hash(), name(&format!("name-{n:03}"))).await.unwrap();
    }
    mac.delete(cat.hash()).await.unwrap();
    assert!(mac.list(&ImageFilter::all()).await.unwrap().is_empty());
    assert_eq!(mac.trash().await.unwrap().len(), 1);

    let phone = open(&tmp.path().join("phone")).await;
    phone.pull_from(&mac).await.unwrap();
    assert!(phone.list(&ImageFilter::all()).await.unwrap().is_empty());
    assert_eq!(phone.trash().await.unwrap().len(), 1);
}

#[tokio::test]
async fn an_old_rewrite_keeps_a_long_rename_history_in_trash() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_trimming(&tmp.path().join("mac")).await;
    let cat = add(&mac, 1, "cat", &[]).await;
    for n in 0..40 {
        let _ = mac.rename(cat.hash(), name(&format!("name-{n:02}"))).await.unwrap();
    }
    mac.delete(cat.hash()).await.unwrap();
    assert_eq!(mac.trash().await.unwrap().len(), 1);
    let peer = open(&tmp.path().join("peer")).await;
    trim_until_snapshot(&mac, &peer).await;

    let phone = open(&tmp.path().join("phone")).await;
    assert!(phone.pull_from(&OldRewrite { inner: &mac }).await.unwrap().snapshot);
    assert!(phone.list(&ImageFilter::all()).await.unwrap().is_empty());
    assert_eq!(phone.trash().await.unwrap().len(), 1);
}

struct MergedOldRewrite {
    docs: Vec<Value>,
    inner: Library,
}

impl Peer for MergedOldRewrite {
    async fn hello(&self) -> kura_core::Result<Hello> {
        self.inner.hello().await
    }

    async fn pull(
        &self,
        have: &VersionVector,
        limit: usize,
        cursor: Option<&SnapshotCursor>,
    ) -> kura_core::Result<PullReply> {
        let mut value = serde_json::to_value(self.inner.pull(have, limit, cursor).await?).unwrap();
        strip_new_doc_fields(&mut value);
        if let Some(docs) = value.pointer_mut("/snapshot/docs").and_then(Value::as_array_mut) {
            for doc in docs {
                let Some(hash) = doc.get(0).and_then(Value::as_str) else { continue };
                if let Some(held) = self.docs.iter().find(|held| held.get(0).and_then(Value::as_str) == Some(hash)) {
                    merge_old_tags(doc, held);
                }
            }
        }
        Ok(serde_json::from_value(value).unwrap())
    }

    async fn file(&self, hash: &kura_core::ImageHash) -> kura_core::Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

fn merge_old_tags(doc: &mut Value, earlier: &Value) {
    let Some(into) = doc.pointer_mut("/1/tags") else { return };
    let Some(from) = earlier.pointer("/1/tags") else { return };
    match (into, from) {
        (Value::Object(into), Value::Object(from)) => {
            for (key, value) in from {
                into.entry(key.clone()).or_insert_with(|| value.clone());
            }
        }
        (Value::Array(into), Value::Array(from)) => into.extend(from.iter().cloned()),
        _ => {}
    }
}

#[tokio::test]
async fn an_old_device_that_merges_two_snapshots_keeps_the_unseen_edit() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = {
        let limits = kura_core::Limits { keep_ops: 0, now: late, ..crate::common::quick() };
        Library::open_with(LibraryPaths::under(tmp.path().join("mac")), limits).await.unwrap()
    };
    let arsene = open_at(&tmp.path().join("arsene"), early).await;
    let cat = add(&mac, 1, "cat", &["funny"]).await;
    sync_both(&mac, &arsene).await;
    let _ = arsene.rename(cat.hash(), name("kitty")).await.unwrap();
    mac.delete(cat.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;
    assert_eq!(names(&view(&mac).await), ["kitty"]);
    trim_until_snapshot(&mac, &arsene).await;

    let before = serde_json::to_value(mac.pull(&VersionVector::new(), 100, None).await.unwrap()).unwrap();
    let earlier_docs = before.pointer("/snapshot/docs").and_then(Value::as_array).cloned().unwrap_or_default();

    // Slow-clock tag after the first snapshot: payload changes, newest stamp does not.
    let _ = arsene.tag(cat.hash(), &[tag("cats")]).await.unwrap();
    sync_both(&mac, &arsene).await;
    trim_until_snapshot(&mac, &arsene).await;

    let phone = open(&tmp.path().join("phone")).await;
    let report = phone.pull_from(&MergedOldRewrite { docs: earlier_docs, inner: mac }).await.unwrap();
    assert!(report.snapshot);
    assert_eq!(names(&view(&phone).await), ["kitty"]);
    assert_eq!(view(&phone).await[0].2, ["cats", "funny"]);
}

#[tokio::test]
async fn a_snapshot_from_an_old_device_does_not_put_a_purged_image_back_in_trash() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_trimming(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    let cat = add(&mac, 1, "cat", &[]).await;
    sync_both(&mac, &arsene).await;
    mac.delete(cat.hash()).await.unwrap();
    mac.purge(cat.hash()).await.unwrap();
    sync_both(&mac, &arsene).await;
    trim_until_snapshot(&mac, &arsene).await;

    let phone = open(&tmp.path().join("phone")).await;
    assert!(phone.pull_from(&OldRewrite { inner: &mac }).await.unwrap().snapshot);
    assert!(phone.list(&ImageFilter::all()).await.unwrap().is_empty());
    assert!(phone.trash().await.unwrap().is_empty());
}

#[tokio::test]
async fn trash_leaves_out_a_legacy_delete_whose_file_is_already_gone() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("lib")).await;
    let cat = add(&lib, 1, "cat", &[]).await;
    lib.delete(cat.hash()).await.unwrap();
    std::fs::remove_file(lib.path_of(&cat)).unwrap();
    assert!(lib.trash().await.unwrap().is_empty());
    let err = lib.restore(cat.hash()).await.unwrap_err();
    assert!(matches!(err, kura_core::Error::NotFound(_)), "{err:?}");
    assert!(lib.list(&ImageFilter::all()).await.unwrap().is_empty());
}

thread_local! {
    static TRASH_NOW: std::cell::Cell<i64> = const { std::cell::Cell::new(1_800_000_000) };
}

fn trash_clock() -> kura_core::Timestamp {
    kura_core::Timestamp::from_second(TRASH_NOW.with(std::cell::Cell::get)).unwrap()
}

#[tokio::test]
async fn trash_hides_and_sweep_purges_an_image_after_thirty_days() {
    let tmp = tempfile::tempdir().unwrap();
    TRASH_NOW.with(|now| now.set(1_800_000_000));
    let limits = kura_core::Limits { now: trash_clock, ..crate::common::quick() };
    let lib = Library::open_with(LibraryPaths::under(tmp.path().join("lib")), limits).await.unwrap();
    let cat = add(&lib, 1, "cat", &[]).await;
    let file = lib.path_of(&cat);
    lib.delete(cat.hash()).await.unwrap();
    assert_eq!(lib.trash().await.unwrap().len(), 1);

    TRASH_NOW.with(|now| now.set(1_800_000_000 + 31 * 24 * 60 * 60));
    assert!(lib.trash().await.unwrap().is_empty(), "the retention window has passed");
    lib.sweep().await.unwrap();
    assert!(!file.exists());
    assert!(lib.trash().await.unwrap().is_empty());
}

#[tokio::test]
async fn a_device_behind_the_trimmed_log_gets_a_snapshot() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open_trimming(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    add(&mac, 1, "cat", &["funny"]).await;
    add(&mac, 2, "dog", &[]).await;
    sync_both(&mac, &arsene).await;
    mac.pull_from(&arsene).await.unwrap();
    assert_eq!(mac.sync_status().await.unwrap().ops_held, 0);

    let phone = open(&tmp.path().join("phone")).await;
    add(&phone, 3, "bird", &[]).await;
    let report = phone.pull_from(&mac).await.unwrap();
    assert!(report.snapshot);
    assert_eq!(names(&view(&phone).await), ["bird", "cat", "dog"]);

    sync_both(&mac, &phone).await;
    assert_eq!(view(&mac).await, view(&phone).await);
}

#[tokio::test]
async fn a_restore_caught_by_a_peer_keeps_the_new_edits() {
    let tmp = tempfile::tempdir().unwrap();
    let (live, backup) = (tmp.path().join("arsene"), tmp.path().join("backup"));
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&live).await;
    let cat = add(&arsene, 1, "cat", &[]).await;
    copy_dir(&live, &backup);

    add(&arsene, 2, "dog", &[]).await;
    mac.pull_from(&arsene).await.unwrap();
    arsene.close().await;

    std::fs::remove_dir_all(&live).unwrap();
    copy_dir(&backup, &live);
    let arsene = open(&live).await;
    let old_id = arsene.sync_status().await.unwrap().replica;
    let _ = arsene.tag(cat.hash(), &[tag("restored")]).await.unwrap();

    let report = arsene.pull_from(&mac).await.unwrap();
    assert!(report.reborn);
    assert_eq!(report.reasserted, 1);
    assert_ne!(arsene.sync_status().await.unwrap().replica, old_id);
    sync_both(&mac, &arsene).await;
    let rows = view(&mac).await;
    assert_eq!(rows, view(&arsene).await);
    assert_eq!(names(&rows), ["cat", "dog"]);
    assert_eq!(rows.iter().find(|r| r.1 == "cat").unwrap().2, ["restored"]);
}

#[tokio::test]
async fn a_new_device_can_sync_with_one_that_was_just_restored() {
    let tmp = tempfile::tempdir().unwrap();
    let (live, backup) = (tmp.path().join("arsene"), tmp.path().join("backup"));
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open_trimming(&live).await;
    let cat = add(&arsene, 1, "cat", &[]).await;
    copy_dir(&live, &backup);
    add(&arsene, 2, "dog", &[]).await;
    mac.pull_from(&arsene).await.unwrap();
    arsene.close().await;

    std::fs::remove_dir_all(&live).unwrap();
    copy_dir(&backup, &live);
    let arsene = open_trimming(&live).await;
    let _ = arsene.tag(cat.hash(), &[tag("restored")]).await.unwrap();
    let _ = arsene.rename(cat.hash(), name("kitty")).await.unwrap();
    assert_eq!(arsene.pull_from(&mac).await.unwrap().reasserted, 2);
    sync_both(&mac, &arsene).await;
    arsene.pull_from(&mac).await.unwrap();

    let phone = open(&tmp.path().join("phone")).await;
    assert!(phone.pull_from(&arsene).await.unwrap().snapshot);
    assert_eq!(view(&phone).await, view(&mac).await);
    assert_eq!(names(&view(&phone).await), ["dog", "kitty"]);
}

#[tokio::test]
async fn a_restore_is_caught_on_open_by_the_mark() {
    let tmp = tempfile::tempdir().unwrap();
    let marks = tmp.path().join("marks");
    let paths = |root: &str| LibraryPaths { marks: marks.clone(), ..LibraryPaths::under(tmp.path().join(root)) };
    let arsene = crate::common::open_paths(paths("arsene")).await.unwrap();
    add(&arsene, 1, "cat", &[]).await;
    copy_dir(&tmp.path().join("arsene"), &tmp.path().join("backup"));
    add(&arsene, 2, "dog", &[]).await;
    let old_id = arsene.sync_status().await.unwrap().replica;
    arsene.close().await;

    std::fs::remove_dir_all(tmp.path().join("arsene")).unwrap();
    std::fs::rename(tmp.path().join("backup"), tmp.path().join("arsene")).unwrap();
    let restored = crate::common::open_paths(paths("arsene")).await.unwrap();
    assert_ne!(restored.sync_status().await.unwrap().replica, old_id);
}

const RENAMES: [&str; 6] = ["cat", "Cat", "CAT", "Ä", "ä", "dog"];

const SEED: u64 = 2;

async fn open_frozen_with_id(root: &Path, id: u8) -> Library {
    let limits = kura_core::Limits {
        now: || kura_core::Timestamp::from_second(1_700_000_000).unwrap(),
        replica: Some(kura_core::ReplicaId::from_bytes([id; 32])),
        ..crate::common::quick()
    };
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

fn refused_for_its_name<T: std::fmt::Debug>(result: kura_core::Result<T>) {
    if let Err(e) = result {
        assert!(matches!(e, kura_core::Error::NameTaken(_)), "{e:?}");
    }
}

async fn random_edits(seed: u64) {
    let tmp = tempfile::tempdir().unwrap();
    let mut libs = Vec::new();
    for i in 0..3 {
        libs.push(open_frozen_with_id(&tmp.path().join(format!("lib{i}")), i + 1).await);
    }
    let mut rng = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
    let mut next = |n: u64| {
        rng = rng.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        (rng >> 33) % n
    };
    for _ in 0..40 {
        let lib = &libs[next(3) as usize];
        let mut images = lib.list(&ImageFilter::all()).await.unwrap();
        images.sort_by(|a, b| a.hash().cmp(b.hash()));
        let pick = |n: u64| images.get(n as usize % images.len().max(1)).map(|i| i.hash().clone());
        match next(7) {
            0 | 1 => {
                let seed = u8::try_from(next(8)).unwrap();
                refused_for_its_name(lib.add(Source::bytes(png(seed), None), NewName::FromSource, &[], None).await);
            }
            2 => {
                if let Some(h) = pick(next(100)) {
                    refused_for_its_name(lib.rename(h, name(RENAMES[next(RENAMES.len() as u64) as usize])).await);
                }
            }
            3 => {
                if let Some(h) = pick(next(100)) {
                    let _ = lib.tag(h, &[tag(&format!("t{}", next(3)))]).await.unwrap();
                }
            }
            4 => {
                if let Some(h) = pick(next(100)) {
                    let _ = lib.untag(h, &tag(&format!("t{}", next(3)))).await.unwrap();
                }
            }
            5 => {
                if let Some(h) = pick(next(100)) {
                    lib.delete(h).await.unwrap();
                }
            }
            _ => {
                let (a, b) = (next(3) as usize, next(3) as usize);
                if a != b {
                    libs[a].pull_from(&libs[b]).await.unwrap();
                }
            }
        }
    }
    for _ in 0..2 {
        for a in 0..3 {
            for b in 0..3 {
                if a != b {
                    libs[a].pull_from(&libs[b]).await.unwrap();
                }
            }
        }
    }
    let observer = open_frozen_with_id(&tmp.path().join("observer"), 9).await;
    for lib in &libs {
        observer.pull_from(lib).await.unwrap();
    }
    let first = view(&libs[0]).await;
    assert!(!first.is_empty(), "seed {seed} ended with nothing to compare");
    for lib in libs[1..].iter().chain([&observer]) {
        assert_eq!(view(lib).await, first, "seed {seed}");
    }
    for lib in libs.iter().chain([&observer]) {
        assert_every_row_has_its_file(lib).await;
    }
}

#[tokio::test]
async fn random_edits_on_three_libraries_converge() {
    random_edits(SEED).await;
}

#[tokio::test]
async fn a_refused_or_no_op_rename_writes_no_op() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("lib")).await;
    let cat = add(&lib, 1, "cat", &[]).await;
    let _ = add(&lib, 2, "dog", &[]).await;
    let before = lib.sync_status().await.unwrap().vector;

    let same = lib.rename(cat.hash(), name("cat")).await.unwrap();
    assert!(!same.changed);
    let taken = lib.rename(cat.hash(), name("dog")).await;
    assert!(matches!(taken, Err(kura_core::Error::NameTaken(_))), "{taken:?}");
    assert_eq!(lib.sync_status().await.unwrap().vector, before);

    assert!(lib.rename(cat.hash(), name("kitty")).await.unwrap().changed);
    assert_ne!(lib.sync_status().await.unwrap().vector, before, "a real rename does write one");
}
