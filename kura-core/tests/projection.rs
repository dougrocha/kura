use sha2 as _;
use std::path::Path;

use kura_core::{CaptionEdit, CaptionText, ImageFilter, ImageName, Library, LibraryPaths, Source, Tag};

fn png(seed: u32) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(4, 4, image::Rgb([(seed % 256) as u8, (seed / 256) as u8, 3]))
        .write_to(&mut out, image::ImageFormat::Png)
        .unwrap();
    out.into_inner()
}
fn name(s: &str) -> ImageName {
    ImageName::parse(s).unwrap()
}
async fn open(root: &Path) -> Library {
    Library::open(LibraryPaths::under(root)).await.unwrap()
}
async fn add(lib: &Library, seed: u32, as_name: &str) -> kura_core::Image {
    lib.add(Source::bytes(png(seed), None), name(as_name), &[], None).await.unwrap().into_image()
}
async fn shown(lib: &Library) -> Vec<(String, String)> {
    let mut v: Vec<_> = lib
        .list(&ImageFilter::all())
        .await
        .unwrap()
        .iter()
        .map(|i| (i.hash().to_string()[..8].to_string(), i.name().to_string()))
        .collect();
    v.sort();
    v
}
/// Three images are typed with the three suffixed forms of H's name; H and W both ask for `cat`, W newer.
#[tokio::test]
async fn a_typed_suffix_name_settles_in_any_order() {
    let tmp = tempfile::tempdir().unwrap();
    let d1 = open(&tmp.path().join("d1")).await;
    let d2 = open(&tmp.path().join("d2")).await;
    let d3 = open(&tmp.path().join("d3")).await;
    let h = add(&d1, 1, "cat").await;
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    let _w = add(&d2, 2, "cat").await;
    let hh = h.hash().to_string();
    for (i, len) in [6usize, 12, 64].into_iter().enumerate() {
        add(&d3, 3 + i as u32, &format!("cat-{}", &hh[..len])).await;
    }

    let p = open(&tmp.path().join("p")).await;
    for d in [&d1, &d2, &d3] {
        p.pull_from(d).await.unwrap();
    }
    let q = open(&tmp.path().join("q")).await;
    for d in [&d3, &d1, &d2] {
        q.pull_from(d).await.unwrap();
    }
    let (sp, sq) = (shown(&p).await, shown(&q).await);
    assert_eq!(sp, sq);
    p.pull_from(&d2).await.unwrap();
}

/// Rename an image to the name it is currently displayed under.
#[tokio::test]
async fn renaming_to_the_shown_suffixed_name_sticks() {
    let tmp = tempfile::tempdir().unwrap();
    let d1 = open(&tmp.path().join("d1")).await;
    let d2 = open(&tmp.path().join("d2")).await;
    let a = add(&d1, 1, "cat").await;
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    let b = add(&d2, 2, "cat").await;
    d1.pull_from(&d2).await.unwrap();
    d2.pull_from(&d1).await.unwrap();
    let loser = d1.image(a.hash()).await.unwrap();
    assert!(d1.rename(a.hash(), name(loser.name().as_str())).await.unwrap().changed);
    d2.delete(b.hash()).await.unwrap();
    d1.pull_from(&d2).await.unwrap();
    let after = d1.image(a.hash()).await.unwrap();
    assert_eq!(after.name().as_str(), loser.name().as_str());
}

use futures::StreamExt;
use kura_core::{ChangeSeq, Timestamp, WatchEvent};

async fn events(lib: &Library, since: u64) -> Vec<(String, String, Option<String>)> {
    let head = lib.head().await.unwrap().0;
    let mut s = Box::pin(lib.watch(Some(ChangeSeq(since))).await.unwrap());
    let mut out = vec![];
    while let Some(ev) = s.next().await {
        if let WatchEvent::Change(c) = ev.unwrap() {
            let seq = c.seq.0;
            out.push((c.image.to_string()[..8].to_string(), c.kind.as_str().to_string(), c.detail));
            if seq >= head {
                break;
            }
        }
    }
    out
}

#[tokio::test]
async fn a_readd_after_delete_starts_clean() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("l")).await;
    let img = lib
        .add(Source::bytes(png(1), None), name("cat"), &[Tag::parse("funny").unwrap()], None)
        .await
        .unwrap()
        .into_image();
    let _ =
        lib.set_caption(img.hash().clone(), CaptionEdit::Manual(CaptionText::normalize("old words"))).await.unwrap();
    lib.delete(img.hash().clone()).await.unwrap();
    let again = lib.add(Source::bytes(png(1), None), name("cat2"), &[], None).await.unwrap().into_image();
    assert!(again.tags().is_empty());
    assert!(again.caption().is_none());
}

