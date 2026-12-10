use std::path::{Path, PathBuf};

use kura_core::{
    Added, CaptionEdit, CaptionSource, CaptionText, Change, ChangeKind, ChangeSeq, Engine, Error, ImageFilter,
    ImageHash, ImageName, Library, LibraryPaths, NewName, Outcome, Reading, SearchQuery, Source, Tag, ThumbSize,
    WatchEvent,
};

fn png_bytes(seed: u8, alpha: bool) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    if alpha {
        image::RgbaImage::from_pixel(4, 4, image::Rgba([seed, 0, 0, 128]))
            .write_to(&mut out, image::ImageFormat::Png)
            .unwrap();
    } else {
        image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 0, 0]))
            .write_to(&mut out, image::ImageFormat::Png)
            .unwrap();
    }
    out.into_inner()
}

fn write_png(dir: &Path, file_name: &str, seed: u8) -> PathBuf {
    let path = dir.join(file_name);
    std::fs::write(&path, png_bytes(seed, false)).unwrap();
    path
}

fn tag(s: &str) -> Tag {
    Tag::parse(s).unwrap()
}

fn name(s: &str) -> ImageName {
    ImageName::parse(s).unwrap()
}

async fn open(root: &Path) -> Library {
    Library::open(LibraryPaths::under(root.join("library"))).await.unwrap()
}

#[tokio::test]
async fn add_tag_rename_delete_round_trip() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let src = write_png(tmp.path(), "Grumpy Cat.png", 1);

    let added = lib.add(Source::path(&src).await.unwrap(), NewName::FromSource, &[tag("cats")], None).await.unwrap();
    let Added::Created(image) = added else { panic!("expected a new image") };
    assert_eq!(image.name().as_str(), "grumpy-cat");
    assert_eq!(image.tags(), &[tag("cats")]);
    let file = lib.path_of(&image);
    assert_eq!(file, tmp.path().join(format!("library/pictures/{}.png", image.hash())));
    assert_eq!(std::fs::read(&file).unwrap(), std::fs::read(&src).unwrap());

    let again = lib.add(Source::path(&src).await.unwrap(), name("other"), &[], None).await.unwrap();
    assert!(!again.is_created());
    assert_eq!(again.image().name().as_str(), "grumpy-cat");

    let other = write_png(tmp.path(), "grumpy_cat.png", 2);
    let err = lib.add(Source::path(&other).await.unwrap(), name("GRUMPY-CAT"), &[], None).await.unwrap_err();
    assert!(matches!(err, Error::NameTaken(_)));
    let derived = lib.add(Source::path(&other).await.unwrap(), NewName::FromSource, &[], None).await.unwrap();
    assert_eq!(derived.image().name().as_str(), "grumpy-cat-2");

    let edited = lib.tag(image.hash(), &[tag("reaction"), tag("cats")]).await.unwrap();
    assert!(edited.changed);
    assert_eq!(edited.image.tags(), &[tag("cats"), tag("reaction")]);
    assert!(!lib.tag(image.hash(), &[tag("cats")]).await.unwrap().changed);
    let tagged = lib.list(&ImageFilter::all().tag(tag("reaction"))).await.unwrap();
    assert_eq!(tagged.len(), 1);
    assert!(lib.list(&ImageFilter::all().tag(tag("dogs"))).await.unwrap().is_empty());

    let renamed = lib.rename(name("Grumpy-Cat"), name("Not Amused")).await.unwrap();
    assert!(renamed.changed);
    assert!(file.exists());
    assert_eq!(lib.image(name("not amused")).await.unwrap().hash(), image.hash());
    assert!(!lib.rename(image.hash(), name("Not Amused")).await.unwrap().changed);

    let by_content = ImageHash::of_file(&src).await.unwrap();
    assert_eq!(&by_content, image.hash());

    assert!(lib.untag(image.hash(), &tag("cats")).await.unwrap().changed);
    assert!(!lib.untag(image.hash(), &tag("cats")).await.unwrap().changed);

    let deleted = lib.delete(image.hash()).await.unwrap();
    assert_eq!(deleted.name().as_str(), "Not Amused");
    assert!(!file.exists());
    assert!(matches!(lib.delete(image.hash()).await, Err(Error::NotFound(_))));
    assert_eq!(lib.tags().await.unwrap().len(), 0);
}

