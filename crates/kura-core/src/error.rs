use std::fmt;

use crate::model::{ImageHash, ImageName, ImageRef};

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum Error {
    #[error("no image matches '{0}'")]
    NotFound(ImageRef),

    #[error("an image named '{0}' already exists")]
    NameTaken(ImageName),

    #[error("more than one trashed image is named '{0}'")]
    AmbiguousTrash(ImageName),

    #[error(transparent)]
    Invalid(#[from] InvalidInput),

    #[error("not a supported image (png, jpeg, gif or webp)")]
    UnsupportedMedia,

    #[error("image is larger than the {limit}-byte limit")]
    TooLarge { limit: u64 },

    #[error("could not read {what}: {reason}")]
    ReadSource { what: String, reason: String },

    #[error("could not fetch {url}: {reason}")]
    Fetch { url: String, reason: FetchFailure },

    #[error("sync failed: {0}")]
    Sync(String),

    /// The other device refused a pull because the two hold different edits from the
    /// same device, after one was restored from a backup or copied. Unlike
    /// [`Error::Sync`], a retry that claims less of that device's history can succeed.
    #[error("sync failed: {0}")]
    HistoryDiverged(String),

    /// The other device couldn't be connected to at all: nothing is listening
    /// at its address, or the network is down. Unlike [`Error::Sync`], looking
    /// for it elsewhere might help.
    #[error("sync failed: {0}")]
    Unreachable(String),

    /// The other device answered a sync request with a refusal, such as a
    /// pairing link that was closed. `message` is its own text for a person.
    #[error("{message}")]
    Refused { message: String },

    #[error("the library is open in another process")]
    LibraryInUse,

    #[error("{0}")]
    Setup(String),

    #[error("internal error")]
    Internal(#[source] Internal),
}

/// Why syncing with a device failed, in terms of what the owner can do about it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Problem {
    /// It can't be reached right now. Nothing to do but wait.
    Offline,
    /// It says the two aren't paired.
    Refused,
    /// The two hold different edits from the same device.
    Diverged,
    Other,
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    NotFound,
    Conflict,
    Invalid,
    TooLarge,
    Unsupported,
    Forbidden,
    Upstream,
    Busy,
    Internal,
}

impl Error {
    pub fn kind(&self) -> ErrorKind {
        match self {
            Self::NotFound(_) => ErrorKind::NotFound,
            Self::NameTaken(_) | Self::AmbiguousTrash(_) | Self::Refused { .. } => ErrorKind::Conflict,
            Self::Invalid(_) | Self::ReadSource { .. } => ErrorKind::Invalid,
            Self::UnsupportedMedia => ErrorKind::Unsupported,
            Self::TooLarge { .. } => ErrorKind::TooLarge,
            Self::Fetch { reason: FetchFailure::Forbidden, .. } => ErrorKind::Forbidden,
            Self::Fetch { .. } | Self::Sync(_) | Self::HistoryDiverged(_) | Self::Unreachable(_) => ErrorKind::Upstream,
            Self::LibraryInUse => ErrorKind::Busy,
            Self::Setup(_) | Self::Internal(_) => ErrorKind::Internal,
        }
    }

    pub fn sync_reason(&self) -> Option<&str> {
        match self {
            Self::Sync(why) | Self::HistoryDiverged(why) | Self::Unreachable(why) => Some(why),
            _ => None,
        }
    }

    /// What a sync failure means for the person: whether to wait, or to act.
    pub fn problem(&self) -> Problem {
        match self {
            Self::Unreachable(_) => Problem::Offline,
            Self::Refused { .. } => Problem::Refused,
            Self::HistoryDiverged(_) => Problem::Diverged,
            _ => Problem::Other,
        }
    }

    pub fn is_unreachable(&self) -> bool {
        matches!(self, Self::Unreachable(_))
    }

    pub fn code(&self) -> &'static str {
        match self {
            Self::NotFound(_) => "not_found",
            Self::NameTaken(_) => "name_taken",
            Self::AmbiguousTrash(_) => "ambiguous_trash",
            Self::Invalid(_) => "invalid_input",
            Self::UnsupportedMedia => "unsupported_media",
            Self::TooLarge { .. } => "too_large",
            Self::ReadSource { .. } => "unreadable_source",
            Self::Fetch { reason: FetchFailure::Forbidden, .. } => "fetch_forbidden",
            Self::Fetch { .. } => "fetch_failed",
            Self::Sync(_) => "sync_failed",
            Self::Unreachable(_) => "unreachable",
            Self::HistoryDiverged(_) => "history_diverged",
            Self::Refused { .. } => "refused",
            Self::LibraryInUse => "library_in_use",
            Self::Setup(_) | Self::Internal(_) => "internal",
        }
    }
}

#[derive(Debug, Clone, thiserror::Error)]
#[error("invalid {field}: {reason}")]
pub struct InvalidInput {
    pub field: &'static str,
    pub reason: String,
}

impl InvalidInput {
    pub(crate) fn new(field: &'static str, reason: impl Into<String>) -> Self {
        Self { field, reason: reason.into() }
    }
}

#[derive(Debug, Clone)]
pub enum FetchFailure {
    Forbidden,
    Timeout,
    Status(u16),
    Network(String),
}

impl fmt::Display for FetchFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Forbidden => f.write_str("destination is not a public address"),
            Self::Timeout => f.write_str("timed out"),
            Self::Status(code) => write!(f, "HTTP {code}"),
            Self::Network(msg) => f.write_str(msg),
        }
    }
}

pub struct Internal {
    context: &'static str,
    source: Box<dyn std::error::Error + Send + Sync>,
}

impl fmt::Debug for Internal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {:?}", self.context, self.source)
    }
}

impl fmt::Display for Internal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.context, self.source)
    }
}

impl std::error::Error for Internal {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(&*self.source)
    }
}

pub fn internal(context: &'static str, source: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> Error {
    Error::Internal(Internal { context, source: source.into() })
}

pub(crate) fn unless_gone(hash: &ImageHash, context: &'static str, e: std::io::Error) -> Error {
    match e.kind() {
        std::io::ErrorKind::NotFound => Error::NotFound(hash.into()),
        _ => internal(context, e),
    }
}

pub(crate) trait ResultExt<T> {
    fn internal(self, context: &'static str) -> Result<T>;
}

impl<T, E: std::error::Error + Send + Sync + 'static> ResultExt<T> for Result<T, E> {
    fn internal(self, context: &'static str) -> Result<T> {
        self.map_err(|e| internal(context, e))
    }
}
