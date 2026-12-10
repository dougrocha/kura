use std::collections::{BTreeMap, BTreeSet};

use scuttle_sync::{
    Clock, Head, LogError, Merge, Op, OpLog, Pull, Received, ReplicaId, Stamp, VersionVector,
};

use super::{
    Edit, Hello, PROTOCOL, Peer, PullReply, PullReport, RawEdit, Snapshot, SyncStatus, project::Projected, record,
    sync_error,
};
use crate::{
    error::{Error, Result},
    library::{Library, Limits},
    model::ImageHash,
    store::{
        Tx,
        files::Staged,
        sync::{ReplicaRow, Stored},
    },
};

pub(crate) const MAX_PAGE: usize = 2000;
const MAX_PAGES: usize = 10_000;
const MAX_BODY: usize = 64 * 1024;

struct Loaded {
    replica: ReplicaRow,
    stored: Stored,
    log: OpLog<RawEdit>,
    clock: Clock,
}

async fn load(tx: &mut Tx) -> Result<Loaded> {
    let replica = tx.replica().await?.ok_or_else(|| Error::Setup("the library has no replica ID".into()))?;
    let parts = tx.load_log(replica).await?;
    let stored = Stored::of(&parts);
    let log = OpLog::from_parts(parts).map_err(sync_error)?;
    Ok(Loaded { replica, stored, log, clock: Clock::resume(replica.clock) })
}

impl Loaded {
    async fn save(self, tx: &mut Tx) -> Result<ReplicaRow> {
        let after = self.log.into_parts();
        tx.save_log(&self.stored, &after).await?;
        let replica = ReplicaRow { me: after.me, clock: self.clock.last(), restored: after.restored };
        tx.put_replica(replica).await?;
        Ok(replica)
    }
}

impl Library {
    pub async fn sync_hello(&self) -> Result<Hello> {
        let mut tx = self.store().begin_read().await?;
        let loaded = load(&mut tx).await?;
        Ok(Hello { protocol: PROTOCOL, replica: loaded.replica.me, vector: loaded.log.vector() })
    }

    async fn vector(&self) -> Result<VersionVector> {
        let mut tx = self.store().begin_read().await?;
        Ok(load(&mut tx).await?.log.vector())
    }

    /// A page of the edits `have` lacks. `limit` is the most to send; without one, a page of
    /// the default size, [`Limits::default`]'s `pull_page`.
    pub async fn sync_pull(&self, have: &VersionVector, limit: Option<usize>) -> Result<PullReply> {
        let mut tx = self.store().begin_read().await?;
        let loaded = load(&mut tx).await?;
        loaded.log.check_pull(have).map_err(|e| match e {
            LogError::Restored { .. } => Error::Sync(
                "you hold newer edits of this library than it does, so it was restored from a backup or copied: \
                 run `kura sync pull` on it from your device first"
                    .into(),
            ),
            LogError::Forked { origin, seq } => Error::Sync(format!(
                "you hold a different edit #{seq} from device {origin} than this library does, \
                 so that device was restored from a backup or copied after the two of you synced. \
                 Run `kura sync repair` on whichever of the two devices should give up its copy"
            )),
            e => sync_error(e),
        })?;
        Ok(match loaded.log.ops_since(have, limit.unwrap_or(Limits::default().pull_page).clamp(1, MAX_PAGE)) {
            Pull::Ops { ops, complete } => PullReply::Ops { ops, complete },
            Pull::Snapshot => PullReply::Snapshot(Snapshot { vector: loaded.log.vector(), docs: tx.all_docs().await? }),
        })
    }

    pub async fn sync_status(&self) -> Result<SyncStatus> {
        let mut tx = self.store().begin_read().await?;
        let loaded = load(&mut tx).await?;
        let peers = tx.peer_vectors().await?.len();
        Ok(SyncStatus { replica: loaded.replica.me, vector: loaded.log.vector(), ops_held: loaded.log.len(), peers })
    }

    /// Take every edit the peer has that this library doesn't.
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
                return Err(Error::Sync("that peer is this library, or an identical copy of it".into()));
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
        // Each page's write hands back the vector it left, so the log is read once for it.
        let mut have = self.vector().await?;
        for _ in 0..MAX_PAGES {
            match peer.pull(&have, page).await? {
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
                    have = self.receive_snapshot(peer, snapshot, &mut report).await?;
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

    /// Apply a page of the peer's edits. Returns the version vector it leaves.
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
                wanted.entry(image).or_insert(extension);
            }
        }
        let staged = self.fetch_files(peer, wanted).await?;

