use std::path::Path;

use kura_core::{
    CaptionEdit, CaptionText, Engine, ImageFilter, ImageName, Library, LibraryPaths, NewName, PullReport, Source, Tag,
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

async fn open(root: &Path) -> Library {
    Library::open(LibraryPaths::under(root)).await.unwrap()
}

async fn open_trimming(root: &Path) -> Library {
    let limits = kura_core::Limits { keep_ops: 0, ..kura_core::Limits::default() };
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
    let on_mac = add(&mac, 2, "dog", &[]).await;
    mac.delete(on_mac.hash()).await.unwrap();

    arsene.pull_from(&mac).await.unwrap();
    assert!(!arsene.path_of(&dog).exists(), "the sync removed the picture");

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
    assert!(!file.exists(), "the file goes with the row");

    let phone = open(&tmp.path().join("phone")).await;
    phone.pull_from(&mac).await.unwrap();
    assert!(view(&phone).await.is_empty());

    add(&mac, 1, "cat-again", &[]).await;
    sync_both(&mac, &arsene).await;
    assert_eq!(names(&view(&arsene).await), ["cat-again"]);
}

#[tokio::test]
async fn two_images_given_one_name_settle_the_same_everywhere() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    let first = add(&mac, 1, "cat", &[]).await;
    let second = add(&arsene, 2, "cat", &[]).await;
    sync_both(&mac, &arsene).await;

    let rows = view(&mac).await;
    assert_eq!(rows, view(&arsene).await);
    let shown = names(&rows);
    assert!(shown.contains(&"cat"));
    assert_eq!(shown.len(), 2);
    assert!(shown.iter().any(|n| n.starts_with("cat-")), "{shown:?}");

    let holder = rows.iter().find(|r| r.1 == "cat").unwrap().0.clone();
    let other = if holder == first.hash().as_str() { &second } else { &first };
    let _ = mac.rename(holder.parse::<kura_core::ImageHash>().unwrap(), name("tabby")).await.unwrap();
    sync_both(&mac, &arsene).await;
    let rows = view(&arsene).await;
    assert_eq!(rows, view(&mac).await);
    assert_eq!(rows.iter().find(|r| r.0 == other.hash().as_str()).unwrap().1, "cat");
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
async fn a_restore_is_caught_on_open_by_the_mark() {
    let tmp = tempfile::tempdir().unwrap();
    let marks = tmp.path().join("marks");
    let paths = |root: &str| LibraryPaths { marks: marks.clone(), ..LibraryPaths::under(tmp.path().join(root)) };
    let arsene = Library::open(paths("arsene")).await.unwrap();
    add(&arsene, 1, "cat", &[]).await;
    copy_dir(&tmp.path().join("arsene"), &tmp.path().join("backup"));
    add(&arsene, 2, "dog", &[]).await;
    let old_id = arsene.sync_status().await.unwrap().replica;
    arsene.close().await;

    std::fs::remove_dir_all(tmp.path().join("arsene")).unwrap();
    std::fs::rename(tmp.path().join("backup"), tmp.path().join("arsene")).unwrap();
    let restored = Library::open(paths("arsene")).await.unwrap();
    assert_ne!(restored.sync_status().await.unwrap().replica, old_id);
}

#[tokio::test]
async fn libraries_from_before_sync_merge() {
    let tmp = tempfile::tempdir().unwrap();
    let mac = open(&tmp.path().join("mac")).await;
    let arsene = open(&tmp.path().join("arsene")).await;
    add(&mac, 1, "shared", &["a"]).await;
    add(&arsene, 1, "shared-too", &["b"]).await;
    add(&mac, 2, "mac-only", &[]).await;
    add(&arsene, 3, "arsene-only", &[]).await;
    sync_both(&mac, &arsene).await;

    let rows = view(&mac).await;
    assert_eq!(rows, view(&arsene).await);
    assert_eq!(rows.len(), 3);
    let shared = rows.iter().find(|r| r.1.starts_with("shared")).unwrap();
    assert_eq!(shared.2, ["a", "b"], "tags from both sides");
}

const RENAMES: [&str; 6] = ["cat", "Cat", "CAT", "Ä", "ä", "dog"];

async fn random_edits(seed: u64) -> Result<(), String> {
    {
        let tmp = tempfile::tempdir().unwrap();
        let mut libs = Vec::new();
        for i in 0..3 {
            libs.push(open(&tmp.path().join(format!("lib{i}"))).await);
        }
        let mut rng = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
        let mut next = |n: u64| {
            rng = rng.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
            (rng >> 33) % n
        };
        for _ in 0..40 {
            let lib = &libs[next(3) as usize];
            let images = lib.list(&ImageFilter::all()).await.unwrap();
            let pick = |n: u64| images.get(n as usize % images.len().max(1)).map(|i| i.hash().clone());
            match next(7) {
                0 | 1 => {
                    let seed = u8::try_from(next(8)).unwrap();
                    let _ = lib.add(Source::bytes(png(seed), None), NewName::FromSource, &[], None).await;
                }
                2 => {
                    if let Some(h) = pick(next(100)) {
                        let _ = lib.rename(h, name(RENAMES[next(RENAMES.len() as u64) as usize])).await;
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
        let observer = open(&tmp.path().join("observer")).await;
        for lib in &libs {
            observer.pull_from(lib).await.unwrap();
        }
        let first = view(&libs[0]).await;
        for lib in libs[1..].iter().chain([&observer]) {
            if view(lib).await != first {
                return Err(format!("seed {seed}"));
            }
        }
        Ok(())
    }
}

/// Six seeds at once: each is its own set of libraries, and they mostly wait on disk.
#[tokio::test(flavor = "multi_thread")]
async fn random_edits_on_three_libraries_converge() {
    let mut seeds = tokio::task::JoinSet::new();
    for seed in 0..6 {
        seeds.spawn(random_edits(seed));
    }
    let fails: Vec<String> = seeds.join_all().await.into_iter().filter_map(Result::err).collect();
    assert!(fails.is_empty(), "{} seeds failed, first: {}", fails.len(), fails[0]);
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
