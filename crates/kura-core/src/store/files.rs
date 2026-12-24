use std::{
    fs::{File, OpenOptions, TryLockError},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, SystemTime},
};

use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::{
    error::{Error, Result, ResultExt},
    model::{ImageHash, MediaType},
    source::Source,
};

const STAGING_DIR: &str = ".kura-staging";
const SNIFF_LEN: usize = 12;

#[derive(Debug, Clone)]
pub(crate) struct Layout {
    pictures: PathBuf,
    staging: PathBuf,
    flush: bool,
    silence: Duration,
}

impl Layout {
    pub(crate) fn new(pictures: PathBuf, flush: bool, silence: Duration) -> Self {
        let staging = pictures.join(STAGING_DIR);
        Self { pictures, staging, flush, silence }
    }

    pub(crate) async fn create_dirs(&self) -> Result<()> {
        tokio::fs::create_dir_all(&self.staging)
            .await
            .map_err(|e| Error::Setup(format!("can't create {}: {e}", self.staging.display())))
    }

    pub(crate) fn image_path(&self, hash: &ImageHash, extension: &str) -> PathBuf {
        self.pictures.join(format!("{hash}.{extension}"))
    }

    pub(crate) async fn stage(&self, source: Source, limit: u64) -> Result<Staged> {
        let Source { mut reader, origin, .. } = source;
        self.create_dirs().await?;
        let temp = TempFile(self.staging.join(unique_name()));
        let mut file = tokio::fs::File::create(&temp.0).await.internal("creating staging file")?;

        let mut hasher = Sha256::new();
        let mut head = Vec::with_capacity(SNIFF_LEN);
        let mut media_type = None;
        let mut size: u64 = 0;
        let mut buf = vec![0; 64 * 1024];

        loop {
            let n = tokio::time::timeout(self.silence, reader.read(&mut buf))
                .await
                .unwrap_or_else(|_| Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "it stopped arriving")))
                .map_err(|e| origin.read_error(e))?;
            if n == 0 {
                break;
            }
            let chunk = &buf[..n];

            size += n as u64;
            if size > limit {
                return Err(Error::TooLarge { limit });
            }
            if media_type.is_none() {
                head.extend_from_slice(&chunk[..chunk.len().min(SNIFF_LEN - head.len())]);
                if head.len() == SNIFF_LEN {
                    media_type = Some(sniff(&head)?);
                }
            }

            hasher.update(chunk);
            file.write_all(chunk).await.internal("writing staging file")?;
        }

        let media_type = match media_type {
            Some(m) => m,
            None => sniff(&head)?,
        };
        file.flush().await.internal("writing staging file")?;
        if self.flush {
            file.sync_all().await.internal("syncing staging file")?;
        }

        Ok(Staged { hash: ImageHash::from_digest(hasher), media_type, temp })
    }

    pub(crate) async fn promote_as(&self, staged: Staged, extension: &str) -> Result<()> {
        let target = self.image_path(&staged.hash, extension);
        tokio::fs::rename(&staged.temp.0, &target).await.internal("storing image file")?;
        staged.temp.forget();
        Ok(())
    }

    pub(crate) async fn remove_image_file(&self, hash: &ImageHash, extension: &str) -> Result<()> {
        match tokio::fs::remove_file(self.image_path(hash, extension)).await {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e).internal("removing image file"),
            _ => Ok(()),
        }
    }

    pub(crate) async fn stale_staging(&self, max_age: Duration) -> Result<Vec<PathBuf>> {
        let mut stale = Vec::new();
        let mut entries = tokio::fs::read_dir(&self.staging).await.internal("reading staging dir")?;
        while let Some(entry) = entries.next_entry().await.internal("reading staging dir")? {
            if is_older_than(&entry, max_age).await {
                stale.push(entry.path());
            }
        }
        Ok(stale)
    }

    pub(crate) async fn clear_stale_staging(&self, max_age: Duration) -> Result<Vec<PathBuf>> {
        let stale = self.stale_staging(max_age).await?;
        for path in &stale {
            let _ = tokio::fs::remove_file(path).await;
        }
        Ok(stale)
    }

    pub(crate) async fn scan(&self) -> Result<PictureScan> {
        let mut scan = PictureScan::default();
        let mut entries = tokio::fs::read_dir(&self.pictures).await.internal("reading picture folder")?;
        while let Some(entry) = entries.next_entry().await.internal("reading picture folder")? {
            let file_name = entry.file_name();
            let Some(file_name) = file_name.to_str() else {
                scan.foreign.push(entry.path());
                continue;
            };
            if file_name.starts_with('.') {
                continue;
            }
            let stored = file_name
                .split_once('.')
                .and_then(|(stem, ext)| Some((stem.parse::<ImageHash>().ok()?, ext)))
                .filter(|(hash, ext)| file_name == format!("{hash}.{ext}") && !ext.contains('.'));
            match stored {
                Some((hash, ext)) => scan.stored.push((hash, ext.to_owned())),
                None => scan.foreign.push(entry.path()),
            }
        }
        Ok(scan)
    }

    pub(crate) async fn link_images_into(&self, dir: &Path) -> Result<()> {
        let stored = self.scan().await?.stored;
        let dir = dir.to_owned();
        let from: Vec<PathBuf> = stored.iter().map(|(hash, extension)| self.image_path(hash, extension)).collect();
        tokio::task::spawn_blocking(move || {
            std::fs::create_dir_all(&dir).internal("backing up the pictures")?;
            for from in from {
                let to = dir.join(from.file_name().expect("a picture path ends in its file name"));
                match std::fs::hard_link(&from, &to) {
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                    Err(e) if e.kind() == std::io::ErrorKind::CrossesDevices => {
                        std::fs::copy(&from, &to).internal("backing up the pictures")?;
                    }
                    Err(e) => return Err(e).internal("backing up the pictures"),
                    Ok(()) => {}
                }
            }
            Ok(())
        })
        .await
        .internal("backing up the pictures")?
    }

    pub(crate) async fn sync_pictures_dir(&self) {
        #[cfg(unix)]
        if self.flush
            && let Ok(dir) = tokio::fs::File::open(&self.pictures).await
        {
            let _ = dir.sync_all().await;
        }
    }
}

