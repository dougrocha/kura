use sqlx::migrate::MigrateError;

use scuttle_sync::{Clock, ReplicaId, Stamp};

use crate::{
    caption::CaptionSource,
    error::{Error, Result, internal},
    store::{Query, Store, sync::ReplicaRow},
    sync::{Edit, SafeExtension, record},
};

pub(crate) async fn run(store: &Store, new_replica: Option<ReplicaId>) -> Result<()> {
    sqlx::migrate!().run(store.pool()).await.map_err(|e| match e {
        MigrateError::VersionMissing(v) => Error::Setup(format!(
            "this library was upgraded by a newer version of kura (migration {v}); update kura to open it"
        )),
        e => internal("running migrations", e),
    })?;
    bootstrap_sync(store, new_replica).await
}

async fn bootstrap_sync(store: &Store, new_replica: Option<ReplicaId>) -> Result<()> {
    let mut tx = store.begin_write().await?;
    if tx.replica().await?.is_some() {
        return Ok(());
    }
    let me = new_replica.unwrap_or_else(ReplicaId::random);
    tx.put_replica(ReplicaRow { me, clock: Clock::new(me).last(), restored: false }).await?;

    let mut images = tx.images(Query::default()).await?;
    images.sort_by_key(|image| image.created_at);
    for image in images {
        let at = u64::try_from(image.created_at.as_millisecond()).unwrap_or(0);
        let (ocr, manual) = tx.caption_rows(&image.hash).await?;
        let hash = image.hash.clone();
        let Some(extension) = SafeExtension::parse(&image.extension) else {
            crate::warn(format!("not syncing {}: its file extension '{}' is unusual", image.name, image.extension));
            continue;
        };
        let mut edits = vec![Edit::Add {
            image: hash.clone(),
            name: image.name,
            extension,
            created_at: image.created_at,
            tags: image.tags,
        }];
        for (source, value) in [(CaptionSource::Ocr, ocr), (CaptionSource::Manual, manual)] {
            if let Some(value) = value.and_then(|v| v.repaired(source)) {
                edits.push(Edit::Caption { image: hash.clone(), source, value: Some(value) });
            }
        }
        for edit in edits {
            let stamp = record::append_local(&mut tx, &edit, at).await?;
            record::merge(&mut tx, &edit, stamp).await?;
        }
    }
    tx.commit().await
}

pub(crate) async fn check_restored(store: &Store) -> Result<()> {
    let mut tx = store.begin_write().await?;
    let Some(replica) = tx.replica().await? else { return Ok(()) };
    let head = tx.head_of(replica.me).await?.map_or(0, |h| h.seq);
    let mark = store.marks.read(replica.me);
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
