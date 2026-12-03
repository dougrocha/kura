use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use directories::{ProjectDirs, UserDirs};
use scuttle_sync::ReplicaId;

use futures::Stream;
use jiff::Timestamp;

use crate::{
    caption::{CaptionEdit, CaptionSource},
    changes::{self, ChangeSeq, WatchEvent},
    error::{Error, Result, ResultExt, internal},
    health::{self, Findings, Health, KEEP_CHANGES, STALE_STAGING},
    model::{Added, Edited, Image, ImageFilter, ImageHash, ImageName, ImageRef, MediaType, NewName, Tag, TagCount},
    search::{SearchCache, SearchQuery, SearchResults},
    source::Source,
    store::{
        Query, Store, WriteTx,
        files::{Layout, LockGuard},
        upgrade,
    },
    sync::{CaptionValue, Edit, Marks, Recorded, record_local},
    thumbs::{ThumbSize, Thumbnail, Thumbs},
};

const APP_NAME: &str = "kura";

#[derive(Debug, Clone)]
pub struct LibraryPaths {
    pub pictures: PathBuf,
    pub data: PathBuf,
    pub cache: PathBuf,
    pub marks: PathBuf,
    /// This device's own sync key and the devices it has paired with. Like
    /// `marks`, it stays with the machine, not the library.
    pub device: PathBuf,
}

impl LibraryPaths {
    pub fn for_current_user() -> Result<Self> {
        let user_dirs = UserDirs::new().ok_or_else(|| Error::Setup("can't find your home folder".into()))?;
        let pictures = user_dirs
            .picture_dir()
            .ok_or_else(|| Error::Setup("can't find your Pictures folder".into()))?
            .join(APP_NAME);
        let project = ProjectDirs::from("com", "", APP_NAME)
            .ok_or_else(|| Error::Setup("can't find the app data folder".into()))?;
        Ok(Self {
            pictures,
            data: project.data_local_dir().to_path_buf(),
            cache: project.cache_dir().to_path_buf(),
            marks: marks_dir(&project),
            device: device_dir(&project),
        })
    }

    /// A library in `root`, with its restore marks still in this user's own folder,
    /// so restoring `root` as a whole can't bring an old mark back with it.
    pub fn for_current_user_under(root: impl AsRef<Path>) -> Result<Self> {
        let project = ProjectDirs::from("com", "", APP_NAME)
            .ok_or_else(|| Error::Setup("can't find the app data folder".into()))?;
        Ok(Self { marks: marks_dir(&project), device: device_dir(&project), ..Self::under(root) })
    }

    pub fn under(root: impl AsRef<Path>) -> Self {
        let root = root.as_ref();
        Self {
            pictures: root.join("pictures"),
            data: root.join("data"),
            cache: root.join("cache"),
            marks: root.join("sync-marks"),
            device: root.join("device"),
        }
    }

    /// The library to open: `library`, else the config's, else the default.
    /// `state`, when given, holds this device's own sync state (its key, the
    /// devices it paired with, and its restore marks) in place of the user's
    /// state folder, so one machine can act as two devices.
    pub fn resolve(library: Option<&Path>, state: Option<&Path>, config: &crate::Config) -> Result<Self> {
        let paths =
            library.or(config.library.as_deref()).map_or_else(Self::for_current_user, Self::for_current_user_under)?;
        Ok(match state {
            Some(state) => Self { marks: state.join("sync-marks"), device: state.join("device"), ..paths },
            None => paths,
        })
    }

    /// Deletes the library, and its restore mark. `marks` is shared with every other
    /// library of this user, so only this library's own mark goes. `device` stays: it is
    /// the machine's sync identity and outlives any one library.
    pub async fn destroy(self) -> Result<()> {
        let _lock = if self.data.exists() { Some(LockGuard::exclusive(&self.data.join("kura.lock"))?) } else { None };
        let replica = self.replica().await;
        for dir in [&self.pictures, &self.cache, &self.data] {
            if dir.exists() {
                std::fs::remove_dir_all(dir).internal("deleting library")?;
            }
        }
        if let Some(replica) = replica {
            Marks::new(self.marks).remove(replica);
        }
        Ok(())
    }

    /// Who this library is, if its database can say. Nuking is how a broken library gets
    /// removed, so one that can't be read must still be deleted.
    async fn replica(&self) -> Option<ReplicaId> {
        let db = self.data.join("kura.db");
        if !db.exists() {
            return None;
        }
        let store = Store::open(&db).await.ok()?;
        let replica = async { store.begin_read().await?.replica().await }.await;
        store.close().await;
        replica.ok().flatten().map(|r| r.me)
    }
}

// macOS has no state folder; its Preferences folder is apart from Application Support,
// where the database lives.
fn marks_dir(project: &ProjectDirs) -> PathBuf {
    state_dir(project).join("sync-marks")
}

