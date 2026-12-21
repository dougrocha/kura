use std::{
    io::{BufRead, Seek},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use image::{AnimationDecoder, DynamicImage, ImageDecoder, ImageFormat, ImageReader, codecs::gif::GifDecoder};
use tokio::sync::Semaphore;

use crate::{
    error::{Error, InvalidInput, Result, ResultExt, unless_gone},
    model::{ImageHash, MediaType},
    store::files::{TempFile, is_older_than},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThumbSize {
    Grid,
    Preview,
}

impl ThumbSize {
    fn pixels(self) -> u32 {
        match self {
            Self::Grid => 256,
            Self::Preview => 1000,
        }
    }
}

impl std::str::FromStr for ThumbSize {
    type Err = InvalidInput;

    fn from_str(s: &str) -> Result<Self, InvalidInput> {
        match s {
            "grid" => Ok(Self::Grid),
            "preview" => Ok(Self::Preview),
            other => Err(InvalidInput::new("size", format!("'{other}' isn't grid or preview"))),
        }
    }
}

#[derive(Debug)]
pub struct Thumbnail {
    path: PathBuf,
    media_type: MediaType,
    file: tokio::fs::File,
}

impl Thumbnail {
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn media_type(&self) -> MediaType {
        self.media_type
    }

    pub fn into_file(self) -> tokio::fs::File {
        self.file
    }
}

pub(crate) struct Thumbs {
    dir: PathBuf,
    decoding: Arc<Semaphore>,
}

impl Thumbs {
    pub(crate) async fn open(dir: PathBuf) -> Result<Self> {
        tokio::fs::create_dir_all(&dir).await.internal("creating thumbnail cache")?;
        let at_once = std::thread::available_parallelism().map_or(1, usize::from).min(MAX_DECODED_AT_ONCE);
        let thumbs = Self { dir, decoding: Arc::new(Semaphore::new(at_once)) };
        let marker = thumbs.dir.join(CACHE_VERSION);
        if !tokio::fs::try_exists(&marker).await.unwrap_or(false) {
            thumbs.clear().await?;
            tokio::fs::write(&marker, b"").await.internal("marking thumbnail cache")?;
        }
        Ok(thumbs)
    }

    pub(crate) async fn get_or_create(&self, hash: &ImageHash, original: &Path, size: ThumbSize) -> Result<Thumbnail> {
        let px = size.pixels();
        for media_type in [MediaType::Png, MediaType::Jpeg] {
            let path = self.path(hash, px, media_type);
            if let Ok(file) = tokio::fs::File::open(&path).await {
                return Ok(Thumbnail { path, media_type, file });
            }
        }

        let slot = self.decoding.clone().acquire_owned().await.expect("the semaphore is never closed");
        let (of, original, dir) = (hash.clone(), original.to_path_buf(), self.dir.clone());
        let png_path = self.path(hash, px, MediaType::Png);
        let jpg_path = self.path(hash, px, MediaType::Jpeg);
        let made = tokio::task::spawn_blocking(move || -> Result<(PathBuf, MediaType, std::io::Result<()>)> {
            let _slot = slot;
            let picture = decode(&of, &original)?;
            let fits = picture.width() <= px && picture.height() <= px;
            let thumb = if fits { picture } else { picture.thumbnail(px, px) };

            let small = thumb.width().max(thumb.height()) <= SHOWN_ENLARGED;
            let (path, media_type, format, thumb) = if small && fits || thumb.color().has_alpha() {
                (png_path, MediaType::Png, ImageFormat::Png, thumb)
            } else {
                (jpg_path, MediaType::Jpeg, ImageFormat::Jpeg, thumb.to_rgb8().into())
            };

            std::fs::create_dir_all(dir).internal("creating thumbnail cache")?;
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let temp = TempFile::at(path.with_extension(format!(
                "{UNFINISHED}{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            )));
            thumb.save_with_format(temp.path(), format).internal("saving thumbnail")?;
            let saved = temp.rename_to(&path);
            Ok((path, media_type, saved))
        });
        let (path, media_type, saved) = made.await.internal("making thumbnail")??;
        match (tokio::fs::File::open(&path).await, saved) {
            (Ok(file), _) => Ok(Thumbnail { path, media_type, file }),
            (Err(e), Ok(())) | (Err(_), Err(e)) => Err(unless_gone(hash, "saving thumbnail", e)),
        }
    }

    pub(crate) async fn remove(&self, hash: &ImageHash) {
        let prefix = format!("{hash}-");
        let Ok(mut entries) = tokio::fs::read_dir(&self.dir).await else {
            return;
        };
        while let Ok(Some(entry)) = entries.next_entry().await {
            if entry.file_name().to_string_lossy().starts_with(&prefix) {
                let _ = tokio::fs::remove_file(entry.path()).await;
            }
        }
    }

    pub(crate) async fn files(&self, stale: Duration) -> Result<Vec<(Option<ImageHash>, PathBuf)>> {
        let mut files = Vec::new();
        let mut entries = tokio::fs::read_dir(&self.dir).await.internal("reading thumbnail cache")?;
        while let Some(entry) = entries.next_entry().await.internal("reading thumbnail cache")? {
            let file_name = entry.file_name();
            if file_name == CACHE_VERSION {
                continue;
            }
            if entry.path().extension().is_some_and(|e| e.to_string_lossy().starts_with(UNFINISHED)) {
                if is_older_than(&entry, stale).await {
                    files.push((None, entry.path()));
                }
                continue;
            }
            let hash =
                file_name.to_str().and_then(|n| n.split_once('-')).and_then(|(stem, _)| stem.parse::<ImageHash>().ok());
            files.push((hash, entry.path()));
        }
        Ok(files)
    }

    pub(crate) async fn clear(&self) -> Result<()> {
        let mut entries = tokio::fs::read_dir(&self.dir).await.internal("reading thumbnail cache")?;
        while let Some(entry) = entries.next_entry().await.internal("reading thumbnail cache")? {
            if entry.file_name() != CACHE_VERSION {
                let _ = tokio::fs::remove_file(entry.path()).await;
            }
        }
        Ok(())
    }

    fn path(&self, hash: &ImageHash, px: u32, media_type: MediaType) -> PathBuf {
        self.dir.join(format!("{hash}-{px}.{}", media_type.extension()))
    }
}

const SHOWN_ENLARGED: u32 = 256;
const CACHE_VERSION: &str = ".never-enlarged";
const UNFINISHED: &str = "tmp-";
const POSTER_SEARCH_FRAMES: u64 = 60;
const POSTER_SEARCH_PIXELS: u64 = 128 * 1024 * 1024;
const WELL_LIT_SPREAD: u32 = 160;
const MAX_DECODED_AT_ONCE: usize = 8;

fn undecodable(why: impl std::fmt::Display) -> Error {
    InvalidInput::new("image", format!("no thumbnail: {why}")).into()
}

fn decode(hash: &ImageHash, original: &Path) -> Result<DynamicImage> {
    let reader = ImageReader::open(original)
        .map_err(|e| unless_gone(hash, "opening image", e))?
        .with_guessed_format()
        .internal("reading image")?;
    match reader.format() {
        Some(ImageFormat::Gif) => gif_poster(reader.into_inner()),
        _ => reader.decode().map_err(undecodable),
    }
}

fn gif_poster(file: impl BufRead + Seek) -> Result<DynamicImage> {
    let mut decoder = GifDecoder::new(file).map_err(undecodable)?;
    decoder.set_limits(image::Limits::default()).map_err(undecodable)?;
    let (width, height) = decoder.dimensions();
    let pixels = u64::from(width) * u64::from(height);
    let searched = (POSTER_SEARCH_PIXELS / pixels.max(1)).clamp(1, POSTER_SEARCH_FRAMES);

    let mut best: Option<(u32, image::RgbaImage)> = None;
    for frame in decoder.into_frames().take(searched as usize) {
        let frame = match (frame, &best) {
            (Ok(frame), _) => frame.into_buffer(),
            (Err(_), Some(_)) => break,
            (Err(e), None) => return Err(undecodable(e)),
        };
        let spread = spread(&frame);
        if spread >= WELL_LIT_SPREAD {
            return Ok(frame.into());
        }
        if best.as_ref().is_none_or(|(most, _)| spread > *most) {
            best = Some((spread, frame));
        }
    }
    let (_, frame) = best.ok_or_else(|| InvalidInput::new("image", "the GIF has no frames"))?;
    Ok(frame.into())
}

fn spread(frame: &image::RgbaImage) -> u32 {
    let shades = frame.pixels().map(|p| {
        let [r, g, b, a] = p.0;
        (u32::from(r) * 299 + u32::from(g) * 587 + u32::from(b) * 114) / 1000 * u32::from(a) / 255
    });
    let (low, high) = shades.fold((u32::MAX, 0), |(low, high), shade| (low.min(shade), high.max(shade)));
    high.saturating_sub(low)
}
