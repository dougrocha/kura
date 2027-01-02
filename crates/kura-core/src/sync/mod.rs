mod doc;
mod marker;
mod project;
pub(crate) mod record;
mod session;

use std::future::Future;

use scuttle_sync::{Op, ReplicaId, VersionVector};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

pub(crate) use doc::{CaptionValue, Edit, ImageDoc, SafeExtension};
pub(crate) use marker::Marks;
pub(crate) use record::record_local;

use crate::{
    error::{Error, Result, ResultExt},
    model::ImageHash,
    source::Source,
};

pub(crate) const PROTOCOL: u32 = 1;

/// An edit as it travels and is stored: JSON, kept byte for byte, so a relayed copy
/// compares equal to the original and a kind this version can't read still passes on.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(transparent)]
pub struct RawEdit(Box<RawValue>);

impl PartialEq for RawEdit {
    fn eq(&self, other: &Self) -> bool {
        self.0.get() == other.0.get()
    }
}

impl scuttle_sync::Body for RawEdit {
    fn bytes(&self) -> std::borrow::Cow<'_, [u8]> {
        std::borrow::Cow::Borrowed(self.0.get().as_bytes())
    }
}

impl RawEdit {
    pub(crate) fn new(edit: &Edit) -> Result<Self> {
        Self::with_version(edit, None)
    }

    pub(crate) fn with_version(edit: &Edit, version: Option<scuttle_sync::Stamp>) -> Result<Self> {
        let mut value = serde_json::to_value(edit).internal("encoding edit")?;
        if let (Some(version), Some(object)) = (version, value.as_object_mut()) {
            object.insert("version".into(), serde_json::json!(version.to_string()));
        }
        let json = serde_json::to_string(&value).internal("encoding edit")?;
        Ok(Self(RawValue::from_string(json).internal("encoding edit")?))
    }

    pub(crate) fn version(&self) -> Option<scuttle_sync::Stamp> {
        serde_json::from_str::<serde_json::Value>(self.0.get())
            .ok()
            .and_then(|value| value.get("version")?.as_str()?.parse().ok())
    }

    pub(crate) fn from_stored(json: String) -> Result<Self> {
        Ok(Self(RawValue::from_string(json).internal("decoding stored edit")?))
    }

    pub(crate) fn get(&self) -> &str {
        self.0.get()
    }

    pub(crate) fn parse(&self) -> Option<Edit> {
        serde_json::from_str::<Edit>(self.0.get()).ok().filter(Edit::is_valid)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Hello {
    pub protocol: u32,
    pub replica: ReplicaId,
    pub vector: VersionVector,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PullReply {
    Ops { ops: Vec<Op<RawEdit>>, complete: bool },
    Snapshot(Snapshot),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Snapshot {
    vector: VersionVector,
    docs: Vec<(ImageHash, ImageDoc)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    next: Option<ImageHash>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotCursor {
    #[serde(default)]
    pub after: Option<ImageHash>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PullRequest {
    pub have: VersionVector,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot_after: Option<SnapshotCursor>,
}

pub trait Peer: Sync {
    fn hello(&self) -> impl Future<Output = Result<Hello>> + Send;

    fn pull(
        &self,
        have: &VersionVector,
        limit: usize,
        cursor: Option<&SnapshotCursor>,
    ) -> impl Future<Output = Result<PullReply>> + Send;

    fn file(&self, hash: &ImageHash) -> impl Future<Output = Result<Option<Source>>> + Send;
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct PullReport {
    pub applied: usize,
    pub skipped: usize,
    pub files: usize,
    pub snapshot: bool,
    /// The peer showed this library was restored or copied, so it now syncs as a new device.
    pub reborn: bool,
    /// Devices whose history this library gave up for the peer's, in a repair.
    pub repaired: Vec<ReplicaId>,
    /// Values only a cut fork had written, re-sent as edits from this library.
    pub reasserted: usize,
}

#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct SyncStatus {
    pub replica: ReplicaId,
    pub vector: VersionVector,
    pub ops_held: usize,
    pub peers: usize,
}

pub(crate) fn sync_error(err: impl std::fmt::Display) -> Error {
    Error::Sync(err.to_string())
}
