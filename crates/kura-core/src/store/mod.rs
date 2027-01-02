pub(crate) mod files;
pub(crate) mod sync;
pub(crate) mod upgrade;

use std::{
    path::Path,
    sync::{Arc, Mutex, PoisonError, atomic::AtomicUsize},
};

use jiff::{Timestamp, civil::DateTime, tz::TimeZone};
use scuttle_sync::ReplicaId;
use sqlx::{
    Sqlite, SqliteExecutor, SqlitePool, Transaction,
    sqlite::{SqliteConnectOptions, SqliteJournalMode},
};

use crate::{
    caption::{CaptionSource, Engine, Outcome, Reading},
    changes::{Change, ChangeKind, ChangeSeq, Notifier},
    error::{Error, Result, ResultExt, internal},
    model::{Image, ImageHash, ImageName, ImageRef, Tag, TagCount},
    sync::Marks,
};

#[derive(Clone)]
pub(crate) struct Store {
    pool: SqlitePool,
    notifier: Notifier,
    path: std::path::PathBuf,
    marks: Marks,
    log_loads: Arc<AtomicUsize>,
}

pub(crate) struct ChangeBatch {
    pub(crate) changes: Vec<Change>,
    pub(crate) through: u64,
}

fn note_skipped_kind(kind: &str) {
    static SEEN: Mutex<Vec<String>> = Mutex::new(Vec::new());
    let mut seen = SEEN.lock().unwrap_or_else(PoisonError::into_inner);
    if !seen.iter().any(|k| k == kind) {
        crate::warn(format!("skipping change kind '{kind}' written by a newer version"));
        seen.push(kind.to_owned());
    }
}

#[derive(Default, Clone, Copy)]
pub(crate) struct Query<'a> {
    pub(crate) hash: Option<&'a str>,
    pub(crate) name: Option<&'a str>,
    pub(crate) tag: Option<&'a str>,
}

impl<'a> Query<'a> {
    pub(crate) fn by_hash(hash: &'a ImageHash) -> Self {
        Self { hash: Some(hash.as_str()), ..Self::default() }
    }

    pub(crate) fn by_ref(r: &'a ImageRef) -> Self {
        match r {
            ImageRef::Hash(h) => Self::by_hash(h),
            ImageRef::Name(n) => Self { name: Some(n.as_str()), ..Self::default() },
        }
    }
}

struct ImageRow {
    hash: String,
    name: String,
    extension: String,
    created_at: String,
    tags: String,
    caption_source: Option<String>,
    caption_engine: Option<String>,
    caption_text: Option<String>,
}

impl ImageRow {
    fn into_image(self) -> Result<Image> {
        let tags: Vec<String> = serde_json::from_str(&self.tags).internal("decoding tags")?;
        let source = self
            .caption_source
            .as_deref()
            .map(str::parse::<CaptionSource>)
            .transpose()
            .map_err(|e| internal("decoding caption", e.to_string()))?;
        let reading = match (source, self.caption_text, self.caption_engine) {
            (None, ..) => None,
            (Some(CaptionSource::Ocr), Some(text), Some(engine)) => {
                Some(Reading::Ocr { engine: Engine::from_row(engine), outcome: Outcome::from_row(text) })
            }
            (Some(CaptionSource::Manual), Some(text), None) => {
                Some(Reading::Manual { outcome: Outcome::from_row(text) })
            }
            (Some(source), ..) => {
                return Err(internal("decoding caption", format!("malformed '{source}' caption row")));
            }
        };
        Ok(Image {
            hash: ImageHash::from_row(self.hash),
            name: ImageName::from_row(self.name),
            extension: self.extension,
            created_at: parse_sqlite_time(&self.created_at)?,
            tags: tags.into_iter().map(Tag::from_row).collect(),
            reading,
        })
    }
}

fn parse_sqlite_time(s: &str) -> Result<Timestamp> {
    let civil = DateTime::strptime("%Y-%m-%d %H:%M:%S", s).internal("parsing timestamp")?;
    Ok(civil.to_zoned(TimeZone::UTC).internal("parsing timestamp")?.timestamp())
}

