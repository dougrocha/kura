use std::collections::{BTreeMap, BTreeSet};

use futures::{StreamExt, TryStreamExt};
use scuttle_sync::{Clock, Head, LogError, Merge, Op, OpLog, Pull, Received, ReplicaId, Stamp, VersionVector};

use super::{
    Edit, Hello, PROTOCOL, Peer, PullReply, PullReport, RawEdit, Snapshot, SnapshotCursor, SyncStatus, record,
    sync_error,
};
use crate::{
    error::{Error, Result},
    library::{Library, Limits},
    model::ImageHash,
    store::{
        Tx,
        files::Staged,
        sync::{LoadedLogIndex, ReplicaRow},
    },
};

const MAX_PAGE: usize = 2000;
const MAX_PAGES: usize = 10_000;
const MAX_BODY: usize = 64 * 1024;
const FILES_AT_ONCE: usize = 8;

struct Loaded {
    replica: ReplicaRow,
    stored: LoadedLogIndex,
    log: OpLog<RawEdit>,
    clock: Clock,
}

enum TheirRun {
    Ops(Vec<Op<RawEdit>>),
    Incomparable,
}

impl TheirRun {
    fn ops(&self) -> Option<&[Op<RawEdit>]> {
        match self {
            Self::Ops(ops) => Some(ops),
            Self::Incomparable => None,
        }
    }
}

fn id_above(floor: ReplicaId) -> ReplicaId {
    let random = ReplicaId::random();
    let floor = floor.as_bytes();
    let Some(raised) = floor.iter().position(|byte| *byte < u8::MAX).filter(|_| random.as_bytes() <= floor) else {
        return random;
    };
    let mut bytes = *random.as_bytes();
    bytes[..raised].copy_from_slice(&floor[..raised]);
    bytes[raised] = floor[raised] + 1;
    ReplicaId::from_bytes(bytes)
}

fn vector_lacking(theirs: &VersionVector, origin: ReplicaId, base: Option<Head>) -> VersionVector {
    let mut have: BTreeMap<ReplicaId, Head> = theirs.iter().collect();
    match base {
        Some(base) => have.insert(origin, base),
        None => have.remove(&origin),
    };
    have.into_iter().collect()
}

fn doc_ahead_of_vector(snapshot: &Snapshot) -> Option<&ImageHash> {
    let ahead = |stamp: Stamp| snapshot.vector.head(stamp.replica()).is_some_and(|head| stamp > head.stamp);
    snapshot.docs.iter().find(|(_, doc)| doc.stamps().any(ahead)).map(|(hash, _)| hash)
}

async fn replica_of(tx: &mut Tx) -> Result<ReplicaRow> {
    tx.replica().await?.ok_or_else(|| Error::Setup("the library has no replica ID".into()))
}

async fn snapshot_page(tx: &mut Tx, after: Option<&ImageHash>, limit: usize) -> Result<Snapshot> {
    let vector = tx.vector().await?;
    let mut docs = tx.docs_after(after, limit + 1).await?;
    let more = docs.len() > limit;
    docs.truncate(limit);
    let next = docs.last().map(|(hash, _)| hash.clone()).filter(|_| more);
    Ok(Snapshot { vector, docs, next })
}

fn vector_has_gone_back(first: &VersionVector, later: &VersionVector) -> bool {
    first.iter().any(|(origin, head)| later.seq(origin) < head.seq)
}

async fn load(tx: &mut Tx) -> Result<Loaded> {
    let replica = replica_of(tx).await?;
    let parts = tx.load_log(replica).await?;
    let stored = LoadedLogIndex::of(&parts);
    let log = OpLog::from_parts(parts).map_err(sync_error)?;
    Ok(Loaded { replica, stored, log, clock: Clock::resume(replica.clock) })
}

