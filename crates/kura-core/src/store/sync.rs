use std::collections::{BTreeMap, BTreeSet};

use scuttle_sync::{Head, LogParts, Op, ReplicaId, RunParts, Stamp, VersionVector};

use super::Tx;
use crate::{
    error::{Result, ResultExt, internal},
    model::ImageHash,
    sync::{CaptionValue, ImageDoc, RawEdit},
};

const PEER_WINDOW: &str = "-30 days";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ReplicaRow {
    pub(crate) me: ReplicaId,
    pub(crate) clock: Stamp,
    pub(crate) restored: bool,
}

#[derive(Debug)]
pub(crate) struct LoadedLogIndex {
    ops: BTreeMap<(ReplicaId, u64), Stamp>,
    bases: BTreeMap<ReplicaId, Head>,
}

impl LoadedLogIndex {
    pub(crate) fn of(parts: &LogParts<RawEdit>) -> Self {
        let ops = parts.runs.iter().flat_map(|r| r.ops.iter().map(|op| ((op.origin, op.seq), op.stamp))).collect();
        let bases = parts.runs.iter().filter_map(|r| Some((r.origin, r.base?))).collect();
        Self { ops, bases }
    }

    pub(crate) fn base(&self, origin: ReplicaId) -> Option<Head> {
        self.bases.get(&origin).copied()
    }
}

fn parse<T: std::str::FromStr<Err = scuttle_sync::ParseError>>(s: &str) -> Result<T> {
    s.parse().map_err(|e: scuttle_sync::ParseError| internal("reading sync data", e.to_string()))
}

fn decode_doc(json: &str) -> Result<ImageDoc> {
    let mut doc: ImageDoc = serde_json::from_str(json).internal("decoding image doc")?;
    doc.normalize();
    Ok(doc)
}

fn doc_row(hash: String, json: &str) -> Result<(ImageHash, ImageDoc)> {
    Ok((ImageHash::from_row(hash), decode_doc(json)?))
}

fn op_row(origin: ReplicaId, seq: i64, stamp: &str, prev: &str, body: String) -> Result<Op<RawEdit>> {
    Ok(Op { origin, seq: self::seq(seq), stamp: parse(stamp)?, prev: parse(prev)?, body: RawEdit::from_stored(body)? })
}

fn seq(n: i64) -> u64 {
    n.unsigned_abs()
}

fn int(n: u64) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