#[tokio::test]
async fn rejects_bad_sources_without_leaving_files() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = Library::open_with(
        LibraryPaths::under(tmp.path().join("library")),
        kura_core::Limits { max_image_bytes: 1024, ..kura_core::Limits::default() },
    )
    .await
    .unwrap();

    let not_an_image = lib.add(Source::bytes("definitely not a png", None), NewName::FromSource, &[], None).await;
    assert!(matches!(not_an_image, Err(Error::UnsupportedMedia)));

    let mut huge = png_bytes(1, false);
    huge.resize(4096, 0);
    let too_large = lib.add(Source::bytes(huge, None), NewName::FromSource, &[], None).await;
    assert!(matches!(too_large, Err(Error::TooLarge { limit: 1024 })));

    let missing = Source::path(tmp.path().join("nope.png")).await;
    assert!(matches!(missing, Err(Error::ReadSource { .. })));

    let pictures = tmp.path().join("library/pictures");
    let leftovers: Vec<_> = std::fs::read_dir(&pictures)
        .unwrap()
        .chain(std::fs::read_dir(pictures.join(".kura-staging")).unwrap())
        .map(|e| e.unwrap().file_name())
        .filter(|n| n != ".kura-staging")
        .collect();
    assert!(leftovers.is_empty(), "{leftovers:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
async fn thumbnails_asked_for_at_once_all_succeed() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let mut big = std::io::Cursor::new(Vec::new());
    image::RgbImage::from_fn(1600, 1600, |x, y| image::Rgb([x as u8, y as u8, (x ^ y) as u8]))
        .write_to(&mut big, image::ImageFormat::Png)
        .unwrap();
    let added = lib.add(Source::bytes(big.into_inner(), None), name("big"), &[], None).await.unwrap();
    let hash = added.image().hash().clone();

    let asks: Vec<_> = (0..16)
        .map(|_| {
            let (lib, hash) = (lib.clone(), hash.clone());
            tokio::spawn(async move { lib.thumbnail(&hash, ThumbSize::Preview).await })
        })
        .collect();
    for ask in asks {
        let thumb = ask.await.unwrap().unwrap();
        image::open(thumb.path()).expect("a whole thumbnail");
    }
    let dir = lib.thumbnail(&hash, ThumbSize::Preview).await.unwrap().path().parent().unwrap().to_owned();
    let temps: Vec<_> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n.contains("tmp"))
        .collect();
    assert!(temps.is_empty(), "{temps:?}");
}

#[tokio::test]
async fn thumbnails_keep_transparency() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;

    let opaque = lib.add(Source::bytes(png_bytes(1, false), None), name("opaque"), &[], None).await.unwrap();
    let clear = lib.add(Source::bytes(png_bytes(2, true), None), name("clear"), &[], None).await.unwrap();

    let opaque_thumb = lib.thumbnail(opaque.image().hash(), ThumbSize::Grid).await.unwrap();
    let clear_thumb = lib.thumbnail(clear.image().hash(), ThumbSize::Grid).await.unwrap();
    assert_eq!(opaque_thumb.media_type().as_str(), "image/jpeg");
    assert_eq!(clear_thumb.media_type().as_str(), "image/png");
    assert!(opaque_thumb.path().exists() && clear_thumb.path().exists());

    lib.delete(clear.image().hash()).await.unwrap();
    assert!(!clear_thumb.path().exists());
}

#[tokio::test]
async fn destroy_refuses_while_open() {
    let tmp = tempfile::tempdir().unwrap();
    let paths = LibraryPaths::under(tmp.path().join("library"));
    let lib = Library::open(paths.clone()).await.unwrap();

    assert!(matches!(paths.clone().destroy().await, Err(Error::LibraryInUse)));

    lib.close().await;
    paths.clone().destroy().await.unwrap();
    assert!(!paths.data.exists() && !paths.pictures.exists());
}