async fn gather_snapshot(peer: &impl Peer, have: &VersionVector, page: usize, first: Snapshot) -> Result<Snapshot> {
    let vector = first.vector.clone();
    let mut docs = Vec::new();
    let mut current = first;
    let mut after: Option<ImageHash> = None;
    for _ in 0..MAX_PAGES {
        if let Some(hash) = doc_ahead_of_vector(&current) {
            return Err(Error::Sync(format!("the peer's snapshot has a stamp on {hash} newer than its own edits")));
        }
        if (after.is_some() || current.next.is_some()) && current.docs.len() > page {
            return Err(Error::Sync(format!("the peer sent {} docs when asked for {page}", current.docs.len())));
        }
        let next = current.next.take();
        docs.append(&mut current.docs);
        let Some(next) = next else { return Ok(Snapshot { vector, docs, next: None }) };
        if after.as_ref().is_some_and(|after| next <= *after) {
            return Err(Error::Sync("the peer keeps saying it has more of its snapshot but sends nothing new".into()));
        }
        let cursor = SnapshotCursor { after: Some(next.clone()) };
        after = Some(next);
        current = match peer.pull(have, page, Some(&cursor)).await? {
            PullReply::Snapshot(snapshot) => snapshot,
            PullReply::Ops { .. } => return Err(Error::Sync("the peer stopped sending its snapshot".into())),
        };
        if vector_has_gone_back(&vector, &current.vector) {
            return Err(Error::Sync("the peer's snapshot went back in time while it was being sent".into()));
        }
    }
    Err(Error::Sync(format!("the peer was still sending its snapshot after {MAX_PAGES} pages")))
}

impl Loaded {
    fn rebirth_above(&mut self, origin: ReplicaId) {
        let new = id_above(origin);
        self.log.rebirth(new);
        self.clock.rename(new);
    }

    async fn save(self, tx: &mut Tx) -> Result<ReplicaRow> {
        let after = self.log.into_parts();
        tx.save_log(&self.stored, &after).await?;
        let replica = ReplicaRow { me: after.me, clock: self.clock.last(), restored: after.restored };
        tx.put_replica(replica).await?;
        Ok(replica)
    }
}

fn readable_held_writes(
    loaded: &Loaded,
    queued: &BTreeMap<ImageHash, BTreeSet<Stamp>>,
) -> BTreeMap<ImageHash, super::ImageDoc> {
    let mut held: BTreeMap<ImageHash, super::ImageDoc> = BTreeMap::new();
    for (origin, _) in loaded.log.vector().iter() {
        let after = loaded.log.floor(origin).saturating_sub(1);
        for op in loaded.log.ops_of(origin, after).unwrap_or_default() {
            if let Some(edit) = op.body.parse().filter(|edit| queued.contains_key(edit.image())) {
                held.entry(edit.image().clone()).or_default().merge_from(&edit.delta(op.stamp));
            }
        }
    }
    held
}

impl Library {
    pub async fn sync_hello(&self) -> Result<Hello> {
        let mut tx = self.store().begin_read().await?;
        let replica = replica_of(&mut tx).await?;
        Ok(Hello { protocol: PROTOCOL, replica: replica.me, vector: tx.vector().await? })
    }

    async fn vector(&self) -> Result<VersionVector> {
        self.store().begin_read().await?.vector().await
    }

    /// A page of the edits `have` lacks. `limit` is the most to send; without one, a page of
    /// the default size, [`Limits::default`]'s `pull_page`.
    pub async fn sync_pull(&self, have: &VersionVector, limit: Option<usize>) -> Result<PullReply> {
        self.sync_pull_paged(have, limit, None).await
    }