impl Tx {
    pub(crate) async fn replica(&mut self) -> Result<Option<ReplicaRow>> {
        let row =
            sqlx::query!(r#"SELECT id AS "id!", clock AS "clock!", restored AS "restored!: bool" FROM sync_replica"#)
                .fetch_optional(&mut *self.tx)
                .await
                .internal("loading replica")?;
        row.map(|r| Ok(ReplicaRow { me: parse(&r.id)?, clock: parse(&r.clock)?, restored: r.restored })).transpose()
    }

    pub(crate) async fn put_replica(&mut self, row: ReplicaRow) -> Result<()> {
        let (id, clock) = (row.me.to_string(), row.clock.to_string());
        sqlx::query!(
            "INSERT INTO sync_replica (only, id, clock, restored) VALUES (1, ?, ?, ?)
             ON CONFLICT(only) DO UPDATE SET id = excluded.id, clock = excluded.clock, restored = excluded.restored",
            id,
            clock,
            row.restored
        )
        .execute(&mut *self.tx)
        .await
        .internal("saving replica")?;
        Ok(())
    }

    pub(crate) async fn head_of(&mut self, origin: ReplicaId) -> Result<Option<Head>> {
        let key = origin.to_string();
        let op = sqlx::query!(
            r#"SELECT seq AS "seq!: i64", stamp AS "stamp!", prev AS "prev!", body AS "body!"
               FROM sync_ops WHERE origin = ? ORDER BY seq DESC LIMIT 1"#,
            key
        )
        .fetch_optional(&mut *self.tx)
        .await
        .internal("loading log head")?;
        if let Some(o) = op {
            return Ok(Some(op_row(origin, o.seq, &o.stamp, &o.prev, o.body)?.head()));
        }
        self.base_of(origin).await
    }

    async fn base_of(&mut self, origin: ReplicaId) -> Result<Option<Head>> {
        let key = origin.to_string();
        let base = sqlx::query!(
            r#"SELECT base_seq AS "seq!: i64", base_stamp AS "stamp!", base_content AS "content!"
               FROM sync_runs WHERE origin = ?"#,
            key
        )
        .fetch_optional(&mut *self.tx)
        .await
        .internal("loading log head")?;
        base.map(|b| Ok(Head { seq: seq(b.seq), stamp: parse(&b.stamp)?, content: parse(&b.content)? })).transpose()
    }

    pub(crate) async fn vector(&mut self) -> Result<VersionVector> {
        let origins = sqlx::query_scalar!(r#"SELECT origin AS "origin!" FROM sync_origins"#)
            .fetch_all(&mut *self.tx)
            .await
            .internal("loading origins")?;
        let mut heads = Vec::with_capacity(origins.len());
        for origin in origins {
            let origin: ReplicaId = parse(&origin)?;
            if let Some(head) = self.head_of(origin).await? {
                heads.push((origin, head));
            }
        }
        Ok(heads.into_iter().collect())
    }

    pub(crate) async fn ops_held(&mut self) -> Result<usize> {
        let held = sqlx::query_scalar!(r#"SELECT COUNT(*) AS "held!: i64" FROM sync_ops"#)
            .fetch_one(&mut *self.tx)
            .await
            .internal("counting ops")?;
        Ok(usize::try_from(held).unwrap_or(usize::MAX))
    }

    async fn ops_between(&mut self, origin: ReplicaId, from: u64, to: u64) -> Result<Vec<Op<RawEdit>>> {
        let (key, from, to) = (origin.to_string(), int(from), int(to));
        let rows = sqlx::query!(
            r#"SELECT seq AS "seq!: i64", stamp AS "stamp!", prev AS "prev!", body AS "body!"
               FROM sync_ops WHERE origin = ? AND seq BETWEEN ? AND ? ORDER BY seq"#,
            key,
            from,
            to
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("loading ops")?;
        rows.into_iter().map(|o| op_row(origin, o.seq, &o.stamp, &o.prev, o.body)).collect()
    }

    pub(crate) async fn load_log_around(
        &mut self,
        replica: ReplicaRow,
        page: &[Op<RawEdit>],
    ) -> Result<LogParts<RawEdit>> {
        let mut spans: BTreeMap<ReplicaId, (u64, u64)> = BTreeMap::new();
        for op in page {
            let span = spans.entry(op.origin).or_insert((op.seq, op.seq));
            *span = (span.0.min(op.seq), span.1.max(op.seq));
        }
        let mut runs = Vec::with_capacity(spans.len());
        for (origin, (lowest, highest)) in spans {
            if let Some(head) = self.head_of(origin).await? {
                runs.push(self.run_around(origin, head, lowest, highest).await?);
            }
        }
        Ok(LogParts { me: replica.me, restored: replica.restored, runs })
    }

    async fn run_around(
        &mut self,
        origin: ReplicaId,
        head: Head,
        lowest: u64,
        highest: u64,
    ) -> Result<RunParts<RawEdit>> {
        if lowest > head.seq {
            return Ok(RunParts { origin, base: Some(head), ops: Vec::new() });
        }
        let base = self.base_of(origin).await?;
        let floor = base.map_or(1, |b| b.seq + 1);
        let from = lowest.saturating_sub(1).max(floor);
        let mut ops = self.ops_between(origin, from, highest.min(head.seq)).await?;
        if from == floor {
            return Ok(RunParts { origin, base, ops });
        }
        if ops.is_empty() {
            return Err(internal("loading log", format!("op {from} from {origin} is missing")));
        }
        let before = ops.remove(0);
        Ok(RunParts { origin, base: Some(before.head()), ops })
    }

    pub(crate) async fn insert_op(&mut self, op: &Op<RawEdit>) -> Result<()> {
        let (origin, seq, stamp, body) = (op.origin.to_string(), int(op.seq), op.stamp.to_string(), op.body.get());
        let prev = op.prev.to_string();
        sqlx::query!(
            "INSERT INTO sync_ops (origin, seq, stamp, prev, body) VALUES (?, ?, ?, ?, ?)",
            origin,
            seq,
            stamp,
            prev,
            body
        )
        .execute(&mut *self.tx)
        .await
        .internal("storing op")?;
        self.note_origin(op.origin).await
    }

    async fn note_origin(&mut self, origin: ReplicaId) -> Result<()> {
        let origin = origin.to_string();
        sqlx::query!("INSERT OR IGNORE INTO sync_origins (origin) VALUES (?)", origin)
            .execute(&mut *self.tx)
            .await
            .internal("noting origin")?;
        Ok(())
    }

    pub(crate) async fn load_log(&mut self, replica: ReplicaRow) -> Result<LogParts<RawEdit>> {
        self.log_loads.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let bases = sqlx::query!(
            r#"SELECT origin AS "origin!", base_seq AS "base_seq!: i64", base_stamp AS "base_stamp!",
                      base_content AS "base_content!" FROM sync_runs"#
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("loading log")?;
        let ops = sqlx::query!(
            r#"SELECT origin AS "origin!", seq AS "seq!: i64", stamp AS "stamp!", prev AS "prev!", body AS "body!"
               FROM sync_ops ORDER BY origin, seq"#
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("loading log")?;

        let mut runs: BTreeMap<ReplicaId, RunParts<RawEdit>> = BTreeMap::new();
        for b in bases {
            let origin: ReplicaId = parse(&b.origin)?;
            let base = Head { seq: seq(b.base_seq), stamp: parse(&b.base_stamp)?, content: parse(&b.base_content)? };
            runs.insert(origin, RunParts { origin, base: Some(base), ops: Vec::new() });
        }
        for o in ops {
            let origin: ReplicaId = parse(&o.origin)?;
            let op = op_row(origin, o.seq, &o.stamp, &o.prev, o.body)?;
            runs.entry(origin).or_insert_with(|| RunParts { origin, base: None, ops: Vec::new() }).ops.push(op);
        }
        Ok(LogParts { me: replica.me, restored: replica.restored, runs: runs.into_values().collect() })
    }

    pub(crate) async fn save_log(&mut self, before: &LoadedLogIndex, after: &LogParts<RawEdit>) -> Result<()> {
        let new: BTreeSet<(ReplicaId, u64)> =
            after.runs.iter().flat_map(|r| r.ops.iter().map(|op| (op.origin, op.seq))).collect();
        for (origin, seq) in before.ops.keys().filter(|key| !new.contains(key)) {
            let (origin, seq) = (origin.to_string(), int(*seq));
            sqlx::query!("DELETE FROM sync_ops WHERE origin = ? AND seq = ?", origin, seq)
                .execute(&mut *self.tx)
                .await
                .internal("dropping op")?;
        }
        for run in &after.runs {
            for op in run.ops.iter().filter(|op| !before.ops.contains_key(&(op.origin, op.seq))) {
                self.insert_op(op).await?;
            }
        }

        let new_bases: BTreeMap<ReplicaId, Head> =
            after.runs.iter().filter_map(|r| Some((r.origin, r.base?))).collect();
        for origin in before.bases.keys().filter(|origin| !new_bases.contains_key(origin)) {
            let origin = origin.to_string();
            sqlx::query!("DELETE FROM sync_runs WHERE origin = ?", origin)
                .execute(&mut *self.tx)
                .await
                .internal("dropping log floor")?;
        }
        for (origin, base) in new_bases {
            if before.bases.get(&origin) == Some(&base) {
                continue;
            }
            self.note_origin(origin).await?;
            let (origin, base_seq, base_stamp) = (origin.to_string(), int(base.seq), base.stamp.to_string());
            let content = base.content.to_string();
            sqlx::query!(
                "INSERT INTO sync_runs (origin, base_seq, base_stamp, base_content) VALUES (?, ?, ?, ?)
                 ON CONFLICT(origin) DO UPDATE SET base_seq = excluded.base_seq, base_stamp = excluded.base_stamp,
                                                   base_content = excluded.base_content",
                origin,
                base_seq,
                base_stamp,
                content
            )
            .execute(&mut *self.tx)
            .await
            .internal("saving log floor")?;
        }
        Ok(())
    }

    pub(crate) async fn doc(&mut self, hash: &ImageHash) -> Result<Option<ImageDoc>> {
        let hash = hash.as_str();
        let doc = sqlx::query_scalar!(r#"SELECT doc AS "doc!" FROM sync_docs WHERE image_hash = ?"#, hash)
            .fetch_optional(&mut *self.tx)
            .await
            .internal("loading image doc")?;
        doc.as_deref().map(decode_doc).transpose()
    }

    pub(crate) async fn put_doc(&mut self, hash: &ImageHash, doc: &ImageDoc) -> Result<()> {
        let (hash, doc) = (hash.as_str(), serde_json::to_string(doc).internal("encoding image doc")?);
        sqlx::query!(
            "INSERT INTO sync_docs (image_hash, doc) VALUES (?, ?)
             ON CONFLICT(image_hash) DO UPDATE SET doc = excluded.doc",
            hash,
            doc
        )
        .execute(&mut *self.tx)
        .await
        .internal("saving image doc")?;
        Ok(())
    }

    pub(crate) async fn all_docs(&mut self) -> Result<Vec<(ImageHash, ImageDoc)>> {
        let rows = sqlx::query!(r#"SELECT image_hash AS "hash!", doc AS "doc!" FROM sync_docs ORDER BY image_hash"#)
            .fetch_all(&mut *self.tx)
            .await
            .internal("loading image docs")?;
        rows.into_iter().map(|r| doc_row(r.hash, &r.doc)).collect()
    }

    pub(crate) async fn docs_after(
        &mut self,
        after: Option<&ImageHash>,
        limit: usize,
    ) -> Result<Vec<(ImageHash, ImageDoc)>> {
        let (after, limit) = (after.map_or("", ImageHash::as_str), int(limit as u64));
        let rows = sqlx::query!(
            r#"SELECT image_hash AS "hash!", doc AS "doc!" FROM sync_docs
               WHERE image_hash > ? ORDER BY image_hash LIMIT ?"#,
            after,
            limit
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("loading image docs")?;
        rows.into_iter().map(|r| doc_row(r.hash, &r.doc)).collect()
    }

    pub(crate) async fn docs_wanting(&mut self, name: &str) -> Result<Vec<(ImageHash, ImageDoc)>> {
        let rows = sqlx::query!(
            r#"SELECT image_hash AS "hash!", doc AS "doc!" FROM sync_docs
               WHERE json_extract(doc, '$.name.value') = ? COLLATE NOCASE"#,
            name
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("finding images by name")?;
        rows.into_iter().map(|r| doc_row(r.hash, &r.doc)).collect()
    }

    pub(crate) async fn name_claimed(&mut self, name: &str, except: &ImageHash) -> Result<bool> {
        let except = except.as_str();
        let claimed = sqlx::query_scalar!(
            r#"SELECT EXISTS(SELECT 1 FROM sync_docs d JOIN images i ON i.hash = d.image_hash
               WHERE json_extract(d.doc, '$.name.value') = ? COLLATE NOCASE AND d.image_hash != ?) AS "claimed!: bool""#,
            name,
            except
        )
        .fetch_one(&mut *self.tx)
        .await
        .internal("checking a name")?;
        Ok(claimed)
    }

    pub(crate) async fn park_name(&mut self, hash: &ImageHash) -> Result<()> {
        let hash = hash.as_str();
        sqlx::query!("UPDATE images SET name = char(1) || hash WHERE hash = ?", hash)
            .execute(&mut *self.tx)
            .await
            .internal("moving a name aside")?;
        Ok(())
    }

    pub(crate) async fn set_created_at(&mut self, hash: &ImageHash, at: jiff::Timestamp) -> Result<()> {
        let (hash, at) = (hash.as_str(), at.strftime("%Y-%m-%d %H:%M:%S").to_string());
        sqlx::query!("UPDATE images SET created_at = ? WHERE hash = ?", at, hash)
            .execute(&mut *self.tx)
            .await
            .internal("saving created_at")?;
        Ok(())
    }

    pub(crate) async fn waiting_for_files(&mut self) -> Result<Vec<(ImageHash, ImageDoc)>> {
        let rows = sqlx::query!(
            r#"SELECT image_hash AS "hash!", doc AS "doc!" FROM sync_docs
               WHERE image_hash NOT IN (SELECT hash FROM images)"#
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("finding missing files")?;
        let docs = rows.into_iter().map(|r| doc_row(r.hash, &r.doc));
        docs.filter(|row| row.as_ref().map_or(true, |(_, doc)| doc.holds_file())).collect()
    }

    pub(crate) async fn caption_rows(
        &mut self,
        hash: &ImageHash,
    ) -> Result<(Option<CaptionValue>, Option<CaptionValue>)> {
        let hash = hash.as_str();
        let rows = sqlx::query!(
            r#"SELECT source AS "source!", text AS "text!", engine FROM captions WHERE image_hash = ?"#,
            hash
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("loading captions")?;
        let (mut ocr, mut manual) = (None, None);
        for r in rows {
            let value = Some(CaptionValue { text: r.text, engine: r.engine });
            match r.source.as_str() {
                "ocr" => ocr = value,
                _ => manual = value,
            }
        }
        Ok((ocr, manual))
    }

    pub(crate) async fn put_peer(&mut self, replica: ReplicaId, vector: &VersionVector) -> Result<()> {
        let (replica, vector) = (replica.to_string(), serde_json::to_string(vector).internal("encoding vector")?);
        sqlx::query!(
            "INSERT INTO sync_peers (replica, vector) VALUES (?, ?)
             ON CONFLICT(replica) DO UPDATE SET vector = excluded.vector, last_seen = datetime('now')",
            replica,
            vector
        )
        .execute(&mut *self.tx)
        .await
        .internal("saving peer")?;
        Ok(())
    }

    pub(crate) async fn queue_values_after(&mut self, origin: ReplicaId, head: Option<Head>) -> Result<()> {
        for (image, doc) in self.all_docs().await? {
            for stamp in doc.stamps().filter(|s| s.replica() == origin && head.is_none_or(|h| *s > h.stamp)) {
                self.queue_reassert(&image, stamp).await?;
            }
        }
        Ok(())
    }

    pub(crate) async fn queue_reassert(&mut self, image: &ImageHash, stamp: Stamp) -> Result<()> {
        let (image, stamp) = (image.as_str(), stamp.to_string());
        sqlx::query!("INSERT OR IGNORE INTO sync_reassert (image_hash, stamp) VALUES (?, ?)", image, stamp)
            .execute(&mut *self.tx)
            .await
            .internal("queueing an edit to re-send")?;
        Ok(())
    }

    pub(crate) async fn queued_reassert(&mut self) -> Result<BTreeMap<ImageHash, BTreeSet<Stamp>>> {
        let rows = sqlx::query!(r#"SELECT image_hash AS "image!", stamp AS "stamp!" FROM sync_reassert"#)
            .fetch_all(&mut *self.tx)
            .await
            .internal("loading edits to re-send")?;
        let mut out: BTreeMap<ImageHash, BTreeSet<Stamp>> = BTreeMap::new();
        for row in rows {
            let image = ImageHash::from_row(row.image);
            out.entry(image).or_default().insert(parse(&row.stamp)?);
        }
        Ok(out)
    }

    pub(crate) async fn take_reassert(&mut self) -> Result<BTreeMap<ImageHash, BTreeSet<Stamp>>> {
        let out = self.queued_reassert().await?;
        sqlx::query!("DELETE FROM sync_reassert").execute(&mut *self.tx).await.internal("clearing edits to re-send")?;
        Ok(out)
    }

    pub(crate) async fn peer_vectors(&mut self) -> Result<Vec<VersionVector>> {
        let rows = sqlx::query_scalar!(
            r#"SELECT vector AS "vector!" FROM sync_peers WHERE last_seen > datetime('now', ?)"#,
            PEER_WINDOW
        )
        .fetch_all(&mut *self.tx)
        .await
        .internal("loading peers")?;
        rows.iter().map(|v| serde_json::from_str(v).internal("decoding vector")).collect()
    }
}
