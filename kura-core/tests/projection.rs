mod common;

use std::path::Path;

use kura_core::{CaptionEdit, CaptionText, ImageFilter, ImageName, Library, LibraryPaths, Source, Tag, Timestamp};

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
    common::open_paths(LibraryPaths::under(root)).await.unwrap()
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
/// Which of two same-named images lost the plain name once `lib` holds both. Stamps
/// decide that, and two devices adding at once can come out either way.
async fn the_loser(lib: &Library, one: &kura_core::Image, other: &kura_core::Image) -> kura_core::Image {
    let one = lib.image(one.hash()).await.unwrap();
    if one.name().as_str() == "cat" { lib.image(other.hash()).await.unwrap() } else { one }
}

#[tokio::test]
async fn a_typed_suffix_name_settles_in_any_order() {
    let tmp = tempfile::tempdir().unwrap();
    let d1 = open(&tmp.path().join("d1")).await;
    let d2 = open(&tmp.path().join("d2")).await;
    let d3 = open(&tmp.path().join("d3")).await;
    let (a, b) = (add(&d1, 1, "cat").await, add(&d2, 2, "cat").await);
    let scratch = open(&tmp.path().join("scratch")).await;
    scratch.pull_from(&d1).await.unwrap();
    scratch.pull_from(&d2).await.unwrap();
    let loser = the_loser(&scratch, &a, &b).await.hash().to_string();
    for (i, len) in [6usize, 12, 64].into_iter().enumerate() {
        add(&d3, 3 + i as u32, &format!("cat-{}", &loser[..len])).await;
    }

    let p = open(&tmp.path().join("p")).await;
    for d in [&d1, &d2, &d3] {
        p.pull_from(d).await.unwrap();
    }
    let q = open(&tmp.path().join("q")).await;
    for d in [&d3, &d1, &d2] {
        q.pull_from(d).await.unwrap();
    }
    assert_eq!(shown(&p).await, shown(&q).await);
}

#[tokio::test]
async fn renaming_to_the_shown_suffixed_name_sticks() {
    let tmp = tempfile::tempdir().unwrap();
    let d1 = open(&tmp.path().join("d1")).await;
    let d2 = open(&tmp.path().join("d2")).await;
    let (a, b) = (add(&d1, 1, "cat").await, add(&d2, 2, "cat").await);
    d1.pull_from(&d2).await.unwrap();
    d2.pull_from(&d1).await.unwrap();
    let loser = the_loser(&d1, &a, &b).await;
    let winner = if loser.hash() == a.hash() { b } else { a };
    assert!(d1.rename(loser.hash(), name(loser.name().as_str())).await.unwrap().changed);
    d2.delete(winner.hash()).await.unwrap();
    d1.pull_from(&d2).await.unwrap();
    let after = d1.image(loser.hash()).await.unwrap();
    assert_eq!(after.name().as_str(), loser.name().as_str());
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
async fn an_edit_keeps_a_row_whose_file_is_missing() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(&tmp.path().join("l")).await;
    let img = add(&lib, 1, "cat").await;
    std::fs::remove_file(lib.path_of(&img)).unwrap();
    let r = lib.tag(img.hash().clone(), &[Tag::parse("x").unwrap()]).await;
    assert!(r.unwrap().changed);
    assert_eq!(shown(&lib).await.len(), 1, "the row stays; doctor reports the missing file");
}