    pub async fn sync_pull_paged(
        &self,
        have: &VersionVector,
        limit: Option<usize>,
        cursor: Option<&SnapshotCursor>,
    ) -> Result<PullReply> {
        let mut tx = self.store().begin_read().await?;
        let limit = limit.unwrap_or(Limits::default().pull_page).clamp(1, MAX_PAGE);
        if let Some(SnapshotCursor { after: Some(after) }) = cursor {
            return Ok(PullReply::Snapshot(snapshot_page(&mut tx, Some(after), limit).await?));
        }
        let loaded = load(&mut tx).await?;
        loaded.log.check_pull(have).map_err(|e| match e {
            LogError::Restored { .. } => Error::HistoryDiverged(
                "you hold newer edits of this library than it does, so it was restored from a backup or copied: \
                 run `kura sync pull` on it from your device first"
                    .into(),
            ),
            LogError::Forked { origin, seq } => Error::HistoryDiverged(format!(
                "you hold a different edit #{seq} from device {origin} than this library does, \
                 so that device was restored from a backup or copied after the two of you synced. \
                 Run `kura sync repair` on whichever of the two devices should give up its copy"
            )),
            e => sync_error(e),
        })?;
        Ok(match loaded.log.ops_since(have, limit) {
            Pull::Ops { ops, complete } => PullReply::Ops { ops, complete },
            Pull::Snapshot if cursor.is_some() => PullReply::Snapshot(snapshot_page(&mut tx, None, limit).await?),
            Pull::Snapshot => {
                PullReply::Snapshot(Snapshot { vector: loaded.log.vector(), docs: tx.all_docs().await?, next: None })
            }
        })
    }

    pub async fn sync_status(&self) -> Result<SyncStatus> {
        let mut tx = self.store().begin_read().await?;
        let replica = replica_of(&mut tx).await?;
        let peers = tx.peer_vectors().await?.len();
        Ok(SyncStatus { replica: replica.me, vector: tx.vector().await?, ops_held: tx.ops_held().await?, peers })
    }

    pub async fn pull_from(&self, peer: &impl Peer) -> Result<PullReport> {
        self.sync_from(peer, false).await
    }

    /// Pull, after giving up this library's history of every device whose history the
    /// peer holds differently: the fork a restored or copied device left behind. Values
    /// only the fork wrote, and that still show here, are re-sent as this library's own
    /// edits once the peer's history is in.
    pub async fn repair_from(&self, peer: &impl Peer) -> Result<PullReport> {
        self.sync_from(peer, true).await
    }

    async fn sync_from(&self, peer: &impl Peer, repair: bool) -> Result<PullReport> {
        let hello = peer.hello().await?;
        if hello.protocol != PROTOCOL {
            return Err(Error::Sync(format!(
                "the peer speaks sync protocol {}, this kura speaks {PROTOCOL}",
                hello.protocol
            )));
        }
        let mut report = PullReport::default();

        let check = {
            let mut tx = self.store().begin_read().await?;
            let mut loaded = load(&mut tx).await?;
            if hello.replica == loaded.replica.me && hello.vector == loaded.log.vector() {
                return Err(Error::Sync("that peer is this library or a copy of it; if it's a copy that has been edited since, run `kura sync repair` on it".into()));
            }
            loaded.log.check_peer(&hello.vector)
        };
        let first = self.store().begin_read().await?.peer_vectors().await?.is_empty();
        if first {
            self.store().backup_once("before-first-sync", self.layout()).await?;
        }
        match check {
            Ok(()) => {}
            Err(LogError::Restored { .. }) => {
                let me = {
                    let mut tx = self.store().begin_read().await?;
                    load(&mut tx).await?.replica.me
                };
                self.cut_fork(peer, me, &hello.vector).await?;
                report.reborn = true;
            }
            Err(LogError::Forked { .. }) if repair => {}
            Err(LogError::Forked { origin, seq }) => {
                return Err(Error::Sync(format!(
                    "this library and the peer hold a different edit #{seq} from device {origin}: one of you \
                     took edits from a restored or copied copy of it. Run `kura sync repair` with this peer on \
                     whichever of the two should give up its copy"
                )));
            }
            Err(e) => return Err(sync_error(e)),
        }
        if repair {
            report.repaired = self.cut_forks(peer, &hello.vector).await?;
        }

        let page = self.limits().pull_page.clamp(1, MAX_PAGE);
        let mut complete = false;
        let mut have = self.vector().await?;
        for _ in 0..MAX_PAGES {
            match peer.pull(&have, page, Some(&SnapshotCursor::default())).await? {
                PullReply::Ops { ops, complete: last } => {
                    if ops.len() > page {
                        return Err(Error::Sync(format!("the peer sent {} edits when asked for {page}", ops.len())));
                    }
                    let empty = ops.is_empty();
                    let now = self.receive_ops(peer, ops, &mut report).await?;
                    if last {
                        complete = true;
                        break;
                    }
                    if empty || now == have {
                        return Err(Error::Sync("the peer keeps saying it has more but sends nothing new".into()));
                    }
                    have = now;
                }
                PullReply::Snapshot(snapshot) => {
                    if report.snapshot {
                        return Err(Error::Sync("the peer sent a second snapshot".into()));
                    }
                    report.snapshot = true;
                    let whole = gather_snapshot(peer, &have, page, snapshot).await?;
                    have = self.receive_snapshot(peer, whole, &mut report).await?;
                }
            }
        }
        if !complete {
            return Err(Error::Sync(format!("the peer was still sending edits after {MAX_PAGES} pages")));
        }
        self.fetch_waiting(peer, &mut report).await?;
        report.reasserted = self.reassert().await?;

        let mut tx = self.store().begin_write().await?;
        let mut loaded = load(&mut tx).await?;
        tx.put_peer(hello.replica, &hello.vector).await?;
        let peers = tx.peer_vectors().await?;
        let keep = self.limits().keep_ops;
        for (origin, head) in loaded.log.vector().iter() {
            let acked = peers.iter().map(|p| loaded.log.acked_by(origin, p)).min().unwrap_or(0);
            loaded.log.trim_through(origin, acked.min(head.seq.saturating_sub(keep)));
        }
        loaded.save(&mut tx).await?;
        tx.commit().await?;
        Ok(report)
    }

