use std::{fmt, path::Path, str::FromStr};

use hako::mime_type::MimeType;
use jiff::Timestamp;
use sha2::{Digest, Sha256};
use tokio::io::AsyncReadExt;

use crate::{
    caption::Reading,
    error::{Error, InvalidInput, Result},
};

pub type MediaType = MimeType;

const NAME_MAX_CHARS: usize = 200;
const TAG_MAX_CHARS: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ImageHash(String);

impl ImageHash {
    pub fn of_bytes(data: &[u8]) -> Self {
        Self::from_digest(Sha256::new_with_prefix(data))
    }

    pub async fn of_file(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref();
        let read_error =
            |e: std::io::Error| Error::ReadSource { what: format!("'{}'", path.display()), reason: e.to_string() };
        let mut file = tokio::fs::File::open(path).await.map_err(read_error)?;
        let mut hasher = Sha256::new();
        let mut buf = vec![0; 64 * 1024];
        loop {
            let n = file.read(&mut buf).await.map_err(read_error)?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        Ok(Self::from_digest(hasher))
    }

    pub(crate) fn from_digest(hasher: Sha256) -> Self {
        Self(crate::hex::encode(hasher.finalize()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub(crate) fn from_row(s: String) -> Self {
        Self(s)
    }

    fn is_hash_shaped(s: &str) -> bool {
        s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
    }
}

impl FromStr for ImageHash {
    type Err = InvalidInput;

    fn from_str(s: &str) -> Result<Self, InvalidInput> {
        if Self::is_hash_shaped(s) {
            Ok(Self(s.to_ascii_lowercase()))
        } else {
            Err(InvalidInput::new("hash", "expected 64 hex characters"))
        }
    }
}

impl fmt::Display for ImageHash {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ImageName(String);

impl ImageName {
    pub fn parse(s: &str) -> Result<Self, InvalidInput> {
        let s = clean_text(s, "name", NAME_MAX_CHARS)?;
        if ImageHash::is_hash_shaped(&s) {
            return Err(InvalidInput::new("name", "can't look like an image hash"));
        }
        Ok(Self(s))
    }

    pub(crate) fn slug_from_hint(hint: Option<&str>) -> Self {
        let last_segment = hint
            .unwrap_or_default()
            .split(['?', '#'])
            .next()
            .unwrap_or_default()
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or_default();
        let stem = last_segment.split('.').next().unwrap_or_default();
        let slug: String = stem
            .chars()
            .map(|c| if c.is_alphanumeric() { c.to_ascii_lowercase() } else { '-' })
            .collect::<String>()
            .split('-')
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join("-");
        let slug: String = slug.chars().take(NAME_MAX_CHARS).collect();

        Self::parse(&slug).unwrap_or_else(|_| Self("image".to_owned()))
    }

    pub(crate) fn with_hash_suffix(&self, hash: &ImageHash, len: usize) -> Self {
        let suffix = format!("-{}", &hash.as_str()[..len.min(64)]);
        let keep = NAME_MAX_CHARS - suffix.len();
        let base: String = self.0.chars().take(keep).collect();
        Self(format!("{base}{suffix}"))
    }

    pub(crate) fn parked(hash: &ImageHash) -> Self {
        Self(format!("\u{1}{hash}"))
    }

    pub(crate) fn is_parked(&self) -> bool {
        self.0.starts_with('\u{1}')
    }

    pub(crate) fn hash_suffix_base(&self, hash: &ImageHash) -> Option<Self> {
        [6, 12, 64].into_iter().find_map(|len| {
            let at = self.0.rfind(&format!("-{}", &hash.as_str()[..len]))?;
            (at > 0).then(|| Self(self.0[..at].to_owned()))
        })
    }

    pub(crate) fn with_suffix(&self, n: u32) -> Self {
        let suffix = format!("-{n}");
        let keep = NAME_MAX_CHARS - suffix.len();
        let base: String = self.0.chars().take(keep).collect();
        Self(format!("{base}{suffix}"))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub(crate) fn from_row(s: String) -> Self {
        Self(s)
    }
}

impl FromStr for ImageName {
    type Err = InvalidInput;

    fn from_str(s: &str) -> Result<Self, InvalidInput> {
        Self::parse(s)
    }
}

impl fmt::Display for ImageName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Tag(String);

impl Tag {
    pub fn parse(s: &str) -> Result<Self, InvalidInput> {
        let s = clean_text(s, "tag", TAG_MAX_CHARS)?;
        if s.contains(',') {
            return Err(InvalidInput::new("tag", "can't contain commas"));
        }
        if s.to_ascii_lowercase().starts_with("zz-kura-sync-") {
            return Err(InvalidInput::new("tag", "can't start with zz-kura-sync-"));
        }
        Ok(Self(s))
    }

    pub fn parse_list(s: &str) -> Result<Vec<Self>, InvalidInput> {
        s.split(',').filter(|t| !t.trim().is_empty()).map(Self::parse).collect()
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub(crate) fn from_row(s: String) -> Self {
        Self(s)
    }
}

impl FromStr for Tag {
    type Err = InvalidInput;

    fn from_str(s: &str) -> Result<Self, InvalidInput> {
        Self::parse(s)
    }
}

impl fmt::Display for Tag {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

fn clean_text(s: &str, field: &'static str, max_chars: usize) -> Result<String, InvalidInput> {
    let s = s.trim();
    if s.is_empty() {
        return Err(InvalidInput::new(field, "can't be empty"));
    }
    if s.chars().any(char::is_control) {
        return Err(InvalidInput::new(field, "can't contain control characters"));
    }
    if s.chars().count() > max_chars {
        return Err(InvalidInput::new(field, format!("can't be longer than {max_chars} characters")));
    }
    Ok(s.to_owned())
}

pub fn parse_created_at(s: &str) -> Result<Timestamp, InvalidInput> {
    const FIELD: &str = "created_at";
    let s = s.trim();
    let at = s
        .parse::<Timestamp>()
        .or_else(|_| {
            jiff::civil::DateTime::strptime("%Y-%m-%d %H:%M:%S", s)
                .and_then(|civil| civil.to_zoned(jiff::tz::TimeZone::UTC))
                .map(|zoned| zoned.timestamp())
        })
        .map_err(|_| {
            InvalidInput::new(FIELD, "must be RFC 3339 (2026-05-14T00:29:43Z) or 'YYYY-MM-DD HH:MM:SS' in UTC")
        })?;
    if at > Timestamp::now() {
        return Err(InvalidInput::new(FIELD, "can't be in the future"));
    }
    Ok(at)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImageRef {
    Hash(ImageHash),
    Name(ImageName),
}

impl FromStr for ImageRef {
    type Err = InvalidInput;

    fn from_str(s: &str) -> Result<Self, InvalidInput> {
        match s.trim().parse::<ImageHash>() {
            Ok(hash) => Ok(Self::Hash(hash)),
            Err(_) => ImageName::parse(s).map(Self::Name),
        }
    }
}

impl From<ImageHash> for ImageRef {
    fn from(h: ImageHash) -> Self {
        Self::Hash(h)
    }
}

impl From<&ImageHash> for ImageRef {
    fn from(h: &ImageHash) -> Self {
        Self::Hash(h.clone())
    }
}

impl From<ImageName> for ImageRef {
    fn from(n: ImageName) -> Self {
        Self::Name(n)
    }
}

impl From<&Self> for ImageRef {
    fn from(r: &Self) -> Self {
        r.clone()
    }
}

impl From<&Image> for ImageRef {
    fn from(image: &Image) -> Self {
        Self::Hash(image.hash.clone())
    }
}

impl fmt::Display for ImageRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Hash(h) => h.fmt(f),
            Self::Name(n) => n.fmt(f),
        }
    }
}

macro_rules! serde_as_text {
    ($type:ty) => {
        impl serde::Serialize for $type {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.as_str())
            }
        }

        impl<'de> serde::Deserialize<'de> for $type {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let s = <std::borrow::Cow<'de, str>>::deserialize(deserializer)?;
                s.parse().map_err(serde::de::Error::custom)
            }
        }
    };
}

serde_as_text!(ImageHash);
serde_as_text!(ImageName);

impl serde::Serialize for Tag {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> serde::Deserialize<'de> for Tag {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let s = <std::borrow::Cow<'de, str>>::deserialize(deserializer)?;
        // Carrier tags travel inside docs. User input still goes through parse(), which rejects the prefix.
        if s.to_ascii_lowercase().starts_with("zz-kura-sync-") {
            let cleaned = clean_text(&s, "tag", TAG_MAX_CHARS).map_err(serde::de::Error::custom)?;
            if cleaned.contains(',') {
                return Err(serde::de::Error::custom("invalid tag: can't contain commas"));
            }
            return Ok(Self(cleaned));
        }
        s.parse().map_err(serde::de::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Image {
    pub(crate) hash: ImageHash,
    pub(crate) name: ImageName,
    pub(crate) extension: String,
    pub(crate) created_at: Timestamp,
    pub(crate) tags: Vec<Tag>,
    pub(crate) reading: Option<Reading>,
}

impl Image {
    pub fn hash(&self) -> &ImageHash {
        &self.hash
    }

    pub fn name(&self) -> &ImageName {
        &self.name
    }

    pub fn media_type(&self) -> Option<MediaType> {
        MediaType::from_extension(&self.extension).ok()
    }

    pub fn created_at(&self) -> Timestamp {
        self.created_at
    }

    pub fn tags(&self) -> &[Tag] {
        &self.tags
    }

    pub fn caption(&self) -> Option<&Reading> {
        self.reading.as_ref()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TagCount {
    pub tag: Tag,
    pub count: u64,
}

#[derive(Debug, Clone, Default)]
#[non_exhaustive]
pub struct ImageFilter {
    pub(crate) tag: Option<Tag>,
}

impl ImageFilter {
    pub fn all() -> Self {
        Self::default()
    }

    pub fn tag(mut self, tag: Tag) -> Self {
        self.tag = Some(tag);
        self
    }
}

#[derive(Debug, Clone)]
pub enum NewName {
    Exactly(ImageName),
    FromSource,
}

impl From<ImageName> for NewName {
    fn from(n: ImageName) -> Self {
        Self::Exactly(n)
    }
}

impl From<Option<ImageName>> for NewName {
    fn from(n: Option<ImageName>) -> Self {
        n.map_or(Self::FromSource, Self::Exactly)
    }
}

#[derive(Debug, Clone)]
#[must_use]
pub enum Added {
    Created(Image),
    Existing(Image),
}

impl Added {
    pub fn image(&self) -> &Image {
        match self {
            Self::Created(i) | Self::Existing(i) => i,
        }
    }

    pub fn into_image(self) -> Image {
        match self {
            Self::Created(i) | Self::Existing(i) => i,
        }
    }

    pub fn is_created(&self) -> bool {
        matches!(self, Self::Created(_))
    }
}

#[derive(Debug, Clone)]
#[must_use]
pub struct Edited {
    pub image: Image,
    pub changed: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refs_are_never_ambiguous() {
        let hash = "a".repeat(64);
        assert!(matches!(hash.parse::<ImageRef>(), Ok(ImageRef::Hash(_))));
        assert!(matches!("Grumpy Cat".parse::<ImageRef>(), Ok(ImageRef::Name(_))));
        assert!(ImageName::parse(&hash).is_err());
        assert!("".parse::<ImageRef>().is_err());
    }

    #[test]
    fn a_user_tag_cannot_use_the_sync_carrier_prefix() {
        assert!(Tag::parse("zz-kura-sync-deadbeef").is_err());
        assert!(Tag::parse("ZZ-KURA-SYNC-deadbeef").is_err());
        assert!(Tag::parse("funny").is_ok());
    }
}