#[tokio::test]
async fn a_nuked_library_leaves_no_mark_and_its_place_starts_fresh() {
    let tmp = tempfile::tempdir().unwrap();
    // Like a real user's, the marks folder is shared by every library on the machine.
    let marks = tmp.path().join("marks");
    let paths = |root: &str| LibraryPaths { marks: marks.clone(), ..LibraryPaths::under(tmp.path().join(root)) };
    let marks_held = || std::fs::read_dir(&marks).map_or(0, Iterator::count);

    let other = Library::open(paths("other")).await.unwrap();
    let _ = other.add(Source::bytes(png_bytes(1, false), None), name("keep"), &[], None).await.unwrap();
    let doomed = Library::open(paths("doomed")).await.unwrap();
    let _ = doomed.add(Source::bytes(png_bytes(2, false), None), name("gone"), &[], None).await.unwrap();
    assert_eq!(marks_held(), 2);
    doomed.close().await;

    let device = paths("doomed").device;
    std::fs::create_dir_all(&device).unwrap();
    std::fs::write(device.join("key"), "x").unwrap();

    paths("doomed").destroy().await.unwrap();
    assert_eq!(marks_held(), 1, "only the other library's mark is left");
    assert!(device.join("key").exists(), "the device identity outlives the library");

    let fresh = Library::open(paths("doomed")).await.unwrap();
    assert!(fresh.list(&ImageFilter::all()).await.unwrap().is_empty());
    let _ = fresh.add(Source::bytes(png_bytes(2, false), None), name("gone"), &[], None).await.unwrap();
    assert_eq!(marks_held(), 2);
    other.close().await;
}

#[tokio::test]
async fn upgrades_legacy_libraries() {
    let tmp = tempfile::tempdir().unwrap();
    let paths = LibraryPaths::under(tmp.path().join("library"));
    std::fs::create_dir_all(&paths.pictures).unwrap();
    std::fs::create_dir_all(&paths.data).unwrap();

    let first = write_png(&paths.pictures, "cat.PNG", 3);
    let second = write_png(&paths.pictures, "cat-copy.jpeg", 4);
    let first_hash = ImageHash::of_file(&first).await.unwrap();
    let second_hash = ImageHash::of_file(&second).await.unwrap();

    {
        let options =
            sqlx::sqlite::SqliteConnectOptions::new().filename(paths.data.join("kura.db")).create_if_missing(true);
        let pool = sqlx::SqlitePool::connect_with(options).await.unwrap();
        for sql in [
            "CREATE TABLE images (id INTEGER PRIMARY KEY AUTOINCREMENT, hash TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL, file_path TEXT NOT NULL, created_at TEXT NOT NULL)",
            "CREATE TABLE tags (id INTEGER PRIMARY KEY AUTOINCREMENT,
                image_hash TEXT NOT NULL REFERENCES images(hash), tag TEXT NOT NULL,
                created_at TEXT NOT NULL, UNIQUE(image_hash, tag))",
        ] {
            sqlx::query(sql).execute(&pool).await.unwrap();
        }
        for (hash, name, path) in [(&first_hash, "Cat", &first), (&second_hash, "cat", &second)] {
            sqlx::query(
                "INSERT INTO images (hash, name, file_path, created_at) VALUES (?, ?, ?, '2026-01-02 03:04:05')",
            )
            .bind(hash.as_str())
            .bind(name)
            .bind(path.to_str().unwrap())
            .execute(&pool)
            .await
            .unwrap();
        }
        sqlx::query("INSERT INTO tags (image_hash, tag, created_at) VALUES (?, 'old', '2026-01-02 03:04:05')")
            .bind(first_hash.as_str())
            .execute(&pool)
            .await
            .unwrap();
        pool.close().await;
    }

    let lib = Library::open(paths.clone()).await.unwrap();

    let cat = lib.image(name("Cat")).await.unwrap();
    assert_eq!(cat.hash(), &first_hash);
    assert_eq!(cat.tags(), &[tag("old")]);
    let copy = lib.image(name("cat-2")).await.unwrap();
    assert_eq!(copy.hash(), &second_hash);

    assert_eq!(lib.path_of(&cat), paths.pictures.join(format!("{first_hash}.png")));
    assert_eq!(lib.path_of(&copy), paths.pictures.join(format!("{second_hash}.png")));
    assert!(lib.path_of(&cat).exists() && lib.path_of(&copy).exists());
    assert!(!first.exists() && !second.exists());
    assert_eq!(copy.media_type().map(|m| m.as_str()), Some("image/png"));

    lib.delete(cat.hash()).await.unwrap();
    assert!(lib.tags().await.unwrap().is_empty());

    lib.close().await;
    let lib = Library::open(paths).await.unwrap();
    assert_eq!(lib.list(&ImageFilter::all()).await.unwrap().len(), 1);
}