    async fn receive_ops(
        &self,
        peer: &impl Peer,
        ops: Vec<Op<RawEdit>>,
        report: &mut PullReport,
    ) -> Result<VersionVector> {
        if let Some(op) = ops.iter().find(|op| op.body.get().len() > MAX_BODY) {
            return Err(Error::Sync(format!("edit #{} from {} is larger than {MAX_BODY} bytes", op.seq, op.origin)));
        }
        let mut wanted = BTreeMap::new();
        for op in &ops {
            if let Some(Edit::Add { image, extension, .. }) = op.body.parse() {
                wanted.entry(image).or_insert_with(|| extension.as_str().to_owned());
            }
        }
        let staged = self.fetch_files(peer, wanted).await?;

        let mut tx = self.store().begin_write().await?;
        let promoted = self.promote_all(staged, report).await?;
        let applied = self.apply_ops(&mut tx, ops, report).await;
        self.commit_or_release_files(tx, applied, promoted).await
    }

    async fn commit_or_release_files<T>(
        &self,
        tx: Tx,
        applied: Result<(Vec<(ImageHash, String)>, T)>,
        promoted: Vec<(ImageHash, String)>,
    ) -> Result<T> {
        match applied {
            Ok((dropped, out)) => {
                tx.commit().await?;
                self.tidy(dropped, promoted).await;
                Ok(out)
            }
            Err(e) => {
                drop(tx);
                self.tidy(Vec::new(), promoted).await;
                Err(e)
            }
        }
    }

    async fn apply_ops(
        &self,
        tx: &mut Tx,
        ops: Vec<Op<RawEdit>>,
        report: &mut PullReport,
    ) -> Result<(Vec<(ImageHash, String)>, VersionVector)> {
        let replica = replica_of(tx).await?;
        let mut log = OpLog::from_parts(tx.load_log_around(replica, &ops).await?).map_err(sync_error)?;
        let mut clock = Clock::resume(replica.clock);
        let mut dropped = Vec::new();
        for op in ops {
            clock.observe(&op.stamp);
            let held = op.clone();
            match log.receive(op).map_err(sync_error)? {
                Received::Duplicate => {}
                Received::New => {
                    tx.insert_op(&held).await?;
                    match held.body.parse() {
                        Some(edit) => {
                            let version = held.body.version().unwrap_or(held.stamp);
                            let p = record::apply_version(tx, self.layout(), &edit, held.stamp, version).await?;
                            dropped.extend(p.dropped);
                            report.applied += 1;
                        }
                        None => report.skipped += 1,
                    }
                }
            }
        }
        tx.put_replica(ReplicaRow { clock: clock.last(), ..replica }).await?;
        Ok((dropped, tx.vector().await?))
    }

