use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};

use image::{AnimationDecoder, DynamicImage, ImageFormat, ImageReader, codecs::gif::GifDecoder};

use crate::{
    error::{InvalidInput, Result, ResultExt},
    model::{ImageHash, MediaType},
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

#[derive(Debug, Clone)]
pub struct Thumbnail {
    path: PathBuf,
    media_type: MediaType,
}

impl Thumbnail {
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn media_type(&self) -> MediaType {
        self.media_type
    }

    pub async fn open(&self) -> Result<tokio::fs::File> {
        tokio::fs::File::open(&self.path).await.internal("opening thumbnail")
    }
}

pub(crate) struct Thumbs {
    dir: PathBuf,
}

impl Thumbs {
    pub(crate) async fn open(dir: PathBuf) -> Result<Self> {
        tokio::fs::create_dir_all(&dir).await.internal("creating thumbnail cache")?;
        let thumbs = Self { dir };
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
            if tokio::fs::try_exists(&path).await.unwrap_or(false) {
                return Ok(Thumbnail { path, media_type });
            }
        }

        let original = original.to_path_buf();
        let png_path = self.path(hash, px, MediaType::Png);
        let jpg_path = self.path(hash, px, MediaType::Jpeg);
        tokio::task::spawn_blocking(move || -> Result<Thumbnail> {
            let reader = ImageReader::open(&original)
                .internal("opening image")?
                .with_guessed_format()
                .internal("reading image")?;
            let image = match reader.format() {
                Some(ImageFormat::Gif) => gif_poster(&original)?,
                _ => reader.decode().internal("decoding image")?,
            };
            let thumb = image.thumbnail(px, px);

            let (path, media_type, format, thumb) = if thumb.color().has_alpha() {
                (png_path, MediaType::Png, ImageFormat::Png, thumb)
            } else {
                (jpg_path, MediaType::Jpeg, ImageFormat::Jpeg, thumb.to_rgb8().into())
            };

            static NEXT: AtomicU64 = AtomicU64::new(0);
            let temp =
                path.with_extension(format!("tmp-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
            thumb.save_with_format(&temp, format).internal("saving thumbnail")?;
            std::fs::rename(&temp, &path).internal("saving thumbnail")?;
            Ok(Thumbnail { path, media_type })
        })
        .await
        .internal("making thumbnail")?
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

    pub(crate) async fn files(&self) -> Result<Vec<(Option<ImageHash>, PathBuf)>> {
        let mut files = Vec::new();
        let mut entries = tokio::fs::read_dir(&self.dir).await.internal("reading thumbnail cache")?;
        while let Some(entry) = entries.next_entry().await.internal("reading thumbnail cache")? {
            let file_name = entry.file_name();
            if file_name == CACHE_VERSION {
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

const CACHE_VERSION: &str = ".gif-posters";
const POSTER_SEARCH_FRAMES: usize = 60;
const WELL_LIT_SPREAD: u32 = 160;

fn gif_poster(path: &Path) -> Result<DynamicImage> {
    let file = std::io::BufReader::new(std::fs::File::open(path).internal("opening image")?);
    let frames = GifDecoder::new(file)
        .internal("decoding image")?
        .into_frames()
        .take(POSTER_SEARCH_FRAMES)
        .map_while(Result::ok)
        .map(image::Frame::into_buffer);
    let mut best: Option<(u32, image::RgbaImage)> = None;
    for frame in frames {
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
