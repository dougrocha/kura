mod common;

use std::{
    path::Path,
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
};

use common::assert_every_row_has_its_file;
use kura_core::{
    Hello, ImageFilter, ImageHash, ImageName, Library, LibraryPaths, Limits, Peer, PullReply, PullRequest, Result,
    SnapshotCursor, Source, VersionVector,
};
use serde_json::json;

fn png(seed: u8) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 4, 8])).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

async fn add(lib: &Library, seed: u8) {
    let name = ImageName::parse(&format!("image-{seed}")).unwrap();
    let _ = lib.add(Source::bytes(png(seed), None), name, &[], None).await.unwrap();
}

async fn open_with(root: &Path, limits: Limits) -> Library {
    Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
}

async fn paging(root: &Path, pull_page: usize) -> Library {
    open_with(root, Limits { pull_page, ..common::quick() }).await
}

async fn trimmed_with_images(tmp: &Path, images: u8) -> Library {
    let theirs = open_with(&tmp.join("theirs"), Limits { keep_ops: 0, ..common::quick() }).await;
    let other = open_with(&tmp.join("other"), common::quick()).await;
    for seed in 0..images {
        add(&theirs, seed).await;
    }
    other.pull_from(&theirs).await.unwrap();
    theirs.pull_from(&other).await.unwrap();
    assert_eq!(theirs.sync_status().await.unwrap().ops_held, 0, "trimmed, so a new device gets a snapshot");
    theirs
}

async fn shown(lib: &Library) -> Vec<String> {
    let mut hashes: Vec<String> =
        lib.list(&ImageFilter::all()).await.unwrap().iter().map(|i| i.hash().to_string()).collect();
    hashes.sort();
    hashes
}

struct Counting<'a> {
    inner: &'a Library,
    pages: AtomicUsize,
    pages_from_cursor: bool,
    add_during_second_page: bool,
    fail_second_page: bool,
    moved_on: AtomicBool,
}

fn counting(inner: &Library, pages_from_cursor: bool) -> Counting<'_> {
    Counting {
        inner,
        pages: AtomicUsize::new(0),
        pages_from_cursor,
        add_during_second_page: false,
        fail_second_page: false,
        moved_on: AtomicBool::new(false),
    }
}

impl Counting<'_> {
    fn counted(&self, reply: PullReply) -> PullReply {
        if matches!(reply, PullReply::Snapshot(_)) {
            self.pages.fetch_add(1, Ordering::SeqCst);
        }
        reply
    }
}

impl Peer for Counting<'_> {
    async fn hello(&self) -> Result<Hello> {
        self.inner.hello().await
    }

    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        Ok(self.counted(self.inner.pull(have, limit).await?))
    }

    async fn pull_paged(&self, have: &VersionVector, limit: usize, cursor: &SnapshotCursor) -> Result<PullReply> {
        if !self.pages_from_cursor {
            return self.pull(have, limit).await;
        }
        if cursor.after.is_some() {
            if self.fail_second_page {
                return Err(kura_core::Error::Sync("connection lost".into()));
            }
            if self.add_during_second_page && !self.moved_on.swap(true, Ordering::SeqCst) {
                add(self.inner, 9).await;
            }
        }
        Ok(self.counted(self.inner.pull_paged(have, limit, cursor).await?))
    }

    async fn file(&self, hash: &ImageHash) -> Result<Option<Source>> {
        self.inner.file(hash).await
    }
}

#[tokio::test]
async fn a_snapshot_arrives_a_page_of_docs_at_a_time() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_images(tmp.path(), 5).await;
    let mine = paging(&tmp.path().join("mine"), 2).await;
    let peer = counting(&theirs, true);

    let report = mine.pull_from(&peer).await.unwrap();

    assert!(report.snapshot);
    assert_eq!(peer.pages.load(Ordering::SeqCst), 3, "five docs, two to a page");
    assert_eq!(shown(&mine).await, shown(&theirs).await);
    assert_eq!(mine.sync_status().await.unwrap().vector, theirs.sync_status().await.unwrap().vector);
    assert_every_row_has_its_file(&mine).await;
}

#[tokio::test]
async fn a_peer_that_sends_no_cursor_sends_the_whole_snapshot() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_images(tmp.path(), 5).await;
    let mine = paging(&tmp.path().join("mine"), 2).await;
    let peer = counting(&theirs, false);

    let report = mine.pull_from(&peer).await.unwrap();

    assert!(report.snapshot);
    assert_eq!(peer.pages.load(Ordering::SeqCst), 1);
    assert_eq!(shown(&mine).await, shown(&theirs).await);
    assert_eq!(mine.sync_status().await.unwrap().vector, theirs.sync_status().await.unwrap().vector);
}

#[tokio::test]
async fn a_snapshot_cut_off_between_pages_changes_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_images(tmp.path(), 5).await;
    let mine = paging(&tmp.path().join("mine"), 2).await;
    let mut peer = counting(&theirs, true);
    peer.fail_second_page = true;

    assert!(mine.pull_from(&peer).await.is_err());
    assert!(shown(&mine).await.is_empty());
    assert_eq!(mine.sync_status().await.unwrap().vector, VersionVector::default());
    assert!(mine.check().await.unwrap().is_clean());

    mine.pull_from(&theirs).await.unwrap();
    assert_eq!(shown(&mine).await, shown(&theirs).await);
}

#[tokio::test]
async fn edits_made_while_a_snapshot_is_being_sent_still_arrive() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_images(tmp.path(), 5).await;
    let mine = paging(&tmp.path().join("mine"), 2).await;
    let mut peer = counting(&theirs, true);
    peer.add_during_second_page = true;

    mine.pull_from(&peer).await.unwrap();

    assert_eq!(shown(&mine).await.len(), 6, "the image added mid-snapshot arrived");
    assert_eq!(shown(&mine).await, shown(&theirs).await);
    assert_eq!(mine.sync_status().await.unwrap().vector, theirs.sync_status().await.unwrap().vector);
    assert_every_row_has_its_file(&mine).await;
}

#[tokio::test]
async fn without_a_cursor_a_pull_sends_the_whole_snapshot_and_with_one_a_page_of_it() {
    let tmp = tempfile::tempdir().unwrap();
    let theirs = trimmed_with_images(tmp.path(), 5).await;
    let nothing = VersionVector::default();

    let whole = serde_json::to_value(theirs.sync_pull(&nothing, Some(2)).await.unwrap()).unwrap();
    assert_eq!(whole["snapshot"]["docs"].as_array().unwrap().len(), 5);
    assert!(whole["snapshot"].get("next").is_none(), "an old peer reads no cursor and takes the snapshot as complete");

    let cursor = SnapshotCursor::default();
    let page = serde_json::to_value(theirs.sync_pull_paged(&nothing, Some(2), Some(&cursor)).await.unwrap()).unwrap();
    assert_eq!(page["snapshot"]["docs"].as_array().unwrap().len(), 2);
    assert!(page["snapshot"]["next"].is_string());

    let request = json!({ "have": nothing, "limit": 2 });
    let old: PullRequest = serde_json::from_value(request).unwrap();
    assert!(old.snapshot_after.is_none());
}