    async fn receive_snapshot(
        &self,
        peer: &impl Peer,
        snapshot: Snapshot,
        report: &mut PullReport,
    ) -> Result<VersionVector> {
        if let Some((hash, _)) = snapshot.docs.iter().find(|(_, doc)| !doc.is_valid()) {
            return Err(Error::Sync(format!("the peer's snapshot has an invalid doc for {hash}")));
        }
        let wanted = snapshot
            .docs
            .iter()
            .filter_map(|(hash, doc)| {
                let extension = doc.view().or_else(|| doc.trash_view())?.fixed.extension.as_str().to_owned();
                Some((hash.clone(), extension))
            })
            .collect();
        let staged = self.fetch_files(peer, wanted).await?;

        let mut tx = self.store().begin_write().await?;
        let promoted = self.promote_all(staged, report).await?;
        let merged = self.merge_snapshot(&mut tx, &snapshot, report).await;
        self.commit_or_release_files(tx, merged, promoted).await
    }

    async fn merge_snapshot(
        &self,
        tx: &mut Tx,
        snapshot: &Snapshot,
        report: &mut PullReport,
    ) -> Result<(Vec<(ImageHash, String)>, VersionVector)> {
        let mut loaded = load(tx).await?;
        let replaced = loaded.log.adopt_snapshot(&snapshot.vector).map_err(sync_error)?;
        // The peer is ahead on these devices, so its docs hold all we took from them. A value they
        // lack comes from a history the peer never saw, cut off when that device was restored.
        if !replaced.is_empty() || !tx.queued_reassert().await?.is_empty() {
            let theirs: BTreeMap<_, _> = snapshot.docs.iter().map(|(image, doc)| (image, doc)).collect();
            let nothing = super::ImageDoc::default();
            for (image, doc) in tx.all_docs().await? {
                let theirs = theirs.get(&image).copied().unwrap_or(&nothing);
                if doc.added_before(theirs) {
                    // No edit has this stamp. It only has `reassert` look at the image.
                    tx.queue_reassert(&image, Stamp::new(0, 0, ReplicaId::from_bytes([0; 32]))).await?;
                }
                let missing = doc.stamps_missing_from(theirs);
                for stamp in missing.into_iter().filter(|stamp| replaced.contains(&stamp.replica())) {
                    tx.queue_reassert(&image, stamp).await?;
                }
            }
        }
        for stamp in snapshot.docs.iter().flat_map(|(_, doc)| doc.stamps()) {
            loaded.clock.observe(&stamp);
        }
        let mut dropped = Vec::new();
        for (hash, theirs) in &snapshot.docs {
            let mut doc = tx.doc(hash).await?.unwrap_or_default();
            if doc.merge_from(theirs) {
                tx.put_doc(hash, &doc).await?;
                dropped.extend(record::project(tx, self.layout(), hash, &doc).await?.dropped);
                report.applied += 1;
            }
        }
        let vector = loaded.log.vector();
        loaded.save(tx).await?;
        Ok((dropped, vector))
    }

    async fn fetch_waiting(&self, peer: &impl Peer, report: &mut PullReport) -> Result<()> {
        let waiting = self.store().begin_read().await?.waiting_for_files().await?;
        let mut found = Vec::new();
        for (hash, doc) in waiting {
            let Some(extension) = doc.fixed.as_ref().map(|f| f.extension.as_str().to_owned()) else { continue };
            if let Some(file) = self.fetch_file(peer, &hash).await? {
                found.push((file, extension));
            }
        }
        if found.is_empty() {
            return Ok(());
        }

        let mut tx = self.store().begin_write().await?;
        let promoted = self.promote_all(found, report).await?;
        let projected = async {
            for (hash, _) in &promoted {
                if let Some(doc) = tx.doc(hash).await? {
                    record::project(&mut tx, self.layout(), hash, &doc).await?;
                }
            }
            Ok((Vec::new(), ()))
        }
        .await;
        self.commit_or_release_files(tx, projected, promoted).await
    }