fn device_dir(project: &ProjectDirs) -> PathBuf {
    state_dir(project).join("device")
}

fn state_dir(project: &ProjectDirs) -> &Path {
    project.state_dir().unwrap_or_else(|| project.preference_dir())
}

#[derive(Debug, Clone, Copy)]
pub struct Limits {
    pub max_image_bytes: u64,
    pub keep_ops: u64,
    /// Edits this library asks a peer for in one page when it pulls.
    pub pull_page: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self { max_image_bytes: 50 * 1024 * 1024, keep_ops: 1000, pull_page: 500 }
    }
}

#[derive(Clone)]
pub struct Library {
    inner: Arc<Inner>,
}

struct Inner {
    store: Store,
    layout: Layout,
    thumbs: Thumbs,
    limits: Limits,
    search_cache: SearchCache,
    marks: Marks,
    _lock: LockGuard,
}

pub struct ImageFile {
    file: tokio::fs::File,
    len: u64,
    media_type: Option<MediaType>,
    hash: ImageHash,
}

impl ImageFile {
    pub fn len(&self) -> u64 {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn media_type(&self) -> Option<MediaType> {
        self.media_type
    }

    pub fn hash(&self) -> &ImageHash {
        &self.hash
    }

    pub fn into_file(self) -> tokio::fs::File {
        self.file
    }
}

impl Library {
    pub async fn open(paths: LibraryPaths) -> Result<Self> {
        Self::open_with(paths, Limits::default()).await
    }

    pub async fn open_with(paths: LibraryPaths, limits: Limits) -> Result<Self> {
        for dir in [&paths.pictures, &paths.data] {
            tokio::fs::create_dir_all(dir)
                .await
                .map_err(|e| Error::Setup(format!("can't create {}: {e}", dir.display())))?;
        }
        let lock = LockGuard::shared(&paths.data.join("kura.lock"))?;

        let layout = Layout::new(paths.pictures);
        layout.create_dirs().await?;
        let upgrading = LockGuard::serialize(paths.data.join("kura.upgrade.lock")).await?;
        let store = Store::open(&paths.data.join("kura.db")).await?;
        upgrade::run(&store, &layout).await?;
        drop(upgrading);
        let marks = Marks::new(paths.marks);
        upgrade::check_restored(&store, &marks).await?;
        layout.clear_stale_staging(STALE_STAGING).await?;
        let thumbs = Thumbs::open(paths.cache).await?;

        Ok(Self {
            inner: Arc::new(Inner {
                store,
                layout,
                thumbs,
                limits,
                search_cache: SearchCache::new(),
                marks,
                _lock: lock,
            }),
        })
    }

    pub fn limits(&self) -> Limits {
        self.inner.limits
    }

    pub async fn close(self) {
        self.inner.store.close().await;
    }

    pub async fn list(&self, filter: &ImageFilter) -> Result<Vec<Image>> {
        let tag = filter.tag.as_ref().map(Tag::as_str);
        self.inner.store.images(Query { tag, ..Query::default() }).await
    }

    pub async fn search(&self, query: &SearchQuery) -> Result<SearchResults> {
        let index = self.inner.search_cache.fresh(&self.inner.store).await?;
        let query = query.clone();
        tokio::task::spawn_blocking(move || index.query(&query)).await.internal("searching")
    }

    pub async fn image(&self, id: impl Into<ImageRef>) -> Result<Image> {
        let id = id.into();
        self.inner.store.images(Query::by_ref(&id)).await?.into_iter().next().ok_or(Error::NotFound(id))
    }

    pub async fn tags(&self) -> Result<Vec<TagCount>> {
        self.inner.store.tag_counts().await
    }

    pub fn path_of(&self, image: &Image) -> PathBuf {
        self.inner.layout.image_path(&image.hash, &image.extension)
    }

    pub async fn open_file(&self, id: impl Into<ImageRef>) -> Result<ImageFile> {
        let image = self.image(id).await?;
        let file = tokio::fs::File::open(self.path_of(&image)).await.internal("opening image file")?;
        let len = file.metadata().await.internal("reading image file")?.len();
        Ok(ImageFile { file, len, media_type: image.media_type(), hash: image.hash })
    }

