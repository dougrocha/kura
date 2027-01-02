use jiff::Timestamp;
use scuttle_sync::{Clock, Digest, Merge, Op, Stamp, next_local_seq};

use super::{Edit, RawEdit, project::Projected, sync_error};
use crate::{
    error::{Result, internal},
    store::{Tx, files::Layout, sync::ReplicaRow},
};

pub(crate) use super::project::project;

pub(crate) async fn record_local(tx: &mut Tx, layout: &Layout, edit: Edit, now: Timestamp) -> Result<Projected> {
    let edit = observe(tx, edit).await?;
    let now = u64::try_from(now.as_millisecond()).unwrap_or(0);
    let stamp = append_local(tx, &edit, now).await?;
    apply(tx, layout, &edit, stamp).await
}

pub(crate) async fn record_local_at_version(
    tx: &mut Tx,
    layout: &Layout,
    edit: Edit,
    stamp: Stamp,
    version: Stamp,
) -> Result<Projected> {
    let edit = observe(tx, edit).await?;
    let mut replica = tx.replica().await?.ok_or_else(|| internal("recording edit", "the library has no replica ID"))?;
    let mut clock = Clock::resume(replica.clock);
    clock.observe(&stamp);
    replica.clock = clock.last();
    append_version(tx, replica, &edit, stamp, version).await?;
    apply_version(tx, layout, &edit, stamp, version).await
}

async fn observe(tx: &mut Tx, edit: Edit) -> Result<Edit> {
    match edit {
        Edit::Delete { image, observed } if observed.is_empty() => {
            let observed = tx.doc(&image).await?.unwrap_or_default().observed_versions();
            Ok(Edit::Delete { image, observed })
        }
        Edit::Purge { image, observed } if observed.is_empty() => {
            let observed = tx.doc(&image).await?.unwrap_or_default().observed_versions();
            Ok(Edit::Purge { image, observed })
        }
        edit => Ok(edit),
    }
}

pub(crate) async fn append_local(tx: &mut Tx, edit: &Edit, wall_ms: u64) -> Result<Stamp> {
    let mut replica = tx.replica().await?.ok_or_else(|| internal("recording edit", "the library has no replica ID"))?;
    let mut clock = Clock::resume(replica.clock);
    let stamp = clock.tick(wall_ms);
    replica.clock = clock.last();
    append(tx, replica, edit, stamp).await?;
    Ok(stamp)
}

async fn append(tx: &mut Tx, replica: ReplicaRow, edit: &Edit, stamp: Stamp) -> Result<()> {
    append_version(tx, replica, edit, stamp, stamp).await
}

async fn append_version(tx: &mut Tx, replica: ReplicaRow, edit: &Edit, stamp: Stamp, version: Stamp) -> Result<()> {
    let head = tx.head_of(replica.me).await?;
    let seq = next_local_seq(head.map_or(0, |h| h.seq), replica.restored).map_err(sync_error)?;
    let prev = head.map_or(Digest::ZERO, |h| h.hash(replica.me));
    let body = if version == stamp { RawEdit::new(edit)? } else { RawEdit::with_version(edit, Some(version))? };
    tx.insert_op(&Op { origin: replica.me, seq, stamp, prev, body }).await?;
    tx.put_replica(replica).await?;
    tx.note_local(replica.me, seq);
    Ok(())
}

pub(crate) async fn apply(tx: &mut Tx, layout: &Layout, edit: &Edit, stamp: Stamp) -> Result<Projected> {
    apply_version(tx, layout, edit, stamp, stamp).await
}

pub(crate) async fn apply_version(
    tx: &mut Tx,
    layout: &Layout,
    edit: &Edit,
    stamp: Stamp,
    version: Stamp,
) -> Result<Projected> {
    let doc = merge_version(tx, edit, stamp, version).await?;
    project(tx, layout, edit.image(), &doc).await
}

pub(crate) async fn merge(tx: &mut Tx, edit: &Edit, stamp: Stamp) -> Result<super::ImageDoc> {
    merge_version(tx, edit, stamp, stamp).await
}

async fn merge_version(tx: &mut Tx, edit: &Edit, stamp: Stamp, version: Stamp) -> Result<super::ImageDoc> {
    let hash = edit.image();
    let mut doc = tx.doc(hash).await?.unwrap_or_default();
    doc.merge_from(&edit.delta(stamp));
    if version != stamp {
        doc.versions.remove(&stamp);
    }
    doc.apply_edit(edit, version);
    doc.unpack_compat();
    tx.put_doc(hash, &doc).await?;
    Ok(doc)
}