    async fn fetch_run(
        &self,
        peer: &impl Peer,
        origin: ReplicaId,
        theirs: &VersionVector,
        base: Option<Head>,
    ) -> Result<TheirRun> {
        let Some(base) = base else { return self.fetch_run_after(peer, origin, theirs, None).await };
        match self.fetch_run_after(peer, origin, theirs, Some(base)).await {
            Ok(run) => return Ok(run),
            Err(Error::HistoryDiverged(_)) => {}
            Err(e) => return Err(e),
        }
        let TheirRun::Ops(run) = self.fetch_run_after(peer, origin, theirs, None).await? else {
            return Ok(TheirRun::Incomparable);
        };
        match run.iter().find(|op| op.seq == base.seq) {
            Some(op) if op.head().same_op(&base) => Ok(TheirRun::Ops(run)),
            Some(_) => Ok(TheirRun::Incomparable),
            None => Err(Error::Sync(format!(
                "the peer refused this library's edit #{} from device {origin} but sent no edit #{} of its own",
                base.seq, base.seq
            ))),
        }
    }

    async fn fetch_run_after(
        &self,
        peer: &impl Peer,
        origin: ReplicaId,
        theirs: &VersionVector,
        base: Option<Head>,
    ) -> Result<TheirRun> {
        let mut after = base;
        let mut run = Vec::new();
        for _ in 0..MAX_PAGES {
            let vector = vector_lacking(theirs, origin, after);
            match peer.pull(&vector, self.limits().pull_page.clamp(1, MAX_PAGE), None).await? {
                PullReply::Ops { ops, complete } => {
                    let before = run.len();
                    for op in ops.into_iter().filter(|op| op.origin == origin) {
                        if run.last().is_none_or(|last: &Op<RawEdit>| op.seq > last.seq) {
                            run.push(op);
                        }
                    }
                    if let Some(last) = run.last() {
                        after = Some(last.head());
                    }
                    if complete {
                        return Ok(TheirRun::Ops(run));
                    }
                    if run.len() == before {
                        return Err(Error::Sync(format!(
                            "the peer keeps saying it has more of device {origin}'s edits but sends nothing new"
                        )));
                    }
                }
                PullReply::Snapshot(_) => return Ok(TheirRun::Incomparable),
            }
        }
        Err(Error::Sync(format!("the peer was still sending edits after {MAX_PAGES} pages")))
    }

    async fn cut_fork(&self, peer: &impl Peer, origin: ReplicaId, theirs: &VersionVector) -> Result<bool> {
        let (base, floor) = {
            let mut tx = self.store().begin_read().await?;
            let loaded = load(&mut tx).await?;
            (loaded.stored.base(origin), loaded.log.floor(origin))
        };
        let below_floor = theirs.head(origin).is_some_and(|head| head.seq + 1 < floor);
        let their_run =
            if below_floor { TheirRun::Incomparable } else { self.fetch_run(peer, origin, theirs, base).await? };

        let mut tx = self.store().begin_write().await?;
        let mut loaded = load(&mut tx).await?;
        let before = loaded.log.vector().head(origin);
        loaded.log.cut_fork(origin, their_run.ops()).map_err(|e| {
            Error::Sync(format!("the peer sent a broken history of device {origin}, so nothing was changed: {e}"))
        })?;
        let after = loaded.log.vector().head(origin);
        let cut = before != after;
        if cut {
            tx.queue_values_after(origin, after).await?;
        }
        if origin == loaded.replica.me {
            loaded.rebirth_above(origin);
        }
        loaded.save(&mut tx).await?;
        tx.commit().await?;
        Ok(cut)
    }

