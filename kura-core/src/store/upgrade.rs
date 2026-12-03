use std::{collections::HashSet, path::Path};

use sqlx::{SqlitePool, migrate::MigrateError};

use scuttle_sync::{Clock, ReplicaId, Stamp};

use crate::{
    caption::CaptionSource,
    error::{Error, Result, ResultExt, internal},
    model::{ImageName, MediaType},
    store::{Query, Store, files::Layout, sync::ReplicaRow},
    sync::{Edit, Marks, record},
};

pub(crate) async fn run(store: &Store, layout: &Layout) -> Result<()> {
    legacy_pre_0002(store.pool(), layout).await?;
    sqlx::migrate!().run(store.pool()).await.map_err(|e| match e {
        MigrateError::VersionMissing(v) => Error::Setup(format!(
            "this library was upgraded by a newer version of kura (migration {v}); update kura to open it"
        )),
        e => internal("running migrations", e),
    })?;
    bootstrap_sync(store).await
}

async fn bootstrap_sync(store: &Store) -> Result<()> {
    let mut tx = store.begin_write().await?;
    if tx.replica().await?.is_some() {
        return Ok(());
    }
    let me = ReplicaId::random();
    tx.put_replica(ReplicaRow { me, clock: Clock::new(me).last(), restored: false }).await?;

    let mut images = tx.images(Query::default()).await?;
    images.sort_by_key(|image| image.created_at);
    for image in images {
        let at = u64::try_from(image.created_at.as_millisecond()).unwrap_or(0);
        let (ocr, manual) = tx.caption_rows(&image.hash).await?;
        let hash = image.hash.clone();
        let mut edits = vec![Edit::Add {
            image: hash.clone(),
            name: image.name,
            extension: image.extension,
            created_at: image.created_at,
            tags: image.tags,
        }];
        for (source, value) in [(CaptionSource::Ocr, ocr), (CaptionSource::Manual, manual)] {
            if let Some(value) = value.and_then(|v| v.repaired(source)) {
                edits.push(Edit::Caption { image: hash.clone(), source, value: Some(value) });
            }
        }
        for edit in edits {
            let (_, _, stamp) = record::append_local(&mut tx, &edit, at).await?;
            record::merge(&mut tx, &edit, stamp).await?;
        }
    }
    tx.commit().await
}

pub(crate) async fn check_restored(store: &Store, marks: &Marks) -> Result<()> {
    let mut tx = store.begin_write().await?;
    let Some(replica) = tx.replica().await? else { return Ok(()) };
    let head = tx.head_of(replica.me).await?.map_or(0, |h| h.seq);
    let mark = marks.read(replica.me);
    if mark <= head {
        return Ok(());
    }
    let me = ReplicaId::random();
    let clock = Stamp::new(replica.clock.wall_ms(), replica.clock.counter(), me);
    tx.put_replica(ReplicaRow { me, clock, restored: false }).await?;
    tx.commit().await?;
    crate::warn(format!(
        "this library was restored from a backup (its log ends at {head}, it had reached {mark}); \
         it now syncs as a new device"
    ));
    Ok(())
}

async fn legacy_pre_0002(pool: &SqlitePool, layout: &Layout) -> Result<()> {
    // Unchecked queries: the compile-time schema no longer has `file_path`.
    let has_legacy_column: bool =
        sqlx::query_scalar("SELECT COUNT(*) > 0 FROM pragma_table_info('images') WHERE name = 'file_path'")
            .fetch_one(pool)
            .await
            .internal("inspecting schema")?;
    if !has_legacy_column {
        return Ok(());
    }

    let rows: Vec<(i64, String, String, String)> =
        sqlx::query_as("SELECT id, hash, name, file_path FROM images ORDER BY id")
            .fetch_all(pool)
            .await
            .internal("reading legacy images")?;

    let mut taken = HashSet::new();
    let mut plan = Vec::with_capacity(rows.len());
    for (id, hash, name, file_path) in rows {
        let old_path = match Path::new(&file_path).file_name() {
            Some(file_name) => layout.pictures_file(file_name),
            None => layout.pictures_file(std::ffi::OsStr::new(&hash)),
        };
        let old_path = old_path.as_path();
        let extension = legacy_extension(layout, &hash, old_path).await;
        let target = layout.image_path(&crate::model::ImageHash::from_row(hash.clone()), &extension);

        if exists(old_path).await && !exists(&target).await {
            tokio::fs::rename(old_path, &target).await.internal("moving legacy image")?;
        }

        let base = ImageName::parse(&name).unwrap_or_else(|_| ImageName::slug_from_hint(Some(&name)));
        let mut unique = base.clone();
        let mut n = 2;
        while !taken.insert(unique.as_str().to_ascii_lowercase()) {
            unique = base.with_suffix(n);
            n += 1;
        }

        plan.push((id, unique, format!("{hash}.{extension}")));
    }

    let mut tx = pool.begin().await.internal("upgrading legacy library")?;
    for (id, name, file_name) in plan {
        sqlx::query("UPDATE images SET name = ?, file_path = ? WHERE id = ?")
            .bind(name.as_str())
            .bind(file_name)
            .bind(id)
            .execute(&mut *tx)
            .await
            .internal("upgrading legacy image")?;
    }
    tx.commit().await.internal("upgrading legacy library")
}

async fn legacy_extension(layout: &Layout, hash: &str, old_path: &Path) -> String {
    let old_extension = old_path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .filter(|e| !e.is_empty())
        .unwrap_or_else(|| "bin".to_owned());

    if let Some(media) = sniff_file(old_path).await {
        return media.extension().to_owned();
    }

    let hash = crate::model::ImageHash::from_row(hash.to_owned());
    for candidate in ["png", "jpg", "gif", "webp", old_extension.as_str()] {
        if exists(&layout.image_path(&hash, candidate)).await {
            return candidate.to_owned();
        }
    }
    old_extension
}

async fn sniff_file(path: &Path) -> Option<MediaType> {
    use tokio::io::AsyncReadExt;
    let mut file = tokio::fs::File::open(path).await.ok()?;
    let mut head = [0; 12];
    let mut len = 0;
    while len < head.len() {
        let n = file.read(&mut head[len..]).await.ok()?;
        if n == 0 {
            break;
        }
        len += n;
    }
    MediaType::from_bytes(&head[..len]).ok()
}

async fn exists(path: &Path) -> bool {
    tokio::fs::try_exists(path).await.unwrap_or(false)
}