async fn select_images(executor: impl SqliteExecutor<'_>, q: Query<'_>) -> Result<Vec<Image>> {
    sqlx::query_as!(
        ImageRow,
        r#"SELECT i.hash AS "hash!", i.name AS "name!", i.extension AS "extension!",
                  i.created_at AS "created_at!",
                  (SELECT json_group_array(tag)
                   FROM (SELECT tag FROM tags WHERE image_hash = i.hash ORDER BY tag)) AS "tags!: String",
                  COALESCE(m.source, o.source) AS "caption_source?", COALESCE(m.engine, o.engine) AS "caption_engine?",
                  COALESCE(m.text, o.text) AS "caption_text?"
           FROM images i
           LEFT JOIN captions m ON m.image_hash = i.hash AND m.source = 'manual'
           LEFT JOIN captions o ON o.image_hash = i.hash AND o.source = 'ocr' AND m.image_hash IS NULL
           WHERE (?1 IS NULL OR i.hash = ?1)
             AND (?2 IS NULL OR i.name = ?2 COLLATE NOCASE)
             AND (?3 IS NULL OR EXISTS (SELECT 1 FROM tags t WHERE t.image_hash = i.hash AND t.tag = ?3))
           ORDER BY i.created_at DESC, i.id DESC"#,
        q.hash,
        q.name,
        q.tag
    )
    .fetch_all(executor)
    .await
    .internal("loading images")?
    .into_iter()
    .map(ImageRow::into_image)
    .collect()
}

fn with_suffix(path: &Path, suffix: impl AsRef<std::ffi::OsStr>) -> std::path::PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(suffix);
    name.into()
}

fn is_unique_violation(err: &sqlx::Error) -> bool {
    err.as_database_error().is_some_and(|e| e.is_unique_violation())
}

impl Store {
    pub(crate) async fn open(db_path: &Path, marks: Marks) -> Result<Self> {
        let options = SqliteConnectOptions::new()
            .filename(db_path)
            .create_if_missing(true)
            .journal_mode(SqliteJournalMode::Wal)
            .foreign_keys(true)
            .busy_timeout(std::time::Duration::from_secs(10));
        let pool = SqlitePool::connect_with(options).await.internal("opening database")?;
        Ok(Self { pool, notifier: Notifier::new(), path: db_path.to_path_buf(), marks, log_loads: Arc::default() })
    }

    pub(crate) async fn backup_once(&self, suffix: &str, layout: &files::Layout) -> Result<()> {
        let target = with_suffix(&self.path, format!(".{suffix}"));
        if target.exists() {
            return Ok(());
        }
        layout.link_images_into(&with_suffix(&target, ".pictures")).await?;
        self.finish_backup_with_database_copy(&target).await
    }

    async fn finish_backup_with_database_copy(&self, target: &Path) -> Result<()> {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let partial = with_suffix(target, format!(".{}-{n}.partial", std::process::id()));
        let text = partial.to_str().ok_or_else(|| internal("backing up", "the database path isn't UTF-8"))?.to_owned();
        let made =
            sqlx::query("VACUUM INTO ?").bind(text).execute(&self.pool).await.internal("backing up the database");
        let linked = made.and_then(|_| match std::fs::hard_link(&partial, target) {
            Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => Err(internal("backing up the database", e)),
            _ => Ok(()),
        });
        let _ = std::fs::remove_file(&partial);
        linked
    }