    async fn cut_forks(&self, peer: &impl Peer, theirs: &VersionVector) -> Result<Vec<ReplicaId>> {
        let suspects: Vec<ReplicaId> = {
            let mut tx = self.store().begin_read().await?;
            let loaded = load(&mut tx).await?;
            let ours = loaded.log.vector();
            theirs
                .iter()
                .filter(|(origin, head)| {
                    *origin != loaded.replica.me && ours.head(*origin).is_some() && !loaded.log.holds(*origin, head)
                })
                .map(|(origin, _)| origin)
                .collect()
        };
        let mut repaired = Vec::new();
        for origin in suspects {
            if self.cut_fork(peer, origin, theirs).await? {
                repaired.push(origin);
            }
        }
        Ok(repaired)
    }

    async fn reassert(&self) -> Result<usize> {
        if self.store().begin_read().await?.queued_reassert().await?.is_empty() {
            return Ok(0);
        }
        let mut tx = self.store().begin_write().await?;
        let queued = tx.take_reassert().await?;
        let Some(fork) = queued.values().flatten().map(Stamp::replica).max() else { return Ok(0) };
        let mut loaded = load(&mut tx).await?;
        let held = readable_held_writes(&loaded, &queued);
        let mut docs = Vec::new();
        for (image, stamps) in queued {
            let Some(doc) = tx.doc(&image).await? else { continue };
            let held = held.get(&image).cloned().unwrap_or_default();
            docs.push((image, stamps, held, doc));
        }
        let edits_as = |me| {
            let edits = docs.iter().flat_map(|(image, stamps, held, doc)| doc.reassert(image, stamps, held, me));
            let mut edits: Vec<_> = edits.collect();
            edits.sort_by_key(|(_, stamp)| *stamp);
            edits
        };
        let me = loaded.replica.me;
        let mut edits = edits_as(me);
        let head = loaded.log.vector().head(me).map(|head| head.stamp);
        // A log must run oldest to newest: peers refuse snapshots of one that doesn't, and a
        // later repair would miss edits in it. So edits older than our last one need a new log.
        // They only win over the originals if our ID sorts after the fork's.
        if edits.first().is_some_and(|(_, oldest)| Some(*oldest) <= head || me < fork) {
            loaded.rebirth_above(fork);
            edits = edits_as(loaded.save(&mut tx).await?.me);
        }
        let sent = edits.len();
        let mut dropped = Vec::new();
        for (edit, stamp) in edits {
            let version = Stamp::new(stamp.wall_ms(), stamp.counter(), fork);
            dropped
                .extend(record::record_local_at_version(&mut tx, self.layout(), edit, stamp, version).await?.dropped);
        }
        tx.commit().await?;
        self.tidy(dropped, Vec::new()).await;
        Ok(sent)
    }

    async fn fetch_files(
        &self,
        peer: &impl Peer,
        wanted: BTreeMap<ImageHash, String>,
    ) -> Result<Vec<(Staged, String)>> {
        futures::stream::iter(wanted)
            .map(|(hash, extension)| async move {
                if self.needs_file(&hash, &extension).await?
                    && let Some(file) = self.fetch_file(peer, &hash).await?
                {
                    return Ok(Some((file, extension)));
                }
                Ok(None)
            })
            .buffered(FILES_AT_ONCE)
            .try_filter_map(|fetched| std::future::ready(Ok(fetched)))
            .try_collect()
            .await
    }

    async fn needs_file(&self, hash: &ImageHash, extension: &str) -> Result<bool> {
        Ok(!tokio::fs::try_exists(self.layout().image_path(hash, extension)).await.unwrap_or(false))
    }

    async fn fetch_file(&self, peer: &impl Peer, hash: &ImageHash) -> Result<Option<Staged>> {
        let Some(source) = peer.file(hash).await? else { return Ok(None) };
        match self.layout().stage(source, self.limits().max_image_bytes).await {
            Ok(staged) if staged.hash == *hash => Ok(Some(staged)),
            Ok(_) => {
                crate::warn(format!("the peer sent different bytes for {hash}; skipping it"));
                Ok(None)
            }
            Err(e) => {
                crate::warn(format!("couldn't fetch {hash} from the peer: {e}"));
                Ok(None)
            }
        }
    }