    pub async fn add(
        &self,
        source: Source,
        name: impl Into<NewName>,
        tags: &[Tag],
        created_at: Option<Timestamp>,
    ) -> Result<Added> {
        let name = name.into();
        let hint = source.hint.clone();
        let staged = self.inner.layout.stage(source, self.inner.limits.max_image_bytes).await?;

        if let Some(existing) = self.find(&staged.hash).await? {
            return Ok(Added::Existing(existing));
        }

        let hash = staged.hash.clone();
        let extension = staged.media_type.extension();
        let mut tx = self.inner.store.begin_write().await?;
        if let Some(existing) = tx.images(Query { hash: Some(hash.as_str()), ..Query::default() }).await?.pop() {
            return Ok(Added::Existing(existing));
        }

        let previous = tx.doc(&hash).await?;
        let name = match name {
            NewName::Exactly(name) if tx.name_claimed(name.as_str(), &hash).await? => {
                return Err(Error::NameTaken(name));
            }
            NewName::Exactly(name) => name,
            NewName::FromSource => {
                let base = ImageName::slug_from_hint(hint.as_deref());
                let mut candidate = base.clone();
                let mut n = 2;
                while tx.name_taken(&candidate).await? {
                    candidate = base.with_suffix(n);
                    n += 1;
                }
                candidate
            }
        };
        let mut tags = tags.to_vec();
        tags.sort();
        tags.dedup();
        let created_at = created_at.unwrap_or_else(Timestamp::now);
        let created_at = Timestamp::from_second(created_at.as_second()).internal("rounding created_at")?;
        let mut edits = Vec::new();
        if let Some(previous) = previous {
            let stale = previous.tags.iter().filter(|t| !tags.contains(t)).cloned().collect::<Vec<_>>();
            edits.extend(stale.into_iter().map(|tag| Edit::Tag { image: hash.clone(), tag, present: false }));
            if previous.caption(CaptionSource::Manual).is_some() {
                edits.push(Edit::Caption { image: hash.clone(), source: CaptionSource::Manual, value: None });
            }
        }
        edits.insert(0, Edit::Add { image: hash.clone(), name, extension: extension.to_owned(), created_at, tags });

        self.inner.layout.promote(staged).await?;
        let committed = async {
            let mut last = None;
            for edit in edits {
                last = Some(record_local(&mut tx, &self.inner.layout, edit).await?);
            }
            tx.commit().await?;
            last.ok_or_else(|| internal("adding", "nothing was recorded"))
        }
        .await;
        let recorded = match committed {
            Ok(recorded) => recorded,
            Err(e) => {
                self.collect(&hash, extension).await;
                return Err(e);
            }
        };
        self.mark(&recorded);
        Ok(Added::Created(self.image(&hash).await?))
    }

    pub async fn rename(&self, id: impl Into<ImageRef>, name: ImageName) -> Result<Edited> {
        let id = id.into();
        let mut tx = self.inner.store.begin_write().await?;
        let image = tx.resolve(&id).await?;
        let wanted = tx.doc(&image.hash).await?.and_then(|d| d.name).map(|n| n.value().clone());
        if wanted.as_ref() == Some(&name) {
            return Ok(Edited { image, changed: false });
        }
        if tx.name_claimed(name.as_str(), &image.hash).await? {
            return Err(Error::NameTaken(name));
        }
        let hash = image.hash.clone();
        self.commit_edits(tx, [Edit::Rename { image: hash.clone(), name }]).await?;
        Ok(Edited { image: self.image(&hash).await?, changed: true })
    }

    pub async fn tag(&self, id: impl Into<ImageRef>, tags: &[Tag]) -> Result<Edited> {
        let id = id.into();
        let mut tx = self.inner.store.begin_write().await?;
        let image = tx.resolve(&id).await?;
        let mut new: Vec<Tag> = tags.iter().filter(|t| !image.tags.contains(t)).cloned().collect();
        new.sort();
        new.dedup();
        if new.is_empty() {
            return Ok(Edited { image, changed: false });
        }
        let hash = image.hash.clone();
        let edits = new.into_iter().map(|tag| Edit::Tag { image: hash.clone(), tag, present: true });
        self.commit_edits(tx, edits).await?;
        Ok(Edited { image: self.image(&hash).await?, changed: true })
    }

    pub async fn untag(&self, id: impl Into<ImageRef>, tag: &Tag) -> Result<Edited> {
        let id = id.into();
        let mut tx = self.inner.store.begin_write().await?;
        let image = tx.resolve(&id).await?;
        if !image.tags.contains(tag) {
            return Ok(Edited { image, changed: false });
        }
        let hash = image.hash.clone();
        self.commit_edits(tx, [Edit::Tag { image: hash.clone(), tag: tag.clone(), present: false }]).await?;
        Ok(Edited { image: self.image(&hash).await?, changed: true })
    }

    pub async fn delete(&self, id: impl Into<ImageRef>) -> Result<Image> {
        let id = id.into();
        let mut tx = self.inner.store.begin_write().await?;
        let image = tx.resolve(&id).await?;
        self.commit_edits(tx, [Edit::Delete { image: image.hash.clone() }]).await?;
        Ok(image)
    }

