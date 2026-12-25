use std::{path::Path, time::Duration};

use kura_core::{Error, Image, ImageName, Library, LibraryPaths, Limits, Source, ThumbSize};

fn png(side: u32) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    let noise = |x: u32, y: u32| image::Rgb([(x * 7 + y * 13) as u8, (x * y) as u8, (x ^ y) as u8]);
    image::RgbImage::from_fn(side, side, noise).write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

async fn open(root: &Path) -> Library {
    crate::common::open_paths(LibraryPaths::under(root)).await.unwrap()
}

async fn add(lib: &Library, name: &str, bytes: Vec<u8>) -> kura_core::Result<Image> {
    Ok(lib.add(Source::bytes(bytes, None), ImageName::parse(name).unwrap(), &[], None).await?.into_image())
}

fn files_in(dir: &Path) -> Vec<std::path::PathBuf> {
    std::fs::read_dir(dir).unwrap().map(|e| e.unwrap().path()).filter(|p| p.is_file()).collect()
}

fn nothing_is_left_of_the_add(root: &Path) {
    assert_eq!(files_in(&root.join("pictures")), [] as [std::path::PathBuf; 0]);
    assert_eq!(files_in(&root.join("pictures/.kura-staging")), [] as [std::path::PathBuf; 0]);
}

#[tokio::test]
async fn a_broken_picture_is_added_without_a_thumbnail() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let mut torn = png(64);
    torn.truncate(40);
    let image = add(&lib, "torn", torn).await.unwrap();
    assert!(matches!(lib.thumbnail(&image, ThumbSize::Grid).await, Err(Error::Invalid(_))));
    assert_eq!(files_in(&tmp.path().join("cache")).len(), 1, "only the cache's version marker");
}

#[tokio::test]
async fn an_upload_that_goes_silent_is_given_up_and_leaves_nothing() {
    use futures::StreamExt;
    let tmp = tempfile::tempdir().unwrap();
    let limits = Limits { give_up_after_silence: Duration::from_millis(20), ..crate::common::quick() };
    let lib = Library::open_with(LibraryPaths::under(tmp.path()), limits).await.unwrap();
    let begun = futures::stream::iter([Ok::<_, std::io::Error>(png(8).into())]).chain(futures::stream::pending());
    let gave_up =
        lib.add(Source::stream(begun, None), ImageName::parse("cat").unwrap(), &[], None).await.map(drop).unwrap_err();
    assert!(matches!(gave_up, Error::ReadSource { .. }), "{gave_up:?}");
    nothing_is_left_of_the_add(tmp.path());
}

#[tokio::test]
async fn a_picture_whose_file_was_deleted_is_not_found_and_adding_it_again_brings_it_back() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let image = add(&lib, "cat", png(8)).await.unwrap();
    std::fs::remove_file(lib.path_of(&image)).unwrap();
    assert!(matches!(lib.open_file(&image).await.map(drop), Err(Error::NotFound(_))));
    assert!(matches!(lib.thumbnail(&image, ThumbSize::Grid).await, Err(Error::NotFound(_))));

    let again = add(&lib, "other", png(8)).await.unwrap();
    assert_eq!(again, image);
    assert_eq!(std::fs::read(lib.path_of(&image)).unwrap(), png(8));
    lib.thumbnail(&image, ThumbSize::Grid).await.unwrap();
    assert!(lib.check().await.unwrap().is_clean());
}