    async fn promote_all(
        &self,
        staged: Vec<(Staged, String)>,
        report: &mut PullReport,
    ) -> Result<Vec<(ImageHash, String)>> {
        let mut promoted = Vec::with_capacity(staged.len());
        for (file, extension) in staged {
            let hash = file.hash.clone();
            self.layout().promote_as(file, &extension).await?;
            report.files += 1;
            promoted.push((hash, extension));
        }
        self.layout().sync_pictures_dir().await;
        Ok(promoted)
    }

    async fn tidy(&self, dropped: Vec<(ImageHash, String)>, promoted: Vec<(ImageHash, String)>) {
        for (hash, extension) in dropped.into_iter().chain(promoted) {
            self.collect(&hash, &extension).await;
        }
    }
}

impl Peer for Library {
    async fn hello(&self) -> Result<Hello> {
        self.sync_hello().await
    }

    async fn pull(&self, have: &VersionVector, limit: usize, cursor: Option<&SnapshotCursor>) -> Result<PullReply> {
        self.sync_pull_paged(have, Some(limit), cursor).await
    }

    async fn file(&self, hash: &ImageHash) -> Result<Option<crate::source::Source>> {
        let path = match self.image(hash).await {
            Ok(image) => self.path_of(&image),
            Err(Error::NotFound(_)) => {
                let Some(trashed) = self.trash().await?.into_iter().find(|image| image.hash() == hash) else {
                    return Ok(None);
                };
                self.path_of(&trashed)
            }
            Err(e) => return Err(e),
        };
        if !tokio::fs::try_exists(&path).await.unwrap_or(false) {
            return Ok(None);
        }
        Ok(Some(crate::source::Source::path(path).await?))
    }
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use crate::{
        library::{Library, LibraryPaths, Limits},
        model::ImageName,
        source::Source,
    };

    fn png(seed: u8) -> Vec<u8> {
        let mut out = std::io::Cursor::new(Vec::new());
        image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 2, 7]))
            .write_to(&mut out, image::ImageFormat::Png)
            .unwrap();
        out.into_inner()
    }

    async fn open(root: &Path, pull_page: usize) -> Library {
        let limits = Limits { flush_pictures: false, pull_page, ..Limits::default() };
        Library::open_with(LibraryPaths::under(root), limits).await.unwrap()
    }

    #[test]
    fn a_new_id_always_sorts_after_the_one_it_replaces() {
        for full in 0..32 {
            let mut floor = [0xfe; 32];
            floor[..full].fill(0xff);
            let floor = scuttle_sync::ReplicaId::from_bytes(floor);
            assert!(super::id_above(floor) > floor, "{full}");
        }
    }

    #[tokio::test]
    async fn a_pull_of_many_pages_loads_the_log_as_often_as_a_pull_of_one() {
        let tmp = tempfile::tempdir().unwrap();
        let theirs = open(&tmp.path().join("theirs"), 500).await;
        for seed in 0..7 {
            let name = ImageName::parse(&format!("image-{seed}")).unwrap();
            let _ = theirs.add(Source::bytes(png(seed), None), name, &[], None).await.unwrap();
        }
        let (one_page, many_pages) =
            (open(&tmp.path().join("one"), 500).await, open(&tmp.path().join("many"), 2).await);

        one_page.pull_from(&theirs).await.unwrap();
        many_pages.pull_from(&theirs).await.unwrap();

        let want = theirs.sync_status().await.unwrap().vector;
        assert_eq!(many_pages.sync_status().await.unwrap().vector, want);
        assert_eq!(one_page.sync_status().await.unwrap().vector, want);
        assert_eq!(many_pages.store().log_loads(), one_page.store().log_loads());
    }
}