#[tokio::test]
async fn legacy_upgrade_never_touches_files_outside_the_library() {
    let tmp = tempfile::tempdir().unwrap();
    let original_dir = tmp.path().join("original-pictures");
    std::fs::create_dir_all(&original_dir).unwrap();
    let original = write_png(&original_dir, "img-2199.JPG", 5);
    let hash = ImageHash::of_file(&original).await.unwrap();

    let paths = LibraryPaths::under(tmp.path().join("copy"));
    std::fs::create_dir_all(&paths.pictures).unwrap();
    std::fs::create_dir_all(&paths.data).unwrap();
    std::fs::copy(&original, paths.pictures.join("img-2199.JPG")).unwrap();
    {
        let options =
            sqlx::sqlite::SqliteConnectOptions::new().filename(paths.data.join("kura.db")).create_if_missing(true);
        let pool = sqlx::SqlitePool::connect_with(options).await.unwrap();
        sqlx::query(
            "CREATE TABLE images (id INTEGER PRIMARY KEY AUTOINCREMENT, hash TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL, file_path TEXT NOT NULL, created_at TEXT NOT NULL)",
        )
        .execute(&pool)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO images (hash, name, file_path, created_at) VALUES (?, 'img-2199', ?, '2026-05-21 19:42:00')",
        )
        .bind(hash.as_str())
        .bind(original.to_str().unwrap())
        .execute(&pool)
        .await
        .unwrap();
        pool.close().await;
    }

    let lib = Library::open(paths.clone()).await.unwrap();
    let image = lib.image(name("img-2199")).await.unwrap();

    assert!(original.exists(), "the original library's file must not move");
    assert_eq!(lib.path_of(&image), paths.pictures.join(format!("{hash}.png")));
    assert!(lib.path_of(&image).exists());
    assert!(!paths.pictures.join("img-2199.JPG").exists());
}

async fn next_change(feed: &mut (impl futures::Stream<Item = kura_core::Result<WatchEvent>> + Unpin)) -> WatchEvent {
    use futures::StreamExt;
    tokio::time::timeout(std::time::Duration::from_secs(5), feed.next())
        .await
        .expect("no change within 5 s")
        .expect("feed ended")
        .unwrap()
}

fn change(event: WatchEvent) -> Change {
    match event {
        WatchEvent::Change(change) => change,
        WatchEvent::Resync => panic!("unexpected resync"),
    }
}

#[tokio::test]
async fn watch_streams_edits_and_resumes() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;

    let early = lib.add(Source::bytes(png_bytes(1, false), None), name("early"), &[], None).await.unwrap().into_image();
    let mut feed = Box::pin(lib.watch(None).await.unwrap());
    let edits = tokio::spawn({
        let lib = lib.clone();
        let early = early.clone();
        async move {
            let _ = lib.tag(&early, &[tag("x")]).await.unwrap();
            let _ = lib.rename(&early, name("later")).await.unwrap();
            let _ = lib.tag(early.hash(), &[tag("x")]).await.unwrap();
            lib.delete(early.hash()).await.unwrap();
        }
    });
    let tagged = change(next_change(&mut feed).await);
    assert_eq!((tagged.kind, tagged.detail.as_deref()), (ChangeKind::Tagged, Some("x")));
    assert_eq!(&tagged.image, early.hash());
    let renamed = change(next_change(&mut feed).await);
    assert_eq!((renamed.kind, renamed.detail.as_deref()), (ChangeKind::Renamed, Some("later")));
    let deleted = change(next_change(&mut feed).await);
    assert_eq!(deleted.kind, ChangeKind::Deleted);
    assert!(tagged.seq < renamed.seq && renamed.seq < deleted.seq);
    edits.await.unwrap();

    let mut resumed = Box::pin(lib.watch(Some(tagged.seq)).await.unwrap());
    assert_eq!(change(next_change(&mut resumed).await), renamed);
    assert_eq!(change(next_change(&mut resumed).await), deleted);

    let mut foreign = Box::pin(lib.watch(Some(ChangeSeq(deleted.seq.0 + 100))).await.unwrap());
    assert_eq!(next_change(&mut foreign).await, WatchEvent::Resync);
}