#[derive(Debug, Default)]
pub(crate) struct PictureScan {
    pub(crate) stored: Vec<(ImageHash, String)>,
    pub(crate) foreign: Vec<PathBuf>,
}

pub(crate) async fn is_older_than(entry: &tokio::fs::DirEntry, max_age: Duration) -> bool {
    let modified = entry.metadata().await.and_then(|m| m.modified());
    modified.is_ok_and(|at| SystemTime::now().duration_since(at).is_ok_and(|age| age > max_age))
}

fn sniff(head: &[u8]) -> Result<MediaType> {
    MediaType::from_bytes(head).map_err(|_| Error::UnsupportedMedia)
}

fn unique_name() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    format!("{}-{nanos}-{}.part", std::process::id(), COUNTER.fetch_add(1, Ordering::Relaxed))
}

pub(crate) struct Staged {
    pub(crate) hash: ImageHash,
    pub(crate) media_type: MediaType,
    temp: TempFile,
}

pub(crate) struct TempFile(PathBuf);

impl TempFile {
    pub(crate) fn at(path: PathBuf) -> Self {
        Self(path)
    }

    pub(crate) fn path(&self) -> &Path {
        &self.0
    }

    pub(crate) fn rename_to(self, target: &Path) -> std::io::Result<()> {
        std::fs::rename(&self.0, target)?;
        self.forget();
        Ok(())
    }

    fn forget(mut self) {
        self.0 = PathBuf::new();
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        if !self.0.as_os_str().is_empty() {
            let _ = std::fs::remove_file(&self.0);
        }
    }
}

pub(crate) fn replace_file(target: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let temp = TempFile(target.with_extension(unique_name()));
    std::fs::write(&temp.0, bytes)?;
    File::options().write(true).open(&temp.0)?.sync_all()?;
    temp.rename_to(target)
}

pub(crate) struct LockGuard {
    _file: File,
}

impl LockGuard {
    pub(crate) fn shared(path: &Path) -> Result<Self> {
        let file = open_lock_file(path)?;
        match file.try_lock_shared() {
            Ok(()) => Ok(Self { _file: file }),
            Err(TryLockError::WouldBlock) => Err(Error::LibraryInUse),
            Err(TryLockError::Error(e)) => Err(e).internal("locking library"),
        }
    }

    pub(crate) fn exclusive(path: &Path) -> Result<Self> {
        let file = open_lock_file(path)?;
        match file.try_lock() {
            Ok(()) => Ok(Self { _file: file }),
            Err(TryLockError::WouldBlock) => Err(Error::LibraryInUse),
            Err(TryLockError::Error(e)) => Err(e).internal("locking library"),
        }
    }

    /// Waits for its turn, then holds the lock alone. Opening a library takes it, so
    /// processes opening one together migrate it one at a time: SQLite has no
    /// migration lock of its own for sqlx to use.
    pub(crate) async fn serialize(path: PathBuf) -> Result<Self> {
        tokio::task::spawn_blocking(move || {
            let file = open_lock_file(&path)?;
            file.lock().internal("locking library")?;
            Ok(Self { _file: file })
        })
        .await
        .internal("locking library")?
    }
}

fn open_lock_file(path: &Path) -> Result<File> {
    OpenOptions::new().create(true).truncate(false).write(true).open(path).internal("opening lock file")
}
