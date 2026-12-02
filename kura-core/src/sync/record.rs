use jiff::Timestamp;
use scuttle_sync::{Clock, Digest, Merge, Op, ReplicaId, Stamp, next_local_seq};

use super::{Edit, RawEdit, project::Projected, sync_error};
use crate::{
    error::{Result, internal},
    store::{WriteTx, files::Layout},
};

pub(crate) use super::project::project;

#[derive(Debug)]
pub(crate) struct Recorded {
    pub(crate) replica: ReplicaId,
    pub(crate) seq: u64,
    pub(crate) projected: Projected,
}

pub(crate) async fn record_local(tx: &mut WriteTx, layout: &Layout, edit: Edit) -> Result<Recorded> {
    let now = u64::try_from(Timestamp::now().as_millisecond()).unwrap_or(0);
    record_local_at(tx, layout, edit, now).await
}

pub(crate) async fn record_local_at(tx: &mut WriteTx, layout: &Layout, edit: Edit, wall_ms: u64) -> Result<Recorded> {
    let (replica, seq, stamp) = append_local(tx, &edit, wall_ms).await?;
    let projected = apply(tx, layout, &edit, stamp).await?;
    Ok(Recorded { replica, seq, projected })
}

pub(crate) async fn append_local(tx: &mut WriteTx, edit: &Edit, wall_ms: u64) -> Result<(ReplicaId, u64, Stamp)> {
    let mut replica = tx.replica().await?.ok_or_else(|| internal("recording edit", "the library has no replica ID"))?;
    let mut clock = Clock::resume(replica.clock);
    let stamp = clock.tick(wall_ms);
    let head = tx.head_of(replica.me).await?;
    let seq = next_local_seq(head.map_or(0, |h| h.seq), replica.restored).map_err(sync_error)?;
    let prev = head.map_or(Digest::ZERO, |h| h.hash(replica.me));
    tx.insert_op(&Op { origin: replica.me, seq, stamp, prev, body: RawEdit::new(edit)? }).await?;
    replica.clock = clock.last();
    tx.put_replica(replica).await?;
    Ok((replica.me, seq, stamp))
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