#[tokio::test]
async fn watch_sees_other_processes() {
    let tmp = tempfile::tempdir().unwrap();
    let server = open(tmp.path()).await;
    let cli = open(tmp.path()).await;

    let mut feed = Box::pin(server.watch(None).await.unwrap());
    let added = cli.add(Source::bytes(png_bytes(1, false), None), name("cat"), &[], None).await.unwrap();
    let event = change(next_change(&mut feed).await);
    assert_eq!((event.kind, &event.image), (ChangeKind::Added, added.image().hash()));
    assert_eq!(event.detail.as_deref(), Some("cat"));
}

#[tokio::test]
async fn sweep_removes_crash_leftovers_and_reports_the_rest() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let root = tmp.path().join("library");

    let kept = lib.add(Source::bytes(png_bytes(1, false), None), name("kept"), &[], None).await.unwrap().into_image();
    let lost = lib.add(Source::bytes(png_bytes(2, false), None), name("lost"), &[], None).await.unwrap().into_image();
    lib.thumbnail(&kept, ThumbSize::Grid).await.unwrap();
    assert!(lib.check().await.unwrap().is_clean());

    std::fs::remove_file(lib.path_of(&lost)).unwrap();
    let orphan_hash = ImageHash::of_bytes(&png_bytes(3, false));
    let orphan = root.join(format!("pictures/{orphan_hash}.png"));
    std::fs::write(&orphan, png_bytes(3, false)).unwrap();
    let staging = root.join("pictures/.kura-staging/1-2-3.part");
    let file = std::fs::File::create(&staging).unwrap();
    file.set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(2 * 60 * 60)).unwrap();
    let fresh_staging = root.join("pictures/.kura-staging/4-5-6.part");
    std::fs::write(&fresh_staging, b"in progress").unwrap();
    let old_thumb = root.join(format!("cache/{orphan_hash}-256.jpg"));
    std::fs::write(&old_thumb, b"x").unwrap();
    let foreign = root.join("pictures/notes.txt");
    std::fs::write(&foreign, b"mine").unwrap();
    std::fs::write(root.join("pictures/.DS_Store"), b"").unwrap();

    let found = lib.check().await.unwrap();
    assert_eq!(found.missing_files, vec![lost.hash().clone()]);
    assert_eq!(found.orphan_files, vec![orphan.clone()]);
    assert_eq!(found.foreign_files, vec![foreign.clone()]);
    assert_eq!(found.stale_staging, vec![staging.clone()]);
    assert_eq!(found.orphan_thumbnails, vec![old_thumb.clone()]);
    assert!(!found.is_clean());

    assert_eq!(lib.sweep().await.unwrap(), found);
    assert!(!orphan.exists() && !staging.exists() && !old_thumb.exists());
    assert!(fresh_staging.exists() && foreign.exists() && lib.path_of(&kept).exists());

    let after = lib.check().await.unwrap();
    assert_eq!(after.missing_files, vec![lost.hash().clone()]);
    assert!(after.orphan_files.is_empty() && after.stale_staging.is_empty() && after.orphan_thumbnails.is_empty());
}

#[tokio::test]
async fn add_keeps_a_given_created_at() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;

    let at = kura_core::parse_created_at("2026-05-14 00:29:43").unwrap();
    assert_eq!(at, kura_core::parse_created_at("2026-05-14T00:29:43Z").unwrap());
    let Added::Created(old) =
        lib.add(Source::bytes(png_bytes(1, false), None), name("old"), &[], Some(at)).await.unwrap()
    else {
        panic!("expected a new image");
    };
    assert_eq!(old.created_at(), at);

    let _ = lib.add(Source::bytes(png_bytes(2, false), None), name("new"), &[], None).await.unwrap();
    let names: Vec<_> = lib.list(&ImageFilter::all()).await.unwrap().iter().map(|i| i.name().to_string()).collect();
    assert_eq!(names, ["new", "old"]);

    assert!(kura_core::parse_created_at("yesterday").is_err());
    assert!(kura_core::parse_created_at("2999-01-01T00:00:00Z").is_err());
}