    pub async fn set_caption(&self, id: impl Into<ImageRef>, edit: CaptionEdit) -> Result<Edited> {
        let id = id.into();
        let mut tx = self.inner.store.begin_write().await?;
        let image = tx.resolve(&id).await?;
        let (source, value) = match &edit {
            CaptionEdit::Ocr { outcome, engine } => {
                (CaptionSource::Ocr, Some(CaptionValue::new(outcome, Some(engine))))
            }
            CaptionEdit::Manual(outcome) => (CaptionSource::Manual, Some(CaptionValue::new(outcome, None))),
            CaptionEdit::Clear(source) => (*source, None),
        };
        let (ocr, manual) = tx.caption_rows(&image.hash).await?;
        let current = match source {
            CaptionSource::Ocr => ocr,
            CaptionSource::Manual => manual,
        };
        if current == value {
            return Ok(Edited { image, changed: false });
        }
        let hash = image.hash.clone();
        self.commit_edits(tx, [Edit::Caption { image: hash.clone(), source, value }]).await?;
        Ok(Edited { image: self.image(&hash).await?, changed: true })
    }

    async fn commit_edits(&self, mut tx: WriteTx, edits: impl IntoIterator<Item = Edit>) -> Result<()> {
        let mut last = None;
        let mut dropped = Vec::new();
        for edit in edits {
            let recorded = record_local(&mut tx, &self.inner.layout, edit).await?;
            dropped.append(&mut { recorded.projected.dropped });
            last = Some((recorded.replica, recorded.seq));
        }
        tx.commit().await?;
        if let Some((replica, seq)) = last {
            self.inner.marks.raise(replica, seq);
        }
        for (hash, extension) in dropped {
            self.collect(&hash, &extension).await;
        }
        Ok(())
    }

    fn mark(&self, recorded: &Recorded) {
        self.inner.marks.raise(recorded.replica, recorded.seq);
    }

    pub async fn head(&self) -> Result<ChangeSeq> {
        self.inner.store.head_seq().await
    }

    pub async fn watch(
        &self,
        since: Option<ChangeSeq>,
    ) -> Result<impl Stream<Item = Result<WatchEvent>> + Send + 'static + use<>> {
        changes::watch(self.inner.store.clone(), since).await
    }

    pub async fn check(&self) -> Result<Health> {
        Ok(self.findings().await?.health)
    }

    pub async fn sweep(&self) -> Result<Health> {
        let Findings { health, orphans } = self.findings().await?;

        let mut tx = self.inner.store.begin_write().await?;
        for (hash, extension) in &orphans {
            let image = tx.images(Query { hash: Some(hash.as_str()), ..Query::default() }).await?;
            if image.first().is_none_or(|image| image.extension != *extension) {
                self.inner.layout.remove_image_file(hash, extension).await?;
            }
        }
        if health.old_changes > 0 {
            tx.trim_changes(KEEP_CHANGES).await?;
        }
        tx.commit().await?;

        for path in health.stale_staging.iter().chain(&health.orphan_thumbnails) {
            let _ = tokio::fs::remove_file(path).await;
        }
        Ok(health)
    }

    async fn findings(&self) -> Result<Findings> {
        let inner = &self.inner;
        let rows = inner.store.stored_files().await?;
        let scan = inner.layout.scan().await?;
        let thumbnails = inner.thumbs.files().await?;
        let stale = inner.layout.stale_staging(STALE_STAGING).await?;
        let old_changes = inner.store.trimmable_changes(KEEP_CHANGES).await?;
        Ok(health::compare(rows, scan, thumbnails, stale, old_changes, |hash, ext| inner.layout.image_path(hash, ext)))
    }

    pub async fn thumbnail(&self, id: impl Into<ImageRef>, size: ThumbSize) -> Result<Thumbnail> {
        let image = self.image(id).await?;
        self.inner.thumbs.get_or_create(&image.hash, &self.path_of(&image), size).await
    }

    pub async fn clear_thumbnails(&self) -> Result<()> {
        self.inner.thumbs.clear().await
    }

    pub(crate) fn store(&self) -> &Store {
        &self.inner.store
    }

    pub(crate) fn layout(&self) -> &Layout {
        &self.inner.layout
    }

    pub(crate) fn marks(&self) -> &Marks {
        &self.inner.marks
    }

    async fn find(&self, hash: &ImageHash) -> Result<Option<Image>> {
        Ok(self.inner.store.images(Query { hash: Some(hash.as_str()), ..Query::default() }).await?.into_iter().next())
    }

    pub(crate) async fn collect(&self, hash: &ImageHash, extension: &str) {
        let result: Result<()> = async {
            let mut tx = self.inner.store.begin_write().await?;
            if !tx.is_referenced(hash).await? {
                self.inner.layout.remove_image_file(hash, extension).await?;
            }
            tx.commit().await
        }
        .await;
        if let Err(e) = result {
            crate::warn(format!("leaving file for {hash} behind: {e:?}"));
        }
        self.inner.thumbs.remove(hash).await;
    }
}
