use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use directories::{ProjectDirs, UserDirs};
use scuttle_sync::ReplicaId;

use futures::Stream;
use jiff::Timestamp;

use crate::{
    caption::{CaptionEdit, CaptionSource},
    changes::{self, ChangeSeq, WatchEvent},
    error::{Error, Result, ResultExt, unless_gone},
    health::{self, Findings, Health, KEEP_CHANGES, STALE_STAGING},
    model::{Added, Edited, Image, ImageFilter, ImageHash, ImageName, ImageRef, MediaType, NewName, Tag, TagCount},
    search::{SearchCache, SearchQuery, SearchResults},
    source::Source,
    store::{
        Query, Store, Tx,
        files::{Layout, LockGuard},
        upgrade,
    },
    sync::{CaptionValue, Edit, ImageDoc, Marks, SafeExtension, record_local},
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
    fn for_current_user() -> Result<Self> {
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

    fn under_with_machine_state(root: impl AsRef<Path>) -> Result<Self> {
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
        let paths = library
            .or(config.library.as_deref())
            .map_or_else(Self::for_current_user, Self::under_with_machine_state)?;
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
        let replica = self.readable_replica().await;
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

    async fn readable_replica(&self) -> Option<ReplicaId> {
        let db = self.data.join("kura.db");
        if !db.exists() {
            return None;
        }
        let store = Store::open(&db, Marks::new(self.marks.clone())).await.ok()?;
        let replica = async { store.begin_read().await?.replica().await }.await;
        store.close().await;
        replica.ok().flatten().map(|r| r.me)
    }
}

fn marks_dir(project: &ProjectDirs) -> PathBuf {
    state_dir(project).join("sync-marks")
}

fn device_dir(project: &ProjectDirs) -> PathBuf {
    state_dir(project).join("device")
}

// macOS has no state folder; its Preferences folder is apart from Application Support,
// where the database lives.
fn state_dir(project: &ProjectDirs) -> &Path {
    project.state_dir().unwrap_or_else(|| project.preference_dir())
}

#[derive(Debug, Clone, Copy)]
pub struct Limits {
    pub max_image_bytes: u64,
    pub keep_ops: u64,
    pub pull_page: usize,
    /// Whether a picture is flushed to disk before it is recorded, so a crash or power
    /// cut can't leave a row without its file. Only tests turn this off, for speed.
    pub flush_pictures: bool,
    pub give_up_after_silence: Duration,
    /// Reads the wall clock, which stamps every edit for sync and dates an image
    /// added without one. Only tests replace it, so their stamps don't depend on
    /// when they run.
    pub now: fn() -> Timestamp,
    /// The sync ID a new library takes; `None` draws a random one. Only tests set it,
    /// so which of two edits stamped at the same instant wins is the same every run.
    /// A restored or copied library still draws a random new ID.
    pub replica: Option<ReplicaId>,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_image_bytes: 50 * 1024 * 1024,
            keep_ops: 1000,
            pull_page: 500,
            flush_pictures: true,
            give_up_after_silence: Duration::from_secs(30),
            now: Timestamp::now,
            replica: None,
        }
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

        let layout = Layout::new(paths.pictures, limits.flush_pictures, limits.give_up_after_silence);
        layout.create_dirs().await?;
        let upgrading = LockGuard::serialize(paths.data.join("kura.upgrade.lock")).await?;
        let store = Store::open(&paths.data.join("kura.db"), Marks::new(paths.marks)).await?;
        upgrade::run(&store, limits.replica).await?;
        drop(upgrading);
        upgrade::check_restored(&store).await?;
        layout.clear_stale_staging(STALE_STAGING).await?;
        let thumbs = Thumbs::open(paths.cache).await?;

        Ok(Self {
            inner: Arc::new(Inner { store, layout, thumbs, limits, search_cache: SearchCache::new(), _lock: lock }),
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
        let file = tokio::fs::File::open(self.path_of(&image))
            .await
            .map_err(|e| unless_gone(&image.hash, "opening image file", e))?;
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

        let hash = staged.hash.clone();
        let extension = staged.media_type.extension();
        let mut tx = self.inner.store.begin_write().await?;
        if let Some(existing) = tx.images(Query::by_hash(&hash)).await?.pop() {
            if !tokio::fs::try_exists(self.path_of(&existing)).await.internal("looking for the image file")? {
                self.inner.layout.promote_as(staged, &existing.extension).await?;
                self.inner.layout.sync_pictures_dir().await;
            }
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
        let created_at = created_at.unwrap_or_else(self.inner.limits.now);
        let created_at = Timestamp::from_second(created_at.as_second()).internal("rounding created_at")?;
        let mut edits = Vec::new();
        if let Some(previous) = previous {
            let stale = previous.tags.iter().filter(|t| !tags.contains(t)).cloned().collect::<Vec<_>>();
            edits.extend(stale.into_iter().map(|tag| Edit::Tag { image: hash.clone(), tag, present: false }));
            if previous.caption(CaptionSource::Manual).is_some() {
                edits.push(Edit::Caption { image: hash.clone(), source: CaptionSource::Manual, value: None });
            }
        }
        edits.insert(
            0,
            Edit::Add { image: hash.clone(), name, extension: SafeExtension::of(staged.media_type), created_at, tags },
        );

        self.inner.layout.promote_as(staged, extension).await?;
        self.inner.layout.sync_pictures_dir().await;
        if let Err(e) = self.commit_edits(tx, edits).await {
            self.collect(&hash, extension).await;
            return Err(e);
        }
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
        self.commit_edits(tx, [Edit::Delete { image: image.hash.clone(), observed: Vec::new() }]).await?;
        Ok(image)
    }

    /// Images that were deleted and are still inside the trash retention window.
    pub async fn trash(&self) -> Result<Vec<Image>> {
        let now = u64::try_from((self.inner.limits.now)().as_millisecond()).unwrap_or(0);
        let mut tx = self.inner.store.begin_read().await?;
        let mut images = Vec::new();
        for (hash, doc) in tx.all_docs().await? {
            let Some(image) = image_from_doc(hash, &doc, true) else { continue };
            let Some(stamp) = doc.trash_stamp() else { continue };
            if now.saturating_sub(stamp.wall_ms()) >= health::KEEP_TRASH_MS {
                continue;
            }
            if tokio::fs::try_exists(self.path_of(&image)).await.unwrap_or(false) {
                images.push(image);
            }
        }
        Ok(images)
    }

    /// Bring a trashed image back, keeping the name, tags and captions it had.
    pub async fn restore(&self, id: impl Into<ImageRef>) -> Result<Image> {
        let id = id.into();
        let hash = match &id {
            ImageRef::Hash(hash) => hash.clone(),
            ImageRef::Name(name) => {
                let mut found: Vec<_> = self.trash().await?.into_iter().filter(|image| image.name() == name).collect();
                match found.len() {
                    0 => return Err(Error::NotFound(id)),
                    1 => found.pop().expect("one match").hash().clone(),
                    _ => return Err(Error::AmbiguousTrash(name.clone())),
                }
            }
        };
        let mut tx = self.inner.store.begin_write().await?;
        if tx.images(Query::by_hash(&hash)).await?.pop().is_some() {
            drop(tx);
            return self.image(&hash).await;
        }
        let Some(doc) = tx.doc(&hash).await? else { return Err(Error::NotFound(id)) };
        let Some(view) = doc.trash_view() else { return Err(Error::NotFound(id)) };
        let extension = view.fixed.extension.as_str().to_owned();
        if !tokio::fs::try_exists(self.inner.layout.image_path(&hash, &extension)).await.unwrap_or(false) {
            return Err(Error::NotFound(id));
        }
        let add = Edit::Add {
            image: hash.clone(),
            name: view.name.value().clone(),
            extension: view.fixed.extension.clone(),
            created_at: view.fixed.created_at,
            tags: view.tags.clone(),
        };
        drop(view);
        self.commit_edits(tx, [add]).await?;
        self.image(&hash).await
    }

    /// Drop one trashed image for good and allow its file to be collected.
    pub async fn purge(&self, id: impl Into<ImageRef>) -> Result<()> {
        let id = id.into();
        let hash = match &id {
            ImageRef::Hash(hash) => hash.clone(),
            ImageRef::Name(_) => return Err(Error::NotFound(id)),
        };
        let mut tx = self.inner.store.begin_write().await?;
        let Some(doc) = tx.doc(&hash).await? else { return Err(Error::NotFound(id)) };
        if !doc.is_trashed() {
            return Err(Error::NotFound(id));
        }
        let extension = doc.fixed.as_ref().map(|fixed| fixed.extension.as_str().to_owned());
        self.commit_edits(tx, [Edit::Purge { image: hash.clone(), observed: Vec::new() }]).await?;
        if let Some(extension) = extension {
            self.collect(&hash, &extension).await;
        }
        Ok(())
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

    async fn commit_edits(&self, mut tx: Tx, edits: impl IntoIterator<Item = Edit>) -> Result<()> {
        let mut dropped = Vec::new();
        for edit in edits {
            dropped
                .append(&mut record_local(&mut tx, &self.inner.layout, edit, (self.inner.limits.now)()).await?.dropped);
        }
        tx.commit().await?;
        for (hash, extension) in dropped {
            self.collect(&hash, &extension).await;
        }
        Ok(())
    }

    async fn purge_expired_trash(&self) -> Result<()> {
        let now = u64::try_from((self.inner.limits.now)().as_millisecond()).unwrap_or(0);
        let expired: Vec<(ImageHash, String)> = {
            let mut tx = self.inner.store.begin_read().await?;
            let mut expired = Vec::new();
            for (hash, doc) in tx.all_docs().await? {
                let Some(stamp) = doc.trash_stamp() else { continue };
                if now.saturating_sub(stamp.wall_ms()) < health::KEEP_TRASH_MS {
                    continue;
                }
                if let Some(fixed) = &doc.fixed {
                    expired.push((hash, fixed.extension.as_str().to_owned()));
                }
            }
            expired
        };
        for (hash, extension) in expired {
            let mut tx = self.inner.store.begin_write().await?;
            let Some(doc) = tx.doc(&hash).await? else { continue };
            if !doc.is_trashed() {
                continue;
            }
            self.commit_edits(tx, [Edit::Purge { image: hash.clone(), observed: Vec::new() }]).await?;
            self.collect(&hash, &extension).await;
        }
        Ok(())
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

    /// Changes whenever this process commits an edit, local or pulled. Another
    /// process's edits don't show here: look at `local_head` now and then too.
    pub fn edited(&self) -> tokio::sync::watch::Receiver<u64> {
        self.inner.store.notifier().subscribe()
    }

    pub async fn local_head(&self) -> Result<u64> {
        self.inner.store.local_head().await
    }

    pub async fn check(&self) -> Result<Health> {
        Ok(self.findings().await?.health)
    }

    pub async fn sweep(&self) -> Result<Health> {
        self.purge_expired_trash().await?;
        let Findings { health, orphans } = self.findings().await?;

        if !orphans.is_empty() || health.old_changes > 0 {
            let mut tx = self.inner.store.begin_write().await?;
            for (hash, extension) in &orphans {
                if !tx.is_referenced(hash).await? {
                    self.inner.layout.remove_image_file(hash, extension).await?;
                }
            }
            if health.old_changes > 0 {
                tx.trim_changes(KEEP_CHANGES).await?;
            }
            tx.commit().await?;
        }

        for path in health.stale_staging.iter().chain(&health.orphan_thumbnails) {
            let _ = tokio::fs::remove_file(path).await;
        }
        Ok(health)
    }

    async fn findings(&self) -> Result<Findings> {
        let inner = &self.inner;
        let live = inner.store.stored_files().await?;
        let held = inner.store.held_files().await?;
        let scan = inner.layout.scan().await?;
        let thumbnails = inner.thumbs.files(STALE_STAGING).await?;
        let stale = inner.layout.stale_staging(STALE_STAGING).await?;
        let old_changes = inner.store.trimmable_changes(KEEP_CHANGES).await?;
        Ok(health::compare(live, held, scan, thumbnails, stale, old_changes, |hash, ext| {
            inner.layout.image_path(hash, ext)
        }))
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

    pub(crate) async fn collect(&self, hash: &ImageHash, extension: &str) {
        let result: Result<bool> = async {
            let mut tx = self.inner.store.begin_write().await?;
            let referenced = tx.is_referenced(hash).await?;
            if !referenced {
                self.inner.layout.remove_image_file(hash, extension).await?;
            }
            tx.commit().await?;
            Ok(referenced)
        }
        .await;
        match result {
            Ok(true) => {}
            Ok(false) => self.inner.thumbs.remove(hash).await,
            Err(e) => crate::warn(format!("leaving file for {hash} behind: {e:?}")),
        }
    }
}

fn image_from_doc(hash: ImageHash, doc: &ImageDoc, trash: bool) -> Option<Image> {
    let view = if trash { doc.trash_view()? } else { doc.view()? };
    let reading = view
        .manual
        .map(|value| crate::caption::Reading::Manual { outcome: crate::caption::Outcome::from_row(value.text.clone()) })
        .or_else(|| {
            let value = view.ocr?;
            Some(crate::caption::Reading::Ocr {
                engine: crate::caption::Engine::from_row(value.engine.clone()?),
                outcome: crate::caption::Outcome::from_row(value.text.clone()),
            })
        });
    Some(Image {
        hash,
        name: view.name.value().clone(),
        extension: view.fixed.extension.as_str().to_owned(),
        created_at: view.fixed.created_at,
        tags: view.tags,
        reading,
    })
}