fn ocr(text: &str) -> CaptionEdit {
    CaptionEdit::Ocr { outcome: CaptionText::normalize(text), engine: Engine::parse("vision:1").unwrap() }
}

fn manual(text: &str) -> CaptionEdit {
    CaptionEdit::Manual(CaptionText::normalize(text))
}

async fn add_named(lib: &Library, seed: u8, label: &str) -> ImageHash {
    lib.add(Source::bytes(png_bytes(seed, false), None), name(label), &[], None).await.unwrap().image().hash().clone()
}

fn caption_text(lib_image: &kura_core::Image) -> Option<(&'static str, String)> {
    lib_image.caption().map(|r| (r.source().as_str(), r.outcome().text().to_owned()))
}

#[tokio::test]
async fn captions_are_idempotent_and_manual_wins_over_ocr() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let hash = add_named(&lib, 1, "cat").await;
    assert!(lib.image(&hash).await.unwrap().caption().is_none(), "not read yet");

    let first = lib.set_caption(&hash, ocr("WHEN THE\nMOON  HITS")).await.unwrap();
    assert!(first.changed);
    assert_eq!(caption_text(&first.image), Some(("ocr", "WHEN THE MOON HITS".to_owned())));
    assert!(matches!(first.image.caption(), Some(Reading::Ocr { engine, .. }) if engine.as_str() == "vision:1"));
    assert!(!lib.set_caption(&hash, ocr("WHEN THE MOON HITS")).await.unwrap().changed, "same text, same engine");
    assert!(
        lib.set_caption(
            &hash,
            CaptionEdit::Ocr {
                outcome: CaptionText::normalize("WHEN THE MOON HITS"),
                engine: Engine::parse("vision:2").unwrap(),
            }
        )
        .await
        .unwrap()
        .changed,
        "a new engine rewrites the row"
    );

    assert_eq!(
        caption_text(&lib.set_caption(&hash, manual("the moon")).await.unwrap().image),
        Some(("manual", "the moon".into()))
    );
    assert_eq!(
        caption_text(&lib.set_caption(&hash, ocr("something else")).await.unwrap().image),
        Some(("manual", "the moon".into()))
    );
    assert!(!lib.set_caption(&hash, manual("the moon")).await.unwrap().changed);

    let cleared = lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Manual)).await.unwrap();
    assert_eq!(caption_text(&cleared.image), Some(("ocr", "something else".into())));
    assert!(!lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Manual)).await.unwrap().changed);

    let blank = lib.set_caption(&hash, ocr("  \n ")).await.unwrap();
    assert_eq!(blank.image.caption().unwrap().outcome(), &Outcome::Blank);
    let unread = lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Ocr)).await.unwrap();
    assert!(unread.image.caption().is_none());

    let missing = lib.set_caption(ImageHash::of_bytes(b"nothing"), manual("x")).await;
    assert!(matches!(missing, Err(Error::NotFound(_))));
}

#[tokio::test]
async fn captions_stream_as_changes_without_their_text_and_die_with_the_image() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let hash = add_named(&lib, 1, "cat").await;

    let mut feed = Box::pin(lib.watch(None).await.unwrap());
    let _ = lib.set_caption(&hash, ocr("secret words")).await.unwrap();
    let _ = lib.set_caption(&hash, manual("more words")).await.unwrap();
    let _ = lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Manual)).await.unwrap();
    let _ = lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Manual)).await.unwrap();
    let _ = lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Ocr)).await.unwrap();

    let mut seen = vec![];
    for _ in 0..4 {
        let c = change(next_change(&mut feed).await);
        assert_eq!((c.kind, &c.image), (ChangeKind::Captioned, &hash));
        seen.push(c.detail.unwrap());
    }
    assert_eq!(seen, ["ocr", "manual", "cleared:manual", "cleared:ocr"]);

    let _ = lib.set_caption(&hash, manual("gone soon")).await.unwrap();
    lib.delete(&hash).await.unwrap();
    assert!(lib.search(&SearchQuery::parse("gone")).await.unwrap().hits.is_empty());
}