    #[cfg(test)]
    pub(crate) fn log_loads(&self) -> usize {
        self.log_loads.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub(crate) fn pool(&self) -> &SqlitePool {
        &self.pool
    }

    pub(crate) fn notifier(&self) -> &Notifier {
        &self.notifier
    }

    pub(crate) async fn images(&self, q: Query<'_>) -> Result<Vec<Image>> {
        select_images(&self.pool, q).await
    }

    pub(crate) async fn tag_counts(&self) -> Result<Vec<TagCount>> {
        let rows =
            sqlx::query!(r#"SELECT tag AS "tag!", COUNT(*) AS "count!: i64" FROM tags GROUP BY tag ORDER BY tag"#)
                .fetch_all(&self.pool)
                .await
                .internal("loading tags")?;
        Ok(rows.into_iter().map(|r| TagCount { tag: Tag::from_row(r.tag), count: r.count.unsigned_abs() }).collect())
    }

    /// A deferred transaction for reads that must agree with each other. In WAL mode
    /// it reads one snapshot and never blocks writers.
    pub(crate) async fn begin_read(&self) -> Result<Tx> {
        let tx = self.pool.begin_with("BEGIN DEFERRED").await.internal("starting read")?;
        Ok(self.wrap(tx))
    }

    /// `BEGIN IMMEDIATE` takes SQLite's write lock up front, so writes from every
    /// process serialize here and checks inside the transaction can't be raced.
    pub(crate) async fn begin_write(&self) -> Result<Tx> {
        let tx = self.pool.begin_with("BEGIN IMMEDIATE").await.internal("starting write")?;
        Ok(self.wrap(tx))
    }

    fn wrap(&self, tx: Transaction<'static, Sqlite>) -> Tx {
        Tx {
            tx,
            notifier: self.notifier.clone(),
            marks: self.marks.clone(),
            mark_on_commit: None,
            log_loads: self.log_loads.clone(),
        }
    }

    pub(crate) async fn changes_after(&self, after: u64, limit: i64) -> Result<ChangeBatch> {
        let after_i = i64::try_from(after).unwrap_or(i64::MAX);
        let rows = sqlx::query!(
            r#"SELECT seq AS "seq!: i64", kind AS "kind!", image_hash AS "image_hash!", detail,
                      created_at AS "created_at!"
               FROM changes WHERE seq > ? ORDER BY seq LIMIT ?"#,
            after_i,
            limit
        )
        .fetch_all(&self.pool)
        .await
        .internal("loading changes")?;

        let mut batch = ChangeBatch { changes: Vec::with_capacity(rows.len()), through: after };
        for r in rows {
            let seq = r.seq.unsigned_abs();
            batch.through = batch.through.max(seq);
            let Some(kind) = ChangeKind::parse(&r.kind) else {
                note_skipped_kind(&r.kind);
                continue;
            };
            batch.changes.push(Change {
                seq: ChangeSeq(seq),
                kind,
                image: ImageHash::from_row(r.image_hash),
                detail: r.detail,
                at: parse_sqlite_time(&r.created_at)?,
            });
        }
        Ok(batch)
    }

    pub(crate) async fn local_head(&self) -> Result<u64> {
        let seq = sqlx::query_scalar!(
            r#"SELECT COALESCE(
                   (SELECT MAX(seq) FROM sync_ops WHERE origin = replica.id),
                   (SELECT base_seq FROM sync_runs WHERE origin = replica.id),
                   0
               ) AS "seq!: i64"
               FROM sync_replica AS replica"#
        )
        .fetch_optional(&self.pool)
        .await
        .internal("loading the local log head")?;
        Ok(seq.unwrap_or(0).unsigned_abs())
    }

    pub(crate) async fn head_seq(&self) -> Result<ChangeSeq> {
        Ok(ChangeSeq(self.change_bounds().await?.1))
    }

    pub(crate) async fn change_bounds(&self) -> Result<(Option<u64>, u64)> {
        // `sqlite_sequence` remembers the newest seq even after the log is trimmed empty.
        let row = sqlx::query!(
            r#"SELECT (SELECT MIN(seq) FROM changes) AS "oldest: i64",
                      COALESCE((SELECT seq FROM sqlite_sequence WHERE name = 'changes'), 0) AS "newest!: i64""#
        )
        .fetch_one(&self.pool)
        .await
        .internal("loading changes")?;
        Ok((row.oldest.map(i64::unsigned_abs), row.newest.unsigned_abs()))
    }

    pub(crate) async fn stored_files(&self) -> Result<Vec<(ImageHash, String)>> {
        let rows = sqlx::query!(r#"SELECT hash AS "hash!", extension AS "extension!" FROM images"#)
            .fetch_all(&self.pool)
            .await
            .internal("loading images")?;
        Ok(rows.into_iter().map(|r| (ImageHash::from_row(r.hash), r.extension)).collect())
    }

    /// Files that a live row or a still-restorable trash entry still needs.
    pub(crate) async fn held_files(&self) -> Result<Vec<(ImageHash, String)>> {
        let mut rows = self.stored_files().await?;
        let held: std::collections::HashSet<ImageHash> = rows.iter().map(|(hash, _)| hash.clone()).collect();
        let mut tx = self.begin_read().await?;
        for (hash, doc) in tx.all_docs().await? {
            if held.contains(&hash) {
                continue;
            }
            if doc.holds_file()
                && let Some(fixed) = &doc.fixed
            {
                rows.push((hash, fixed.extension.as_str().to_owned()));
            }
        }
        Ok(rows)
    }

    pub(crate) async fn trimmable_changes(&self, keep: i64) -> Result<u64> {
        let n = sqlx::query_scalar!(
            r#"SELECT COUNT(*) AS "n!: i64" FROM changes WHERE seq <= (SELECT MAX(seq) FROM changes) - ?"#,
            keep
        )
        .fetch_one(&self.pool)
        .await
        .internal("counting changes")?;
        Ok(n.unsigned_abs())
    }

    pub(crate) async fn close(&self) {
        self.pool.close().await;
    }
}

pub(crate) struct Tx {
    tx: Transaction<'static, Sqlite>,
    notifier: Notifier,
    marks: Marks,
    mark_on_commit: Option<(ReplicaId, u64)>,
    log_loads: Arc<AtomicUsize>,
}

impl Tx {
    pub(crate) async fn images(&mut self, q: Query<'_>) -> Result<Vec<Image>> {
        select_images(&mut *self.tx, q).await
    }

    pub(crate) async fn resolve(&mut self, r: &ImageRef) -> Result<Image> {
        self.images(Query::by_ref(r)).await?.into_iter().next().ok_or_else(|| Error::NotFound(r.clone()))
    }

    pub(crate) async fn name_taken(&mut self, name: &ImageName) -> Result<bool> {
        let name = name.as_str();
        let taken = sqlx::query_scalar!(
            r#"SELECT EXISTS(SELECT 1 FROM images WHERE name = ? COLLATE NOCASE) AS "taken!: bool""#,
            name
        )
        .fetch_one(&mut *self.tx)
        .await
        .internal("checking name")?;
        Ok(taken)
    }

    pub(crate) async fn insert_image(
        &mut self,
        hash: &ImageHash,
        name: &ImageName,
        extension: &str,
        created_at: Option<Timestamp>,
    ) -> Result<bool> {
        let (hash_str, name_str) = (hash.as_str(), name.as_str());
        let created_at = created_at.map(|at| at.strftime("%Y-%m-%d %H:%M:%S").to_string());
        let result = sqlx::query!(
            "INSERT INTO images (hash, name, extension, created_at)
             VALUES (?, ?, ?, COALESCE(?, datetime('now')))
             ON CONFLICT(hash) DO NOTHING",
            hash_str,
            name_str,
            extension,
            created_at
        )
        .execute(&mut *self.tx)
        .await
        .map_err(|e| self::name_error(e, name))?;
        Ok(result.rows_affected() == 1)
    }

    pub(crate) async fn set_name(&mut self, hash: &ImageHash, name: &ImageName) -> Result<()> {
        let (hash_str, name_str) = (hash.as_str(), name.as_str());
        sqlx::query!("UPDATE images SET name = ? WHERE hash = ?", name_str, hash_str)
            .execute(&mut *self.tx)
            .await
            .map_err(|e| self::name_error(e, name))?;
        Ok(())
    }

    pub(crate) async fn insert_tag(&mut self, hash: &ImageHash, tag: &Tag) -> Result<bool> {
        let (hash_str, tag_str) = (hash.as_str(), tag.as_str());
        let result = sqlx::query!(
            "INSERT OR IGNORE INTO tags (image_hash, tag, created_at) VALUES (?, ?, datetime('now'))",
            hash_str,
            tag_str
        )
        .execute(&mut *self.tx)
        .await
        .internal("adding tag")?;
        Ok(result.rows_affected() == 1)
    }

    pub(crate) async fn delete_tag(&mut self, hash: &ImageHash, tag: &Tag) -> Result<bool> {
        let (hash_str, tag_str) = (hash.as_str(), tag.as_str());
        let result = sqlx::query!("DELETE FROM tags WHERE image_hash = ? AND tag = ?", hash_str, tag_str)
            .execute(&mut *self.tx)
            .await
            .internal("removing tag")?;
        Ok(result.rows_affected() > 0)
    }

    pub(crate) async fn delete_image(&mut self, hash: &ImageHash) -> Result<()> {
        let hash_str = hash.as_str();
        sqlx::query!("DELETE FROM images WHERE hash = ?", hash_str)
            .execute(&mut *self.tx)
            .await
            .internal("deleting image")?;
        Ok(())
    }

    pub(crate) async fn is_referenced(&mut self, hash: &ImageHash) -> Result<bool> {
        let hash_str = hash.as_str();
        let referenced = sqlx::query_scalar!(
            r#"SELECT EXISTS(SELECT 1 FROM images WHERE hash = ?) AS "referenced!: bool""#,
            hash_str
        )
        .fetch_one(&mut *self.tx)
        .await
        .internal("checking image")?;
        if referenced {
            return Ok(true);
        }
        Ok(self.doc(hash).await?.is_some_and(|doc| doc.holds_file()))
    }

    pub(crate) async fn put_caption(
        &mut self,
        hash: &ImageHash,
        source: CaptionSource,
        outcome: &Outcome,
        engine: Option<&Engine>,
    ) -> Result<bool> {
        let (hash_str, source_str, text, engine) =
            (hash.as_str(), source.as_str(), outcome.text(), engine.map(Engine::as_str));
        let result = sqlx::query!(
            "INSERT INTO captions (image_hash, source, text, engine) VALUES (?, ?, ?, ?)
             ON CONFLICT(image_hash, source) DO UPDATE
                SET text = excluded.text, engine = excluded.engine, updated_at = datetime('now')
                WHERE captions.text IS NOT excluded.text OR captions.engine IS NOT excluded.engine",
            hash_str,
            source_str,
            text,
            engine
        )
        .execute(&mut *self.tx)
        .await
        .internal("writing caption")?;
        Ok(result.rows_affected() > 0)
    }

    pub(crate) async fn delete_caption(&mut self, hash: &ImageHash, source: CaptionSource) -> Result<bool> {
        let (hash_str, source_str) = (hash.as_str(), source.as_str());
        let result = sqlx::query!("DELETE FROM captions WHERE image_hash = ? AND source = ?", hash_str, source_str)
            .execute(&mut *self.tx)
            .await
            .internal("clearing caption")?;
        Ok(result.rows_affected() > 0)
    }

    pub(crate) async fn record(&mut self, kind: ChangeKind, hash: &ImageHash, detail: Option<&str>) -> Result<()> {
        let (kind_str, hash_str) = (kind.as_str(), hash.as_str());
        sqlx::query!("INSERT INTO changes (kind, image_hash, detail) VALUES (?, ?, ?)", kind_str, hash_str, detail)
            .execute(&mut *self.tx)
            .await
            .internal("recording change")?;
        Ok(())
    }

    pub(crate) async fn trim_changes(&mut self, keep: i64) -> Result<u64> {
        let result = sqlx::query!("DELETE FROM changes WHERE seq <= (SELECT MAX(seq) FROM changes) - ?", keep)
            .execute(&mut *self.tx)
            .await
            .internal("trimming changes")?;
        Ok(result.rows_affected())
    }

    pub(crate) fn note_local(&mut self, replica: ReplicaId, seq: u64) {
        self.mark_on_commit = Some((replica, seq));
    }

    pub(crate) async fn commit(self) -> Result<()> {
        self.tx.commit().await.internal("committing")?;
        if let Some((replica, seq)) = self.mark_on_commit {
            self.marks.raise(replica, seq);
        }
        self.notifier.notify();
        Ok(())
    }
}

fn name_error(err: sqlx::Error, name: &ImageName) -> Error {
    if is_unique_violation(&err) { Error::NameTaken(name.clone()) } else { internal("writing image", err) }
}
