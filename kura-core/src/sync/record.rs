use jiff::Timestamp;
use scuttle_sync::{Clock, Digest, Merge, Op, Stamp, next_local_seq};

use super::{Edit, RawEdit, project::Projected, sync_error};
use crate::{
    error::{Result, internal},
    store::{WriteTx, files::Layout},
};

pub(crate) use super::project::project;

pub(crate) async fn record_local(tx: &mut WriteTx, layout: &Layout, edit: Edit) -> Result<Projected> {
    let now = u64::try_from(Timestamp::now().as_millisecond()).unwrap_or(0);
    let stamp = append_local(tx, &edit, now).await?;
    apply(tx, layout, &edit, stamp).await
}

pub(crate) async fn append_local(tx: &mut WriteTx, edit: &Edit, wall_ms: u64) -> Result<Stamp> {
    let mut replica = tx.replica().await?.ok_or_else(|| internal("recording edit", "the library has no replica ID"))?;
    let mut clock = Clock::resume(replica.clock);
    let stamp = clock.tick(wall_ms);
    let head = tx.head_of(replica.me).await?;
    let seq = next_local_seq(head.map_or(0, |h| h.seq), replica.restored).map_err(sync_error)?;
    let prev = head.map_or(Digest::ZERO, |h| h.hash(replica.me));
    tx.insert_op(&Op { origin: replica.me, seq, stamp, prev, body: RawEdit::new(edit)? }).await?;
    replica.clock = clock.last();
    tx.put_replica(replica).await?;
    tx.note_local(replica.me, seq);
    Ok(stamp)
}

pub(crate) async fn apply(tx: &mut WriteTx, layout: &Layout, edit: &Edit, stamp: Stamp) -> Result<Projected> {
    let doc = merge(tx, edit, stamp).await?;
    project(tx, layout, edit.image(), &doc).await
}

pub(crate) async fn merge(tx: &mut WriteTx, edit: &Edit, stamp: Stamp) -> Result<super::ImageDoc> {
    let hash = edit.image();
    let mut doc = tx.doc(hash).await?.unwrap_or_default();
    doc.merge_from(&edit.delta(stamp));
    tx.put_doc(hash, &doc).await?;
    Ok(doc)
}