#[tokio::test]
async fn watch_skips_change_kinds_it_does_not_know() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let hash = add_named(&lib, 1, "cat").await;
    let mut feed = Box::pin(lib.watch(None).await.unwrap());

    let db = tmp.path().join("library/data/kura.db");
    let options = sqlx::sqlite::SqliteConnectOptions::new().filename(db);
    let mut conn = sqlx::ConnectOptions::connect(&options).await.unwrap();
    sqlx::query("INSERT INTO changes (kind, image_hash, detail) VALUES ('from_the_future', ?, NULL)")
        .bind(hash.as_str())
        .execute(&mut conn)
        .await
        .unwrap();

    let _ = lib.rename(&hash, name("dog")).await.unwrap();
    let event = change(next_change(&mut feed).await);
    assert_eq!((event.kind, event.detail.as_deref()), (ChangeKind::Renamed, Some("dog")));
}

#[tokio::test]
async fn search_is_fresh_after_every_kind_of_write() {
    let tmp = tempfile::tempdir().unwrap();
    let lib = open(tmp.path()).await;
    let found = |q: &'static str| {
        let lib = lib.clone();
        async move { lib.search(&SearchQuery::parse(q)).await.unwrap().hits.len() }
    };

    let hash = add_named(&lib, 1, "cat").await;
    assert_eq!(found("cat").await, 1);
    let _ = lib.rename(&hash, name("walrus")).await.unwrap();
    assert_eq!((found("cat").await, found("walrus").await), (0, 1));
    let _ = lib.tag(&hash, &[tag("reaction")]).await.unwrap();
    assert_eq!(found("#reaction").await, 1);
    let _ = lib.untag(&hash, &tag("reaction")).await.unwrap();
    assert_eq!(found("#reaction").await, 0);

    assert_eq!(found("moon").await, 0);
    let _ = lib.set_caption(&hash, ocr("WHEN THE MOON HITS")).await.unwrap();
    assert_eq!(found("moon").await, 1);
    let _ = lib.set_caption(&hash, manual("sun")).await.unwrap();
    assert_eq!((found("moon").await, found("sun").await), (0, 1));
    let _ = lib.set_caption(&hash, CaptionEdit::Clear(CaptionSource::Manual)).await.unwrap();
    assert_eq!(found("moon").await, 1);

    let results = lib.search(&SearchQuery::parse("")).await.unwrap();
    assert_eq!(results.seq, lib.head().await.unwrap());
    lib.delete(&hash).await.unwrap();
    let results = lib.search(&SearchQuery::parse("walrus")).await.unwrap();
    assert!(results.hits.is_empty());
    assert_eq!((results.coverage.images, results.coverage.unread), (0, 0));
}

#[tokio::test]
async fn search_sees_writes_from_another_handle() {
    let tmp = tempfile::tempdir().unwrap();
    let tui = open(tmp.path()).await;
    let server = open(tmp.path()).await;

    let hash = add_named(&server, 1, "cat").await;
    assert_eq!(tui.search(&SearchQuery::parse("moon")).await.unwrap().coverage.unread, 1);
    let _ = server.set_caption(&hash, ocr("full moon")).await.unwrap();

    let results = tui.search(&SearchQuery::parse("moon")).await.unwrap();
    assert_eq!(results.hits.len(), 1);
    assert_eq!(results.coverage.unread, 0);
    assert_eq!(results.seq, tui.head().await.unwrap());
    assert!(results.hits[0].snippet().is_some());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_opens_of_a_fresh_library_all_succeed() {
    let tmp = tempfile::tempdir().unwrap();
    let paths = LibraryPaths::under(tmp.path().join("library"));
    let opens: Vec<_> = (0..8).map(|_| tokio::spawn(Library::open(paths.clone()))).collect();
    for open in opens {
        open.await.unwrap().unwrap().close().await;
    }
}