#[tokio::test]
async fn created_at_converges() {
    let tmp = tempfile::tempdir().unwrap();
    let a = open(&tmp.path().join("a")).await;
    let b = open(&tmp.path().join("b")).await;
    let t1 = Timestamp::from_second(1_600_000_000).unwrap();
    let t2 = Timestamp::from_second(1_700_000_000).unwrap();
    let ia = a.add(Source::bytes(png(1), None), name("cat"), &[], Some(t2)).await.unwrap().into_image();
    let _ = b.add(Source::bytes(png(1), None), name("cat"), &[], Some(t1)).await.unwrap();
    for _ in 0..2 {
        a.pull_from(&b).await.unwrap();
        b.pull_from(&a).await.unwrap();
    }
    let (ca, cb) = (
        a.image(ia.hash().clone()).await.unwrap().created_at(),
        b.image(ia.hash().clone()).await.unwrap().created_at(),
    );
    assert_eq!(ca, cb);
}

#[tokio::test]
async fn a_freed_name_moves_once() {
    let tmp = tempfile::tempdir().unwrap();
    // Three devices each add a different image "cat" in stamp order; c is the winner.
    let mut devs = vec![];
    let mut imgs = vec![];
    for i in 0..3u32 {
        let d = open(&tmp.path().join(format!("d{i}"))).await;
        imgs.push(add(&d, [2u32, 1, 3][i as usize], "cat").await);
        devs.push(d);
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    let o = open(&tmp.path().join("o")).await;
    for d in &devs {
        o.pull_from(d).await.unwrap();
    }
    let before = o.head().await.unwrap().0;
    // the winner (device 2's image) is deleted on device 2, and o pulls it
    devs[2].pull_from(&o).await.unwrap();
    devs[2].delete(imgs[2].hash().clone()).await.unwrap();
    o.pull_from(&devs[2]).await.unwrap();
    let kinds: Vec<_> = events(&o, before).await.into_iter().map(|(_, kind, _)| kind).collect();
    assert_eq!(kinds, ["deleted", "renamed"], "one rename, no flicker");
}

#[tokio::test]
async fn an_edit_keeps_a_row_whose_file_is_missing() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("l")).await;
    let img = add(&lib, 1, "cat").await;
    std::fs::remove_file(lib.path_of(&img)).unwrap();
    let r = lib.tag(img.hash().clone(), &[Tag::parse("x").unwrap()]).await;
    assert!(r.unwrap().changed);
    assert_eq!(shown(&lib).await.len(), 1, "the row stays; doctor reports the missing file");
}

/// Two losers whose hashes share a 6-char prefix (png3 seeds found by hash search), settling in any order,
/// then one of them is deleted and its suffix is reclaimed.
#[tokio::test]
async fn a_freed_suffix_is_reclaimed() {
    let (s1, s2) = (2411, 9953);
    let tmp = tempfile::tempdir().unwrap();
    let mk = |i: usize| tmp.path().join(format!("d{i}"));
    let (l1, l2, w) = (open(&mk(1)).await, open(&mk(2)).await, open(&mk(3)).await);
    let i1 = l1.add(Source::bytes(png3(s1), None), name("cat"), &[], None).await.unwrap().into_image();
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    let _ = l2.add(Source::bytes(png3(s2), None), name("cat"), &[], None).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    let _ = w.add(Source::bytes(png3(999_999), None), name("cat"), &[], None).await.unwrap();
    let p = open(&tmp.path().join("p")).await;
    for d in [&w, &l1, &l2] {
        p.pull_from(d).await.unwrap();
    }
    let q = open(&tmp.path().join("q")).await;
    for d in [&w, &l2, &l1] {
        q.pull_from(d).await.unwrap();
    }
    assert_eq!(shown(&p).await, shown(&q).await);
    l1.delete(i1.hash().clone()).await.unwrap();
    p.pull_from(&l1).await.unwrap();
    let f = open(&tmp.path().join("f")).await;
    for d in [&w, &l1, &l2] {
        f.pull_from(d).await.unwrap();
    }
    assert_eq!(shown(&p).await, shown(&f).await);
}

fn png3(seed: u32) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_pixel(2, 2, image::Rgb([seed as u8, (seed >> 8) as u8, (seed >> 16) as u8]))
        .write_to(&mut out, image::ImageFormat::Png)
        .unwrap();
    out.into_inner()
}