#[tokio::test]
async fn a_thumbnail_deleted_behind_its_back_is_made_again_and_one_a_kill_cut_off_is_swept() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let image = add(&lib, "cat", png(8)).await.unwrap();
    let made = lib.thumbnail(&image, ThumbSize::Grid).await.unwrap().path().to_owned();
    std::fs::remove_file(&made).unwrap();
    lib.thumbnail(&image, ThumbSize::Grid).await.unwrap();
    assert!(made.exists());
    std::fs::remove_dir_all(made.parent().unwrap()).unwrap();
    lib.thumbnail(&image, ThumbSize::Grid).await.unwrap();
    assert!(made.exists());

    let (cut_off, being_made) = (made.with_extension("tmp-1-0"), made.with_extension("tmp-1-1"));
    std::fs::write(&being_made, b"half").unwrap();
    let two_hours_ago = std::time::SystemTime::now() - Duration::from_secs(2 * 60 * 60);
    std::fs::File::create(&cut_off).unwrap().set_modified(two_hours_ago).unwrap();
    assert_eq!(lib.sweep().await.unwrap().orphan_thumbnails, std::slice::from_ref(&cut_off));
    assert!(!cut_off.exists() && being_made.exists() && made.exists());
}

#[tokio::test]
async fn a_thumbnail_is_never_larger_than_its_picture_and_older_enlarged_ones_are_dropped() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let clear = |x: u32, y: u32| image::Rgba([(x * 16) as u8, (y * 16) as u8, 200, if x < 8 { 0 } else { 255 }]);
    let tiny = image::RgbaImage::from_fn(16, 12, clear);
    let mut bytes = std::io::Cursor::new(Vec::new());
    tiny.write_to(&mut bytes, image::ImageFormat::Png).unwrap();
    let tiny_image = add(&lib, "tiny", bytes.into_inner()).await.unwrap();
    let between = add(&lib, "between", png(300)).await.unwrap();

    let side = async |image: &Image, size| {
        let made = image::open(lib.thumbnail(image, size).await.unwrap().path()).unwrap();
        (made.width(), made.height())
    };
    for size in [ThumbSize::Grid, ThumbSize::Preview] {
        let made = image::open(lib.thumbnail(&tiny_image, size).await.unwrap().path()).unwrap();
        assert_eq!(made.to_rgba8(), tiny, "{size:?}");
    }
    assert_eq!(side(&between, ThumbSize::Grid).await, (256, 256));
    assert_eq!(side(&between, ThumbSize::Preview).await, (300, 300));

    let cache = tmp.path().join("cache");
    let enlarged = lib.thumbnail(&tiny_image, ThumbSize::Grid).await.unwrap().path().to_owned();
    lib.close().await;
    for marker in files_in(&cache).iter().filter(|p| p.file_name().unwrap().to_str().unwrap().starts_with('.')) {
        std::fs::rename(marker, cache.join(".gif-posters")).unwrap();
    }
    open(tmp.path()).await;
    assert!(!enlarged.exists(), "a cache from before still held its thumbnails");
    assert!(!cache.join(".gif-posters").exists());
}

#[tokio::test]
async fn a_small_picture_keeps_its_exact_colours_and_a_large_one_stays_a_jpeg() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let square = |x: u32, y: u32| image::Rgb(if x.min(y) > 3 && x.max(y) < 12 { [230, 60, 60] } else { [20, 20, 20] });
    let small = image::RgbImage::from_fn(16, 16, square);
    let mut bytes = std::io::Cursor::new(Vec::new());
    small.write_to(&mut bytes, image::ImageFormat::Png).unwrap();
    let small_image = add(&lib, "small", bytes.into_inner()).await.unwrap();
    for size in [ThumbSize::Grid, ThumbSize::Preview] {
        let made = image::open(lib.thumbnail(&small_image, size).await.unwrap().path()).unwrap();
        assert_eq!(made.to_rgb8(), small, "{size:?}");
    }
    let mut bytes = std::io::Cursor::new(Vec::new());
    image::RgbImage::new(300, 300).write_to(&mut bytes, image::ImageFormat::Png).unwrap();
    let large = add(&lib, "large", bytes.into_inner()).await.unwrap();
    let made = lib.thumbnail(&large, ThumbSize::Grid).await.unwrap().path().to_owned();
    assert_eq!(made.extension().unwrap(), "jpg");
}