        let mut tx = self.store().begin_write().await?;
        let promoted = self.promote_all(staged, report).await?;
        let applied = self.apply_ops(&mut tx, ops, report).await;
        self.settle(tx, applied, promoted).await
    }

    /// Commit what `applied` did in `tx`, then collect the files it dropped and the
    /// `promoted` ones nothing references any more. If it failed, roll it back and
    /// collect the promoted files, which no row will claim now.
    async fn settle<T>(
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
        let mut loaded = load(tx).await?;
        let mut projected = Projected::default();
        for op in ops {
            loaded.clock.observe(&op.stamp);
            let (body, stamp) = (op.body.clone(), op.stamp);
            match loaded.log.receive(op).map_err(sync_error)? {
                Received::Duplicate => {}
                Received::New => match body.parse() {
                    Some(edit) => {
                        let p = record::apply(tx, self.layout(), &edit, stamp).await?;
                        projected.dropped.extend(p.dropped);
                        report.applied += 1;
                    }
                    None => report.skipped += 1,
                },
            }
        }
        let vector = loaded.log.vector();
        loaded.save(tx).await?;
        Ok((projected.dropped, vector))
    }

    /// Merge the peer's snapshot. Returns the version vector it leaves.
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
            .filter_map(|(hash, doc)| Some((hash.clone(), doc.view()?.fixed.extension.clone())))
            .collect();
        let staged = self.fetch_files(peer, wanted).await?;

        let mut tx = self.store().begin_write().await?;
        let mut loaded = load(&mut tx).await?;
        // A run the snapshot replaces may have held a fork. Its origin's values newer
        // than the snapshot's head of it have no edit behind them any more: queue them,
        // to be re-sent after the pull. A peer's view showing a value doesn't count, as
        // the peer may be waiting to re-send it too.
        for origin in loaded.log.adopt_snapshot(&snapshot.vector).map_err(sync_error)? {
            let head = snapshot.vector.head(origin);
            tx.queue_values_of(origin, |stamp| head.is_none_or(|h| stamp > h.stamp)).await?;
        }
        for stamp in snapshot.docs.iter().flat_map(|(_, doc)| doc.stamps()) {
            loaded.clock.observe(&stamp);
        }
        let promoted = self.promote_all(staged, report).await?;
        let mut dropped = Vec::new();
        for (hash, theirs) in &snapshot.docs {
            let mut doc = tx.doc(hash).await?.unwrap_or_default();
            if doc.merge_from(theirs) {
                tx.put_doc(hash, &doc).await?;
                dropped.extend(record::project(&mut tx, self.layout(), hash, &doc).await?.dropped);
                report.applied += 1;
            }
        }
        let vector = loaded.log.vector();
        loaded.save(&mut tx).await?;
        tx.commit().await?;
        self.tidy(dropped, promoted).await;
        Ok(vector)
    }

    async fn fetch_waiting(&self, peer: &impl Peer, report: &mut PullReport) -> Result<()> {
        let waiting = self.store().begin_read().await?.waiting_for_files().await?;
        let mut found = Vec::new();
        for (hash, doc) in waiting {
            let Some(extension) = doc.fixed.as_ref().map(|f| f.extension.clone()) else { continue };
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
        self.settle(tx, projected, promoted).await
    }

    /// The peer's ops of `origin` from just past `base`, or `None` if they can't be
    /// compared with this library's: the peer trimmed them, or holds a different op
    /// at `base`.
    async fn fetch_run(
        &self,
        peer: &impl Peer,
        origin: ReplicaId,
        theirs: &VersionVector,
        base: Option<Head>,
    ) -> Result<Option<Vec<Op<RawEdit>>>> {
        let Some(base) = base else { return self.fetch_run_after(peer, origin, theirs, None).await };
        match self.fetch_run_after(peer, origin, theirs, Some(base)).await {
            Ok(run) => return Ok(run),
            // The peer refuses a base it holds differently. Ask from the start instead,
            // and use its ops only if they show the same op at the base.
            Err(Error::Sync(_)) => {}
            Err(e) => return Err(e),
        }
        // An honest peer either answers that with a snapshot, or its run from the start
        // reaches our base. Holding the same op there, its run lines up with ours;
        // holding another, the whole run differs.
        let Some(run) = self.fetch_run_after(peer, origin, theirs, None).await? else { return Ok(None) };
        match run.iter().find(|op| op.seq == base.seq) {
            Some(op) if op.head().same_op(&base) => Ok(Some(run)),
            Some(_) => Ok(None),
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
    ) -> Result<Option<Vec<Op<RawEdit>>>> {
        // Claim to hold everything the peer has except `origin`, so its pages carry
        // only the ops to compare against.
        let mut have: BTreeMap<ReplicaId, Head> = theirs.iter().collect();
        match base {
            Some(base) => have.insert(origin, base),
            None => have.remove(&origin),
        };
        let mut run = Vec::new();
        for _ in 0..MAX_PAGES {
            let vector: VersionVector = have.iter().map(|(origin, head)| (*origin, *head)).collect();
            match peer.pull(&vector, self.limits().pull_page.clamp(1, MAX_PAGE)).await? {
                PullReply::Ops { ops, complete } => {
                    let before = run.len();
                    for op in ops.into_iter().filter(|op| op.origin == origin) {
                        if run.last().is_none_or(|last: &Op<RawEdit>| op.seq > last.seq) {
                            run.push(op);
                        }
                    }
                    if let Some(last) = run.last() {
                        have.insert(origin, last.head());
                    }
                    if complete {
                        return Ok(Some(run));
                    }
                    if run.len() == before {
                        return Err(Error::Sync(format!(
                            "the peer keeps saying it has more of device {origin}'s edits but sends nothing new"
                        )));
                    }
                }
                PullReply::Snapshot(_) => return Ok(None),
            }
        }
        Err(Error::Sync(format!("the peer was still sending edits after {MAX_PAGES} pages")))
    }

    /// Cut this library's history of `origin` back to where it agrees with the peer's,
    /// and queue the values only the cut history can have written, to be re-sent after
    /// the pull. Returns whether anything was cut.
    async fn cut_fork(&self, peer: &impl Peer, origin: ReplicaId, theirs: &VersionVector) -> Result<bool> {
        let (base, floor) = {
            let mut tx = self.store().begin_read().await?;
            let loaded = load(&mut tx).await?;
            (loaded.stored.base(origin), loaded.log.floor(origin))
        };
        // A peer whose head is below this library's floor can't show where the two
        // part, so the whole run goes and the peer's history follows from scratch.
        let below_floor = theirs.head(origin).is_some_and(|head| head.seq + 1 < floor);
        let their_run = if below_floor { None } else { self.fetch_run(peer, origin, theirs, base).await? };

        let mut tx = self.store().begin_write().await?;
        let mut loaded = load(&mut tx).await?;
        let before = loaded.log.vector().head(origin);
        loaded.log.cut_fork(origin, their_run.as_deref()).map_err(|e| {
            Error::Sync(format!("the peer sent a broken history of device {origin}, so nothing was changed: {e}"))
        })?;
        let after = loaded.log.vector().head(origin);
        let cut = before != after;
        if cut {
            // Everything up to the head both still share was written before the fork.
            // Any later value of this origin may be the fork's alone; the pull and the
            // peer's snapshot clear the ones the peer holds too.
            tx.queue_values_of(origin, |stamp| after.is_none_or(|head| stamp > head.stamp)).await?;
        }
        // A concurrent recovery may have taken the new ID already; then this one
        // finds nothing left to cut and doesn't take another.
        let reborn = origin == loaded.replica.me;
        if reborn {
            let new = ReplicaId::random();
            loaded.log.rebirth(new);
            loaded.clock.rename(new);
        }
        loaded.save(&mut tx).await?;
        tx.commit().await?;
        Ok(cut)
    }

    /// Cut every origin the peer holds differently, other than this library's own.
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

    /// Re-send, as this library's edits, the queued values a cut fork wrote that still
    /// show. Runs after every pull, so a repair cut short finishes on the next one.
    async fn reassert(&self) -> Result<usize> {
        // Nearly every pull queues nothing: look first, without the write lock or the log.
        if self.store().begin_read().await?.queued_reassert().await?.is_empty() {
            return Ok(0);
        }
        let mut tx = self.store().begin_write().await?;
        let queued = tx.take_reassert().await?;
        if queued.is_empty() {
            return Ok(0);
        }
        let loaded = load(&mut tx).await?;
        let held: BTreeSet<Stamp> = loaded.stored.stamps().collect();
        let mut sent = 0;
        let mut dropped = Vec::new();
        for (image, stamps) in queued {
            let stamps: BTreeSet<Stamp> = stamps.difference(&held).copied().collect();
            let Some(doc) = tx.doc(&image).await? else { continue };
            for edit in doc.reassert(&image, &stamps) {
                dropped.extend(record::record_local(&mut tx, self.layout(), edit).await?.dropped);
                sent += 1;
            }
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
        let mut staged = Vec::new();
        for (hash, extension) in wanted {
            if self.needs_file(&hash, &extension).await?
                && let Some(file) = self.fetch_file(peer, &hash).await?
            {
                staged.push((file, extension));
            }
        }
        Ok(staged)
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

    async fn pull(&self, have: &VersionVector, limit: usize) -> Result<PullReply> {
        self.sync_pull(have, Some(limit)).await
    }

    async fn file(&self, hash: &ImageHash) -> Result<Option<crate::source::Source>> {
        match self.image(hash).await {
            Ok(image) => {
                let path = self.path_of(&image);
                if !tokio::fs::try_exists(&path).await.unwrap_or(false) {
                    return Ok(None);
                }
                Ok(Some(crate::source::Source::path(path).await?))
            }
            Err(Error::NotFound(_)) => Ok(None),
            Err(e) => Err(e),
        }
    }
}
