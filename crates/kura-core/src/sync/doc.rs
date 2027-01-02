use std::collections::{BTreeMap, BTreeSet};

use jiff::Timestamp;
use scuttle_sync::{Lww, LwwSet, Merge, ReplicaId, Stamp};
use serde::{Deserialize, Serialize};

use crate::{
    caption::{CaptionSource, CaptionText, Engine, Outcome},
    model::{ImageHash, ImageName, MediaType, Tag},
};

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct CaptionValue {
    pub(crate) text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) engine: Option<String>,
}

impl CaptionValue {
    pub(crate) fn new(outcome: &Outcome, engine: Option<&Engine>) -> Self {
        Self { text: outcome.text().to_owned(), engine: engine.map(|e| e.as_str().to_owned()) }
    }

    pub(crate) fn repaired(self, source: CaptionSource) -> Option<Self> {
        let text = CaptionText::normalize(&self.text).text().to_owned();
        let engine = match source {
            CaptionSource::Ocr => Some(Engine::parse(&self.engine?.to_ascii_lowercase()).ok()?.as_str().to_owned()),
            CaptionSource::Manual => None,
        };
        let value = Self { text, engine };
        value.is_valid(source).then_some(value)
    }

    fn is_valid(&self, source: CaptionSource) -> bool {
        let normalized = CaptionText::normalize(&self.text).text() == self.text;
        let engine_ok = match (source, &self.engine) {
            (CaptionSource::Ocr, Some(engine)) => Engine::parse(engine).is_ok(),
            (CaptionSource::Manual, None) => true,
            _ => false,
        };
        normalized && engine_ok
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(transparent)]
pub(crate) struct SafeExtension(String);

impl SafeExtension {
    pub(crate) fn parse(extension: &str) -> Option<Self> {
        let safe = MediaType::from_extension(extension).is_ok()
            || (1..=8).contains(&extension.len())
                && extension.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit());
        safe.then(|| Self(extension.to_owned()))
    }

    pub(crate) fn of(media_type: MediaType) -> Self {
        Self(media_type.extension().to_owned())
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

impl<'de> Deserialize<'de> for SafeExtension {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = <std::borrow::Cow<'de, str>>::deserialize(deserializer)?;
        Self::parse(&raw).ok_or_else(|| serde::de::Error::custom(format!("'{raw}' isn't a safe file extension")))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct Fixed {
    pub(crate) created_at: Timestamp,
    pub(crate) extension: SafeExtension,
}

impl Merge for Fixed {
    fn merge_from(&mut self, other: &Self) -> bool {
        let earlier = other < self;
        if earlier {
            *self = other.clone();
        }
        earlier
    }
}

/// Tombstone tags that carry version sets through devices that drop unknown doc fields.
const COMPAT_PREFIX: &str = "zz-kura-sync-";
const COMPAT_CHUNK: usize = 20;
const COMPAT_FORMAT: u8 = 1;
const COMPAT_GEN: usize = 8;
const COMPAT_INDEX: usize = 4;
const COMPAT_SUM: usize = 8;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct ImageDoc {
    pub(crate) fixed: Option<Fixed>,
    pub(crate) present: Option<Lww<bool>>,
    pub(crate) name: Option<Lww<ImageName>>,
    pub(crate) tags: LwwSet<Tag>,
    pub(crate) ocr: Option<Lww<Option<CaptionValue>>>,
    pub(crate) manual: Option<Lww<Option<CaptionValue>>>,
    /// Every user-visible version stamp this image has ever had, including ones
    /// that lost a last-writer-wins field merge. A delete can only hide stamps
    /// that are in this set and were observed by the deleting device.
    pub(crate) versions: BTreeSet<Stamp>,
    /// Version stamps removed by a delete or a purge.
    pub(crate) removed: BTreeSet<Stamp>,
    /// Set when trash is emptied. A later live version still brings the image back.
    pub(crate) purged: Option<Lww<bool>>,
    /// Carrier tags were present but no generation decoded. Not written to disk.
    compat_broken: bool,
}

#[derive(Serialize, Deserialize)]
struct ImageDocWire {
    #[serde(default)]
    fixed: Option<Fixed>,
    #[serde(default)]
    present: Option<Lww<bool>>,
    #[serde(default)]
    name: Option<Lww<ImageName>>,
    #[serde(default)]
    tags: LwwSet<Tag>,
    #[serde(default)]
    ocr: Option<Lww<Option<CaptionValue>>>,
    #[serde(default)]
    manual: Option<Lww<Option<CaptionValue>>>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    versions: BTreeSet<Stamp>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    removed: BTreeSet<Stamp>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    purged: Option<Lww<bool>>,
}

impl ImageDoc {
    /// JSON for the local database. Carriers are only needed on the wire, and
    /// rewriting them on every local edit made rename history superlinear.
    pub(crate) fn stored_json(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string(&self.wire())
    }

    fn wire(&self) -> ImageDocWire {
        ImageDocWire {
            fixed: self.fixed.clone(),
            present: self.present.clone(),
            name: self.name.clone(),
            tags: self.tags.clone(),
            ocr: self.ocr.clone(),
            manual: self.manual.clone(),
            versions: self.versions.clone(),
            removed: self.removed.clone(),
            purged: self.purged.clone(),
        }
    }
}

impl Serialize for ImageDoc {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut wire = self.clone();
        if !wire.pack_compat() {
            return Err(serde::ser::Error::custom("the version carrier does not fit in its tags"));
        }
        wire.wire().serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for ImageDoc {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let wire = ImageDocWire::deserialize(deserializer)?;
        let mut doc = Self {
            fixed: wire.fixed,
            present: wire.present,
            name: wire.name,
            tags: wire.tags,
            ocr: wire.ocr,
            manual: wire.manual,
            versions: wire.versions,
            removed: wire.removed,
            purged: wire.purged,
            compat_broken: false,
        };
        doc.unpack_compat();
        Ok(doc)
    }
}

impl Merge for ImageDoc {
    fn merge_from(&mut self, other: &Self) -> bool {
        self.unpack_compat();
        self.normalize();
        let mut incoming = other.clone();
        incoming.unpack_compat();
        incoming.normalize();
        let fixed = self.fixed.merge_from(&incoming.fixed);
        let present = self.present.merge_from(&incoming.present);
        let name = self.name.merge_from(&incoming.name);
        let tags = self.tags.merge_from(&incoming.tags);
        let ocr = self.ocr.merge_from(&incoming.ocr);
        let manual = self.manual.merge_from(&incoming.manual);
        let versions = union_set(&mut self.versions, &incoming.versions);
        let removed = union_set(&mut self.removed, &incoming.removed);
        let purged = self.purged.merge_from(&incoming.purged);
        let changed = fixed | present | name | tags | ocr | manual | versions | removed | purged;
        self.unpack_compat();
        self.normalize();
        changed
    }
}

/// A carrier is only a tag that matches the exact lowercase format.
/// Uppercase `ZZ-KURA-SYNC-` and other prefix lookalikes are ordinary tags.
pub(crate) fn is_compat_tag(tag: &Tag) -> bool {
    parse_carrier(tag.as_str()).is_some()
}

#[derive(Clone)]
struct CarrierChunk {
    generation: String,
    index: u16,
    count: u16,
    checksum: String,
    chunk: String,
}

fn parse_carrier(tag: &str) -> Option<CarrierChunk> {
    let rest = tag.strip_prefix(COMPAT_PREFIX)?;
    let mut parts = rest.splitn(5, '-');
    let generation = parts.next()?;
    let index = parts.next()?;
    let count = parts.next()?;
    let checksum = parts.next()?;
    let chunk = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    if !fixed_hex(generation, COMPAT_GEN) || !fixed_hex(index, COMPAT_INDEX) || !fixed_hex(count, COMPAT_INDEX) {
        return None;
    }
    if !fixed_hex(checksum, COMPAT_SUM) {
        return None;
    }
    if chunk.is_empty() || chunk.len() > COMPAT_CHUNK || chunk.len() % 2 != 0 || !lower_hex(chunk) {
        return None;
    }
    let index = u16::from_str_radix(index, 16).ok()?;
    let count = u16::from_str_radix(count, 16).ok()?;
    if count == 0 || index >= count {
        return None;
    }
    Some(CarrierChunk {
        generation: generation.to_owned(),
        index,
        count,
        checksum: checksum.to_owned(),
        chunk: chunk.to_owned(),
    })
}

fn fixed_hex(text: &str, len: usize) -> bool {
    text.len() == len && lower_hex(text)
}

fn lower_hex(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn digest8(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    crate::hex::encode(Sha256::digest(bytes))[..8].to_owned()
}

fn stamp_bytes(stamp: Stamp) -> [u8; 44] {
    let mut out = [0; 44];
    out[..8].copy_from_slice(&stamp.wall_ms().to_be_bytes());
    out[8..12].copy_from_slice(&stamp.counter().to_be_bytes());
    out[12..].copy_from_slice(stamp.replica().as_bytes());
    out
}

fn read_stamp(bytes: &[u8]) -> Option<Stamp> {
    let wall = u64::from_be_bytes(bytes.get(..8)?.try_into().ok()?);
    let counter = u32::from_be_bytes(bytes.get(8..12)?.try_into().ok()?);
    let replica = ReplicaId::from_bytes(bytes.get(12..44)?.try_into().ok()?);
    Some(Stamp::new(wall, counter, replica))
}

fn encode_compat(versions: &BTreeSet<Stamp>, removed: &BTreeSet<Stamp>, purged: Option<Stamp>) -> Option<Vec<u8>> {
    let mut out = vec![COMPAT_FORMAT];
    write_stamps(&mut out, versions)?;
    write_stamps(&mut out, removed)?;
    match purged {
        Some(stamp) => {
            out.push(1);
            out.extend(stamp_bytes(stamp));
        }
        None => out.push(0),
    }
    Some(out)
}

fn write_stamps(out: &mut Vec<u8>, stamps: &BTreeSet<Stamp>) -> Option<()> {
    let len = u32::try_from(stamps.len()).ok()?;
    out.extend(len.to_be_bytes());
    for stamp in stamps {
        out.extend(stamp_bytes(*stamp));
    }
    Some(())
}

fn decode_compat(bytes: &[u8]) -> Option<(BTreeSet<Stamp>, BTreeSet<Stamp>, Option<Stamp>)> {
    let mut rest = bytes;
    if rest.first().copied()? != COMPAT_FORMAT {
        return None;
    }
    rest = rest.get(1..)?;
    let versions = read_stamps(&mut rest)?;
    let removed = read_stamps(&mut rest)?;
    let flag = *rest.first()?;
    rest = rest.get(1..)?;
    let purged = match flag {
        0 => None,
        1 => {
            let stamp = read_stamp(rest)?;
            rest = rest.get(44..)?;
            Some(stamp)
        }
        _ => return None,
    };
    rest.is_empty().then_some((versions, removed, purged))
}

fn read_stamps(rest: &mut &[u8]) -> Option<BTreeSet<Stamp>> {
    let len = u32::from_be_bytes(rest.get(..4)?.try_into().ok()?) as usize;
    *rest = rest.get(4..)?;
    let mut stamps = BTreeSet::new();
    for _ in 0..len {
        stamps.insert(read_stamp(rest)?);
        *rest = rest.get(44..)?;
    }
    Some(stamps)
}

fn decode_generation(chunks: &[CarrierChunk]) -> Option<(BTreeSet<Stamp>, BTreeSet<Stamp>, Option<Stamp>)> {
    let count = chunks.first()?.count;
    let checksum = chunks.first()?.checksum.clone();
    if count == 0 || chunks.len() != usize::from(count) {
        return None;
    }
    if chunks.iter().any(|chunk| chunk.count != count || chunk.checksum != checksum) {
        return None;
    }
    let mut ordered = chunks.to_vec();
    ordered.sort_by_key(|chunk| chunk.index);
    if ordered.iter().enumerate().any(|(index, chunk)| usize::from(chunk.index) != index) {
        return None;
    }
    let hex: String = ordered.into_iter().map(|chunk| chunk.chunk).collect();
    if digest8(hex.as_bytes()) != checksum {
        return None;
    }
    let bytes = crate::hex::decode(&hex).ok()?;
    decode_compat(&bytes)
}

fn union_set(into: &mut BTreeSet<Stamp>, other: &BTreeSet<Stamp>) -> bool {
    let before = into.len();
    into.extend(other.iter().copied());
    into.len() != before
}

pub(crate) struct View<'a> {
    pub(crate) fixed: &'a Fixed,
    pub(crate) name: &'a Lww<ImageName>,
    pub(crate) tags: Vec<Tag>,
    pub(crate) ocr: Option<&'a CaptionValue>,
    pub(crate) manual: Option<&'a CaptionValue>,
}

impl ImageDoc {
    pub(crate) fn view(&self) -> Option<View<'_>> {
        if !self.is_kept() {
            return None;
        }
        Some(View {
            fixed: self.fixed.as_ref()?,
            name: self.name.as_ref()?,
            tags: self.tags.iter().filter(|tag| !is_compat_tag(tag)).cloned().collect(),
            ocr: self.caption(CaptionSource::Ocr),
            manual: self.caption(CaptionSource::Manual),
        })
    }

    fn is_kept(&self) -> bool {
        self.live_versions().next().is_some()
    }

    pub(crate) fn is_trashed(&self) -> bool {
        !self.is_kept() && !self.is_purged() && self.fixed.is_some() && self.name.is_some() && self.has_versions()
    }

    pub(crate) fn holds_file(&self) -> bool {
        self.view().is_some() || self.trash_view().is_some()
    }

    pub(crate) fn is_purged(&self) -> bool {
        !self.is_kept() && self.purged.as_ref().is_some_and(|p| *p.value())
    }

    pub(crate) fn trash_view(&self) -> Option<View<'_>> {
        if !self.is_trashed() {
            return None;
        }
        Some(View {
            fixed: self.fixed.as_ref()?,
            name: self.name.as_ref()?,
            tags: self.tags.iter().filter(|tag| !is_compat_tag(tag)).cloned().collect(),
            ocr: self.caption(CaptionSource::Ocr),
            manual: self.caption(CaptionSource::Manual),
        })
    }

    pub(crate) fn trash_stamp(&self) -> Option<Stamp> {
        self.is_trashed().then(|| self.present.as_ref().map(Lww::stamp)).flatten()
    }

    pub(crate) fn observed_versions(&self) -> Vec<Stamp> {
        let mut doc = self.clone();
        doc.normalize();
        doc.versions.iter().copied().collect()
    }

    fn removed_versions(&self) -> Vec<Stamp> {
        let mut doc = self.clone();
        doc.normalize();
        if doc.removed.is_empty() {
            doc.versions.iter().copied().collect()
        } else {
            doc.removed.iter().copied().collect()
        }
    }

    /// Fill in version sets for docs written before deletes recorded what they saw.
    /// Docs that already track versions keep that set: a repair re-send writes a new
    /// field stamp for the same version, and that stamp must not look like a new edit.
    pub(crate) fn normalize(&mut self) {
        if !self.versions.is_empty() || !self.removed.is_empty() {
            return;
        }
        self.absorb_field_versions();
        // Unreadable carriers must not use the timestamp rule. A newer edit still
        // keeps the image, the same cheap check as a live present flag. A slower
        // concurrent edit cannot be told apart from the delete, so that image stays
        // in trash and can be restored.
        if self.compat_broken {
            if !self.legacy_kept() {
                self.removed.extend(self.versions.iter().copied());
            }
            return;
        }
        if !self.legacy_kept() {
            self.removed.extend(self.versions.iter().copied());
        }
    }

    fn absorb_field_versions(&mut self) {
        if let Some(present) = self.present.as_ref().filter(|p| *p.value()) {
            self.versions.insert(present.stamp());
        }
        if let Some(name) = &self.name {
            self.versions.insert(name.stamp());
        }
        for (tag, entry) in self.tags.entries() {
            if !is_compat_tag(tag) {
                self.versions.insert(entry.stamp());
            }
        }
        if let Some(manual) = &self.manual {
            self.versions.insert(manual.stamp());
        }
    }

    fn has_versions(&self) -> bool {
        let mut doc = self.clone();
        doc.normalize();
        !doc.versions.is_empty()
    }

    fn live_versions(&self) -> impl Iterator<Item = Stamp> + '_ {
        self.versions.iter().copied().filter(|stamp| !self.removed.contains(stamp)).chain(self.unabsorbed_live())
    }

    fn unabsorbed_live(&self) -> impl Iterator<Item = Stamp> + '_ {
        let absorbed = !self.versions.is_empty() || !self.removed.is_empty();
        let legacy_live = (!absorbed && self.legacy_kept())
            .then(|| self.present.iter().filter(|p| *p.value()).map(Lww::stamp).chain(self.last_user_edit()));
        legacy_live.into_iter().flatten()
    }

    fn legacy_kept(&self) -> bool {
        self.present.as_ref().is_some_and(|p| *p.value() || self.last_user_edit().is_some_and(|edit| edit > p.stamp()))
    }

    pub(crate) fn apply_edit(&mut self, edit: &Edit, stamp: Stamp) {
        self.normalize();
        match edit {
            Edit::Tag { tag, .. } if is_compat_tag(tag) => {
                self.unpack_compat();
            }
            Edit::Add { .. } | Edit::Rename { .. } | Edit::Tag { .. } => {
                self.versions.insert(stamp);
            }
            Edit::Caption { source: CaptionSource::Manual, .. } => {
                self.versions.insert(stamp);
            }
            Edit::Caption { source: CaptionSource::Ocr, .. } => {}
            Edit::Delete { observed, .. } => self.apply_delete(stamp, observed),
            Edit::Purge { observed, .. } => self.apply_purge(stamp, observed),
        }
        self.normalize();
    }

    fn apply_delete(&mut self, stamp: Stamp, observed: &[Stamp]) {
        if observed.is_empty() {
            for version in self.versions.iter().copied().filter(|version| *version <= stamp) {
                self.removed.insert(version);
            }
        } else {
            self.removed.extend(observed.iter().copied());
        }
    }

    fn apply_purge(&mut self, stamp: Stamp, observed: &[Stamp]) {
        self.apply_delete(stamp, observed);
        let purged = Lww::new(true, stamp);
        self.purged.merge_from(&Some(purged));
    }

    // Leaves out `ocr`: devices write it by themselves, so a scan would bring back a deleted image.
    fn last_user_edit(&self) -> Option<Stamp> {
        let name = self.name.iter().map(Lww::stamp);
        let tags = self.tags.entries().filter(|(tag, _)| !is_compat_tag(tag)).map(|(_, entry)| entry.stamp());
        let manual = self.manual.iter().map(Lww::stamp);
        name.chain(tags).chain(manual).max()
    }

    fn pack_compat(&mut self) -> bool {
        self.unpack_compat();
        if self.versions.is_empty() && self.removed.is_empty() && self.purged.is_none() {
            return true;
        }
        let Some(stamp) = self.compat_stamp() else { return true };
        let purged = self.purged.as_ref().filter(|p| *p.value()).map(Lww::stamp);
        let Some(bytes) = encode_compat(&self.versions, &self.removed, purged) else {
            crate::warn("could not encode the version carrier");
            return false;
        };
        let hex = crate::hex::encode(&bytes);
        let generation = digest8(&bytes);
        let checksum = digest8(hex.as_bytes());
        let chunks: Vec<&[u8]> = hex.as_bytes().chunks(COMPAT_CHUNK).collect();
        let Ok(count) = u16::try_from(chunks.len()) else {
            crate::warn(format!("version carrier needs {} chunks, more than the tag format can name", chunks.len()));
            return false;
        };
        for (index, chunk) in chunks.into_iter().enumerate() {
            let Ok(index) = u16::try_from(index) else {
                crate::warn("version carrier chunk index does not fit");
                return false;
            };
            let chunk = std::str::from_utf8(chunk).unwrap_or_default();
            let tag = Tag::from_row(format!("{COMPAT_PREFIX}{generation}-{index:04x}-{count:04x}-{checksum}-{chunk}"));
            self.tags.write(tag, false, stamp);
        }
        true
    }

    pub(crate) fn unpack_compat(&mut self) {
        let carriers = self.tags.entries().any(|(tag, _)| is_compat_tag(tag));
        if !carriers {
            return;
        }
        let mut groups: BTreeMap<String, Vec<CarrierChunk>> = BTreeMap::new();
        for (tag, _) in self.tags.entries() {
            let Some(chunk) = parse_carrier(tag.as_str()) else { continue };
            groups.entry(chunk.generation.clone()).or_default().push(chunk);
        }
        let mut merged = false;
        for chunks in groups.into_values() {
            let Some((versions, removed, purged)) = decode_generation(&chunks) else { continue };
            merged = true;
            self.versions.extend(versions);
            self.removed.extend(removed);
            if let Some(stamp) = purged {
                self.purged.merge_from(&Some(Lww::new(true, stamp)));
            }
        }
        self.compat_broken = !merged;
        if merged {
            let keep: Vec<(Tag, Lww<bool>)> = self
                .tags
                .entries()
                .filter(|(tag, _)| !is_compat_tag(tag))
                .map(|(tag, entry)| (tag.clone(), entry.clone()))
                .collect();
            self.tags = LwwSet::new();
            for (tag, entry) in keep {
                self.tags.write(tag, *entry.value(), entry.stamp());
            }
        }
    }

    fn compat_stamp(&self) -> Option<Stamp> {
        self.versions
            .iter()
            .copied()
            .chain(self.removed.iter().copied())
            .chain(self.present.iter().map(Lww::stamp))
            .chain(self.purged.iter().map(Lww::stamp))
            .max()
    }

    fn winning_edit(&self, image: &ImageHash) -> Option<Edit> {
        let last = self.last_user_edit()?;
        let image = image.clone();
        if let Some(name) = self.name.as_ref().filter(|name| name.stamp() == last) {
            return Some(Edit::Rename { image, name: name.value().clone() });
        }
        if let Some((tag, entry)) = self.tags.entries().find(|(_, entry)| entry.stamp() == last) {
            return Some(Edit::Tag { image, tag: tag.clone(), present: *entry.value() });
        }
        let value = self.manual.as_ref()?.value().clone();
        Some(Edit::Caption { image, source: CaptionSource::Manual, value })
    }

    pub(crate) fn reassert(
        &self,
        image: &ImageHash,
        stamps: &std::collections::BTreeSet<Stamp>,
        held: &Self,
        me: ReplicaId,
    ) -> Vec<(Edit, Stamp)> {
        fn only_the_fork_wrote<T: PartialEq>(
            stamps: &std::collections::BTreeSet<Stamp>,
            field: &Lww<T>,
            held: Option<&Lww<T>>,
        ) -> bool {
            stamps.contains(&field.stamp()) && held != Some(field)
        }
        // Anything done after seeing the original is stamped at least one counter up, so a
        // re-sent edit keeps the original's time and counter and wins over it by `me` alone.
        let in_place_of = |stamp: Stamp| Stamp::new(stamp.wall_ms(), stamp.counter(), me);
        let mut edits = Vec::new();
        let add = self.fixed.as_ref().zip(self.name.as_ref()).map(|(fixed, name)| Edit::Add {
            image: image.clone(),
            name: name.value().clone(),
            extension: fixed.extension.clone(),
            created_at: fixed.created_at,
            tags: Vec::new(),
        });
        if let Some(present) = self.present.as_ref().filter(|p| only_the_fork_wrote(stamps, p, held.present.as_ref())) {
            let edit = if *present.value() {
                add.clone()
            } else {
                Some(Edit::Delete { image: image.clone(), observed: self.removed_versions() })
            };
            edits.extend(edit.map(|edit| (edit, in_place_of(present.stamp()))));
        }
        let added_at = edits.iter().find(|(edit, _)| matches!(edit, Edit::Add { .. })).map(|(_, stamp)| *stamp);
        let name = self.name.as_ref().filter(|n| only_the_fork_wrote(stamps, n, held.name.as_ref()));
        if let Some(name) = name.filter(|n| added_at != Some(in_place_of(n.stamp()))) {
            let rename = Edit::Rename { image: image.clone(), name: name.value().clone() };
            edits.push((rename, in_place_of(name.stamp())));
        }
        let held_tag = |tag: &Tag| held.tags.entries().find(|(t, _)| *t == tag).map(|(_, e)| e);
        for (tag, entry) in self.tags.entries().filter(|(tag, e)| only_the_fork_wrote(stamps, e, held_tag(tag))) {
            let edit = Edit::Tag { image: image.clone(), tag: tag.clone(), present: *entry.value() };
            edits.push((edit, in_place_of(entry.stamp())));
        }
        for (source, field, held) in
            [(CaptionSource::Ocr, &self.ocr, &held.ocr), (CaptionSource::Manual, &self.manual, &held.manual)]
        {
            if let Some(value) = field.as_ref().filter(|c| only_the_fork_wrote(stamps, c, held.as_ref())) {
                let edit = Edit::Caption { image: image.clone(), source, value: value.value().clone() };
                edits.push((edit, in_place_of(value.stamp())));
            }
        }
        // Peers can't show an image without its date and file type, which only an add carries. This
        // one is older than any edit, so it changes nothing else.
        if added_at.is_none() && self.is_kept() && held.fixed != self.fixed {
            edits.extend(add.map(|add| (add, Stamp::new(0, 0, me))));
        }
        let mut sent = self.clone();
        for (edit, stamp) in &edits {
            sent.merge_from(&edit.delta(*stamp));
        }
        match (self.is_kept(), sent.is_kept(), &sent.present, sent.last_user_edit()) {
            (true, false, Some(delete), _) => {
                let delete = delete.stamp();
                let after = Stamp::new(delete.wall_ms(), delete.counter().saturating_add(1), me);
                edits.extend(self.winning_edit(image).map(|edit| (edit, after)));
            }
            (false, true, _, Some(last)) => {
                edits.push((Edit::Delete { image: image.clone(), observed: self.removed_versions() }, last));
            }
            _ => {}
        }
        edits
    }

    pub(crate) fn caption(&self, source: CaptionSource) -> Option<&CaptionValue> {
        let field = match source {
            CaptionSource::Ocr => &self.ocr,
            CaptionSource::Manual => &self.manual,
        };
        field.as_ref().and_then(|c| c.value().as_ref())
    }

    pub(crate) fn stamps(&self) -> impl Iterator<Item = Stamp> + '_ {
        let present = self.present.iter().map(Lww::stamp);
        let name = self.name.iter().map(Lww::stamp);
        let tags = self.tags.entries().map(|(_, entry)| entry.stamp());
        let ocr = self.ocr.iter().map(Lww::stamp);
        let manual = self.manual.iter().map(Lww::stamp);
        let purged = self.purged.iter().map(Lww::stamp);
        present.chain(name).chain(tags).chain(ocr).chain(manual).chain(purged)
    }

    pub(crate) fn added_before(&self, other: &Self) -> bool {
        self.fixed.as_ref().is_some_and(|ours| other.fixed.as_ref().is_none_or(|theirs| ours < theirs))
    }

    pub(crate) fn stamps_missing_from(&self, other: &Self) -> Vec<Stamp> {
        fn newer<T: Ord + Clone>(mine: Option<&Lww<T>>, theirs: Option<&Lww<T>>) -> Option<Stamp> {
            let mine = mine?;
            theirs.is_none_or(|theirs| theirs.clone().merge_from(mine)).then(|| mine.stamp())
        }
        let their_tag = |tag: &Tag| other.tags.entries().find(|(t, _)| *t == tag).map(|(_, entry)| entry);
        let present = newer(self.present.as_ref(), other.present.as_ref());
        let name = newer(self.name.as_ref(), other.name.as_ref());
        let tags = self.tags.entries().filter_map(|(tag, entry)| newer(Some(entry), their_tag(tag)));
        let ocr = newer(self.ocr.as_ref(), other.ocr.as_ref());
        let manual = newer(self.manual.as_ref(), other.manual.as_ref());
        let purged = newer(self.purged.as_ref(), other.purged.as_ref());
        present.into_iter().chain(name).chain(tags).chain(ocr).chain(manual).chain(purged).collect()
    }

    pub(crate) fn is_valid(&self) -> bool {
        let caption = |source, field: &Option<Lww<Option<CaptionValue>>>| {
            field.as_ref().and_then(|c| c.value().as_ref()).is_none_or(|v| v.is_valid(source))
        };
        caption(CaptionSource::Ocr, &self.ocr) && caption(CaptionSource::Manual, &self.manual)
    }
}

/// Compact observed lists: one replica id, then wall and counter for each stamp.
/// A plain array of stamp strings is still accepted.
mod observed_stamps {
    use std::collections::BTreeMap;

    use scuttle_sync::{ReplicaId, Stamp};
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    #[derive(Serialize, Deserialize)]
    struct Group {
        replica: ReplicaId,
        stamps: Vec<(u64, u32)>,
    }

    pub fn serialize<S: Serializer>(stamps: &[Stamp], serializer: S) -> Result<S::Ok, S::Error> {
        let mut groups: BTreeMap<ReplicaId, Vec<(u64, u32)>> = BTreeMap::new();
        for stamp in stamps {
            groups.entry(stamp.replica()).or_default().push((stamp.wall_ms(), stamp.counter()));
        }
        let groups: Vec<Group> = groups.into_iter().map(|(replica, stamps)| Group { replica, stamps }).collect();
        groups.serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<Stamp>, D::Error> {
        let value = serde_json::Value::deserialize(deserializer)?;
        match value {
            serde_json::Value::Array(items) if items.iter().all(serde_json::Value::is_string) => items
                .into_iter()
                .map(|item| {
                    item.as_str()
                        .ok_or_else(|| serde::de::Error::custom("observed stamp"))?
                        .parse()
                        .map_err(serde::de::Error::custom)
                })
                .collect(),
            other => {
                let groups: Vec<Group> = serde_json::from_value(other).map_err(serde::de::Error::custom)?;
                Ok(groups
                    .into_iter()
                    .flat_map(|group| {
                        group.stamps.into_iter().map(move |(wall, counter)| Stamp::new(wall, counter, group.replica))
                    })
                    .collect())
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum Edit {
    Add {
        image: ImageHash,
        name: ImageName,
        extension: SafeExtension,
        created_at: Timestamp,
        tags: Vec<Tag>,
    },
    Delete {
        image: ImageHash,
        /// Version stamps the deleting device had seen. Empty on deletes written
        /// before this field existed; those still use the old timestamp rule.
        /// Written as one replica id plus wall and counter, so a long history still
        /// fits in the 64 KB edit limit.
        #[serde(default, skip_serializing_if = "Vec::is_empty", with = "observed_stamps")]
        observed: Vec<Stamp>,
    },
    Purge {
        image: ImageHash,
        #[serde(default, skip_serializing_if = "Vec::is_empty", with = "observed_stamps")]
        observed: Vec<Stamp>,
    },
    Rename {
        image: ImageHash,
        name: ImageName,
    },
    Tag {
        image: ImageHash,
        tag: Tag,
        present: bool,
    },
    Caption {
        image: ImageHash,
        source: CaptionSource,
        value: Option<CaptionValue>,
    },
}

impl Edit {
    pub(crate) fn image(&self) -> &ImageHash {
        match self {
            Self::Add { image, .. }
            | Self::Delete { image, .. }
            | Self::Purge { image, .. }
            | Self::Rename { image, .. }
            | Self::Tag { image, .. }
            | Self::Caption { image, .. } => image,
        }
    }

    pub(crate) fn is_valid(&self) -> bool {
        match self {
            Self::Caption { source, value: Some(value), .. } => value.is_valid(*source),
            _ => true,
        }
    }

    pub(crate) fn delta(&self, stamp: Stamp) -> ImageDoc {
        let mut doc = ImageDoc::default();
        match self {
            Self::Add { name, extension, created_at, tags, .. } => {
                doc.fixed = Some(Fixed { created_at: *created_at, extension: extension.clone() });
                doc.present = Some(Lww::new(true, stamp));
                doc.name = Some(Lww::new(name.clone(), stamp));
                doc.versions.insert(stamp);
                for tag in tags {
                    doc.tags.insert(tag.clone(), stamp);
                }
            }
            Self::Delete { observed, .. } => {
                doc.present = Some(Lww::new(false, stamp));
                doc.removed.extend(observed.iter().copied());
            }
            Self::Purge { observed, .. } => {
                doc.removed.extend(observed.iter().copied());
                doc.purged = Some(Lww::new(true, stamp));
            }
            Self::Rename { name, .. } => {
                doc.name = Some(Lww::new(name.clone(), stamp));
                doc.versions.insert(stamp);
            }
            Self::Tag { tag, present, .. } => {
                doc.tags.write(tag.clone(), *present, stamp);
                if !is_compat_tag(tag) {
                    doc.versions.insert(stamp);
                }
            }
            Self::Caption { source, value, .. } => {
                let field = Some(Lww::new(value.clone(), stamp));
                match source {
                    CaptionSource::Ocr => doc.ocr = field,
                    CaptionSource::Manual => {
                        doc.manual = field;
                        doc.versions.insert(stamp);
                    }
                }
            }
        }
        doc
    }
}

impl Serialize for CaptionSource {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for CaptionSource {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let s = <std::borrow::Cow<'de, str>>::deserialize(deserializer)?;
        s.parse().map_err(serde::de::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use scuttle_sync::ReplicaId;

    use super::*;

    const MAC: ReplicaId = ReplicaId::from_bytes([1; 32]);
    const ARSENE: ReplicaId = ReplicaId::from_bytes([2; 32]);

    fn hash() -> ImageHash {
        "a".repeat(64).parse().unwrap()
    }

    fn add(name: &str, at: u64, replica: ReplicaId) -> ImageDoc {
        Edit::Add {
            image: hash(),
            name: ImageName::parse(name).unwrap(),
            extension: SafeExtension::parse("png").unwrap(),
            created_at: Timestamp::from_second(i64::try_from(at).unwrap()).unwrap(),
            tags: vec![Tag::parse("funny").unwrap()],
        }
        .delta(Stamp::new(at, 0, replica))
    }

    #[test]
    fn both_devices_adding_the_same_bytes_agree() {
        let mut one = add("cat", 100, MAC);
        one.merge_from(&add("kitty", 50, ARSENE));
        let mut other = add("kitty", 50, ARSENE);
        other.merge_from(&add("cat", 100, MAC));
        assert_eq!(one, other);
        let view = one.view().unwrap();
        assert_eq!(view.name.value().as_str(), "cat", "the later name");
        assert_eq!(view.fixed.created_at.as_second(), 50, "the earlier date");
    }

    #[test]
    fn an_edit_before_its_add_waits_in_the_doc() {
        let rename = Edit::Rename { image: hash(), name: ImageName::parse("later").unwrap() };
        let mut doc = rename.delta(Stamp::new(200, 0, ARSENE));
        assert!(doc.view().is_none());
        doc.merge_from(&add("cat", 100, MAC));
        assert_eq!(doc.view().unwrap().name.value().as_str(), "later");
    }

    #[test]
    fn delete_hides_and_a_later_add_brings_back() {
        let mut doc = add("cat", 100, MAC);
        let seen = doc.observed_versions();
        let delete = Edit::Delete { image: hash(), observed: seen };
        doc.merge_from(&delete.delta(Stamp::new(150, 0, ARSENE)));
        doc.apply_edit(&delete, Stamp::new(150, 0, ARSENE));
        assert!(doc.view().is_none());
        assert!(doc.is_trashed());
        doc.merge_from(&add("cat", 120, MAC));
        assert!(doc.view().is_some(), "an add the delete never saw brings the image back");
        let seen = doc.observed_versions();
        let delete = Edit::Delete { image: hash(), observed: seen };
        doc.merge_from(&delete.delta(Stamp::new(250, 0, ARSENE)));
        doc.apply_edit(&delete, Stamp::new(250, 0, ARSENE));
        assert!(doc.view().is_none());
        doc.merge_from(&add("cat", 300, MAC));
        assert!(doc.view().is_some());
    }

    #[test]
    fn a_delete_leaves_a_version_it_never_saw() {
        let mut mac = add("cat", 100, MAC);
        mac.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![Tag::parse("funny").unwrap()],
            },
            Stamp::new(100, 0, MAC),
        );
        let mut arsene = mac.clone();
        let seen = mac.observed_versions();
        mac.merge_from(&Edit::Delete { image: hash(), observed: seen.clone() }.delta(Stamp::new(200, 0, MAC)));
        mac.apply_edit(&Edit::Delete { image: hash(), observed: seen }, Stamp::new(200, 0, MAC));
        arsene.merge_from(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() }.delta(Stamp::new(150, 0, ARSENE)),
        );
        arsene.apply_edit(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() },
            Stamp::new(150, 0, ARSENE),
        );
        mac.merge_from(&arsene);
        arsene.merge_from(&mac);
        assert_eq!(mac, arsene);
        assert_eq!(mac.view().unwrap().name.value().as_str(), "kitty");
        assert!(!mac.is_trashed());
    }

    #[test]
    fn a_repair_never_changes_whether_a_delete_or_an_edit_won_nor_undoes_a_rename_it_has_not_seen() {
        let fork = ReplicaId::from_bytes([3; 32]);
        let tag = Edit::Tag { image: hash(), tag: Tag::parse("cats").unwrap(), present: true };
        let caption = CaptionValue { text: "typed".into(), engine: None };
        let caption = Edit::Caption { image: hash(), source: CaptionSource::Manual, value: Some(caption) };
        let delete = Edit::Delete { image: hash(), observed: Vec::new() };
        let unseen = Edit::Rename { image: hash(), name: ImageName::parse("offline").unwrap() };
        let unseen = unseen.delta(Stamp::new(150, 0, ARSENE));
        let (early, late) = (Stamp::new(200, 0, MAC), Stamp::new(200, 1, MAC));
        for (lost, won) in [(&delete, &tag), (&delete, &caption), (&tag, &delete), (&caption, &delete)] {
            let shared = add("cat", 100, MAC);
            let mut mine = shared.clone();
            mine.merge_from(&lost.delta(early));
            mine.apply_edit(lost, early);
            mine.merge_from(&won.delta(late));
            mine.apply_edit(won, late);
            let before = mine.view().is_some();
            for (forked, held_edit, held_stamp) in [(early, won, late), (late, lost, early)] {
                let held = held_edit.delta(held_stamp);
                let mut peer = shared.clone();
                peer.merge_from(&held);
                peer.apply_edit(held_edit, held_stamp);
                peer.merge_from(&unseen);
                peer.apply_edit(
                    &Edit::Rename { image: hash(), name: ImageName::parse("offline").unwrap() },
                    Stamp::new(150, 0, ARSENE),
                );
                let mut healed = mine.clone();
                for (edit, stamp) in mine.reassert(&hash(), &[forked].into(), &held, fork) {
                    healed.merge_from(&edit.delta(stamp));
                    healed.apply_edit(&edit, stamp);
                    peer.merge_from(&edit.delta(stamp));
                    peer.apply_edit(&edit, stamp);
                }
                healed.merge_from(&unseen);
                healed.apply_edit(
                    &Edit::Rename { image: hash(), name: ImageName::parse("offline").unwrap() },
                    Stamp::new(150, 0, ARSENE),
                );
                for doc in [healed, peer] {
                    // The offline rename is a version the delete never saw, so it keeps the image.
                    let kept = before || matches!(won, Edit::Delete { .. });
                    assert_eq!(doc.view().is_some(), kept, "{won:?} won, {forked:?} was cut");
                    assert_eq!(doc.name.unwrap().value().as_str(), "offline", "{won:?} won, {forked:?} was cut");
                }
            }
        }
    }

    #[test]
    fn the_wire_shape_is_what_peers_and_the_sql_read_and_an_image_is_never_a_path() {
        let json = serde_json::to_value(add("cat", 100, MAC)).unwrap();
        assert_eq!(json.pointer("/name/value"), Some(&serde_json::json!("cat")), "$.name.value: {json}");
        assert_eq!(json.pointer("/present/value"), Some(&serde_json::json!(true)), "$.present.value: {json}");

        let edit = Edit::Tag { image: hash(), tag: Tag::parse("cats").unwrap(), present: false };
        let wire = serde_json::to_string(&edit).unwrap();
        assert!(wire.starts_with(r#"{"kind":"tag","#), "{wire}");
        assert_eq!(serde_json::from_str::<Edit>(&wire).unwrap(), edit);
        assert!(serde_json::from_str::<Edit>(r#"{"kind":"delete","image":"../etc"}"#).is_err());
    }

    #[test]
    fn re_sent_values_keep_the_originals_time_and_leave_a_rename_from_another_device_alone() {
        const ME: ReplicaId = ReplicaId::from_bytes([3; 32]);
        let mut doc = add("cat", 100, MAC);
        doc.merge_from(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() }.delta(Stamp::new(120, 4, MAC)),
        );
        doc.merge_from(
            &Edit::Tag { image: hash(), tag: Tag::parse("new").unwrap(), present: true }.delta(Stamp::new(130, 0, MAC)),
        );
        let queued = doc.stamps().filter(|s| s.replica() == MAC).collect();

        let edits = doc.reassert(&hash(), &queued, &ImageDoc::default(), ME);

        let stamps: Vec<_> = edits.iter().map(|(_, stamp)| *stamp).collect();
        assert!(stamps.iter().all(|s| s.replica() == ME));
        assert!(matches!(edits[0].0, Edit::Add { .. }));
        assert_eq!(stamps[0], Stamp::new(100, 0, ME));
        assert!(stamps.contains(&Stamp::new(120, 4, ME)), "the rename goes out by itself: {stamps:?}");
        assert!(stamps.contains(&Stamp::new(130, 0, ME)));

        let rename = |name: &str, by| {
            Edit::Rename { image: hash(), name: ImageName::parse(name).unwrap() }.delta(Stamp::new(120, 0, by))
        };
        let mut doc = add("cat", 100, ReplicaId::from_bytes([0; 32]));
        doc.merge_from(&rename("lost", ReplicaId::from_bytes([1; 32])));
        let queued = [Stamp::new(100, 0, ReplicaId::from_bytes([0; 32]))].into();
        for (edit, stamp) in doc.reassert(&hash(), &queued, &ImageDoc::default(), ME) {
            doc.merge_from(&edit.delta(stamp));
        }
        doc.merge_from(&rename("won", ReplicaId::from_bytes([2; 32])));
        assert_eq!(doc.name.unwrap().value().as_str(), "won");
    }

    #[test]
    fn a_value_is_re_sent_unless_a_held_edit_wrote_that_same_value_at_its_stamp() {
        const ME: ReplicaId = ReplicaId::from_bytes([3; 32]);
        let rename_at_the_forks_stamp = |name: &str| {
            Edit::Rename { image: hash(), name: ImageName::parse(name).unwrap() }.delta(Stamp::new(120, 0, MAC))
        };
        let held = |name: &str| {
            let mut held = add("cat", 100, MAC);
            held.merge_from(&rename_at_the_forks_stamp(name));
            held
        };
        let mut doc = add("cat", 100, MAC);
        doc.merge_from(&rename_at_the_forks_stamp("from-the-fork"));
        let queued = [Stamp::new(120, 0, MAC)].into();

        let same = doc.reassert(&hash(), &queued, &held("from-the-fork"), ME);
        assert!(same.is_empty(), "the held edit already wrote it: {same:?}");

        let other = doc.reassert(&hash(), &queued, &held("from-the-peer"), ME);
        let name = ImageName::parse("from-the-fork").unwrap();
        assert_eq!(other, [(Edit::Rename { image: hash(), name }, Stamp::new(120, 0, ME))]);
    }

    fn strip_new_fields(value: &mut serde_json::Value) {
        let fields = value.as_object_mut().unwrap();
        fields.remove("versions");
        fields.remove("removed");
        fields.remove("purged");
    }

    fn merge_carrier_tags(into: &mut serde_json::Value, from: &serde_json::Value) {
        let into_tags = into.get_mut("tags").unwrap();
        let from_tags = from.get("tags").unwrap();
        match (into_tags, from_tags) {
            (serde_json::Value::Object(into), serde_json::Value::Object(from)) => {
                for (key, value) in from {
                    into.entry(key.clone()).or_insert_with(|| value.clone());
                }
            }
            (serde_json::Value::Array(into), serde_json::Value::Array(from)) => {
                into.extend(from.iter().cloned());
            }
            other => panic!("unexpected tag wire shape: {other:?}"),
        }
    }

    #[test]
    fn an_old_device_that_keeps_two_carrier_generations_still_shows_the_unseen_edit() {
        let mut mac = add("cat", 100, MAC);
        mac.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![Tag::parse("funny").unwrap()],
            },
            Stamp::new(100, 0, MAC),
        );
        let seen = mac.observed_versions();
        mac.merge_from(&Edit::Delete { image: hash(), observed: seen.clone() }.delta(Stamp::new(200, 0, MAC)));
        mac.apply_edit(&Edit::Delete { image: hash(), observed: seen }, Stamp::new(200, 0, MAC));
        mac.merge_from(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() }.delta(Stamp::new(150, 0, ARSENE)),
        );
        mac.apply_edit(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() },
            Stamp::new(150, 0, ARSENE),
        );
        assert_eq!(mac.view().unwrap().name.value().as_str(), "kitty");

        let mut before = serde_json::to_value(&mac).unwrap();
        strip_new_fields(&mut before);

        // A slow-clock tag arrives after the snapshot. The payload grows, the newest stamp does not.
        mac.merge_from(
            &Edit::Tag { image: hash(), tag: Tag::parse("cats").unwrap(), present: true }
                .delta(Stamp::new(160, 0, ARSENE)),
        );
        mac.apply_edit(
            &Edit::Tag { image: hash(), tag: Tag::parse("cats").unwrap(), present: true },
            Stamp::new(160, 0, ARSENE),
        );
        let mut after = serde_json::to_value(&mac).unwrap();
        strip_new_fields(&mut after);
        merge_carrier_tags(&mut after, &before);

        let mut rewritten: ImageDoc = serde_json::from_value(after).unwrap();
        rewritten.normalize();
        assert_eq!(rewritten.view().unwrap().name.value().as_str(), "kitty");
        assert!(rewritten.view().unwrap().tags.iter().any(|tag| tag.as_str() == "cats"));
    }

    #[test]
    fn unreadable_carrier_tags_do_not_fall_back_to_the_timestamp_rule() {
        let mut mac = add("cat", 100, MAC);
        mac.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![Tag::parse("funny").unwrap()],
            },
            Stamp::new(100, 0, MAC),
        );
        let seen = mac.observed_versions();
        mac.merge_from(&Edit::Delete { image: hash(), observed: seen.clone() }.delta(Stamp::new(200, 0, MAC)));
        mac.apply_edit(&Edit::Delete { image: hash(), observed: seen }, Stamp::new(200, 0, MAC));
        mac.merge_from(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() }.delta(Stamp::new(150, 0, ARSENE)),
        );
        mac.apply_edit(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() },
            Stamp::new(150, 0, ARSENE),
        );

        let mut wire = serde_json::to_value(&mac).unwrap();
        strip_new_fields(&mut wire);
        if let Some(tags) = wire.get_mut("tags") {
            match tags {
                serde_json::Value::Object(map) => {
                    let keys: Vec<_> = map.keys().filter(|key| key.starts_with("zz-kura-sync-")).cloned().collect();
                    for key in keys {
                        let entry = map.remove(&key).unwrap();
                        let mut broken = key.clone();
                        broken.replace_range(broken.len() - 1.., "0");
                        if broken == key {
                            broken.replace_range(broken.len() - 1.., "1");
                        }
                        map.insert(broken, entry);
                    }
                }
                serde_json::Value::Array(items) => {
                    for item in items {
                        if let Some(name) = item.get_mut(0).and_then(|name| name.as_str().map(str::to_owned))
                            && name.starts_with("zz-kura-sync-")
                        {
                            let mut broken = name;
                            broken.replace_range(broken.len() - 1.., "0");
                            item[0] = serde_json::json!(broken);
                        }
                    }
                }
                other => panic!("unexpected tag wire shape: {other:?}"),
            }
        }
        let mut rewritten: ImageDoc = serde_json::from_value(wire).unwrap();
        rewritten.normalize();
        assert!(rewritten.view().is_none(), "an unreadable delete must not come back into the library");
        assert!(rewritten.is_trashed(), "an unreadable delete stays in trash so it can be restored");
    }

    #[test]
    fn an_unreadable_carrier_still_keeps_an_edit_newer_than_the_delete() {
        let mut mac = add("cat", 100, MAC);
        mac.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![Tag::parse("funny").unwrap()],
            },
            Stamp::new(100, 0, MAC),
        );
        let seen = mac.observed_versions();
        mac.merge_from(&Edit::Delete { image: hash(), observed: seen.clone() }.delta(Stamp::new(200, 0, MAC)));
        mac.apply_edit(&Edit::Delete { image: hash(), observed: seen }, Stamp::new(200, 0, MAC));
        mac.merge_from(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() }.delta(Stamp::new(250, 0, ARSENE)),
        );
        mac.apply_edit(
            &Edit::Rename { image: hash(), name: ImageName::parse("kitty").unwrap() },
            Stamp::new(250, 0, ARSENE),
        );

        let mut wire = serde_json::to_value(&mac).unwrap();
        strip_new_fields(&mut wire);
        if let Some(serde_json::Value::Object(map)) = wire.get_mut("tags") {
            let keys: Vec<_> = map.keys().filter(|key| key.starts_with("zz-kura-sync-")).cloned().collect();
            for key in keys {
                let entry = map.remove(&key).unwrap();
                let mut broken = key;
                broken.replace_range(broken.len() - 1.., "0");
                map.insert(broken, entry);
            }
        }
        let mut rewritten: ImageDoc = serde_json::from_value(wire).unwrap();
        rewritten.normalize();
        assert_eq!(rewritten.view().unwrap().name.value().as_str(), "kitty");
    }

    #[test]
    fn carrier_encoding_round_trips_empty_sets_and_rejects_a_corrupt_chunk() {
        let empty = encode_compat(&BTreeSet::new(), &BTreeSet::new(), None).unwrap();
        let (versions, removed, purged) = decode_compat(&empty).unwrap();
        assert!(versions.is_empty() && removed.is_empty() && purged.is_none());

        let mut doc = add("cat", 100, MAC);
        let wire = serde_json::to_value(&doc).unwrap();
        let tags = wire.pointer("/tags").and_then(|tags| tags.as_object()).unwrap();
        let carrier = tags.keys().find(|key| key.starts_with(COMPAT_PREFIX)).unwrap().clone();
        let mut broken = wire.clone();
        let entry = broken.pointer_mut("/tags").unwrap().as_object_mut().unwrap().remove(&carrier).unwrap();
        let mut name = carrier.clone();
        let last = if name.ends_with('0') { "1" } else { "0" };
        name.replace_range(name.len() - 1.., last);
        broken.pointer_mut("/tags").unwrap().as_object_mut().unwrap().insert(name, entry);
        let mut rewritten: ImageDoc = serde_json::from_value(broken).unwrap();
        rewritten.normalize();
        assert!(rewritten.compat_broken);
        doc.normalize();
        assert!(doc.view().is_some());
    }

    #[test]
    fn a_carrier_that_needs_too_many_chunks_is_refused() {
        let mut versions = BTreeSet::new();
        for n in 0..8_000 {
            versions.insert(Stamp::new(n, 0, MAC));
        }
        let bytes = encode_compat(&versions, &versions, None).unwrap();
        let chunks = crate::hex::encode(&bytes).len().div_ceil(COMPAT_CHUNK);
        assert!(chunks > usize::from(u16::MAX), "chunks {chunks}");

        let mut doc = ImageDoc { versions: versions.clone(), removed: versions, ..ImageDoc::default() };
        doc.present = Some(Lww::new(true, Stamp::new(1, 0, MAC)));
        assert!(!doc.pack_compat());
        assert!(serde_json::to_value(&doc).is_err());
    }

    #[test]
    fn a_thousand_rename_delete_op_stays_under_the_edit_limit() {
        let mut doc = add("cat", 100, MAC);
        doc.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![],
            },
            Stamp::new(100, 0, MAC),
        );
        for n in 0..1_000 {
            let name = ImageName::parse(&format!("n{n}")).unwrap();
            let stamp = Stamp::new(200 + n, 0, MAC);
            doc.apply_edit(&Edit::Rename { image: hash(), name }, stamp);
        }
        let observed = doc.observed_versions();
        assert_eq!(observed.len(), 1_001);
        let edit = Edit::Delete { image: hash(), observed };
        let body = serde_json::to_vec(&edit).unwrap();
        assert!(body.len() < 64 * 1024, "delete op is {} bytes", body.len());
    }

    #[test]
    fn a_malformed_prefix_tag_is_not_treated_as_a_carrier() {
        let mut doc = add("cat", 100, MAC);
        doc.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![Tag::parse("funny").unwrap()],
            },
            Stamp::new(100, 0, MAC),
        );
        doc.merge_from(&Edit::Delete { image: hash(), observed: Vec::new() }.delta(Stamp::new(200, 0, MAC)));
        doc.apply_edit(&Edit::Delete { image: hash(), observed: Vec::new() }, Stamp::new(200, 0, MAC));
        doc.tags.write(Tag::from_row("zz-kura-sync-hello".into()), true, Stamp::new(250, 0, ARSENE));
        doc.versions.clear();
        doc.removed.clear();
        doc.normalize();
        assert!(doc.view().is_some(), "a later user tag still keeps a legacy delete");
        assert!(!is_compat_tag(&Tag::from_row("zz-kura-sync-hello".into())));
        assert!(!is_compat_tag(&Tag::from_row("ZZ-KURA-SYNC-hello".into())));
        assert!(!is_compat_tag(&Tag::from_row("zz-kura-sync-000-7b227622".into())));
    }

    #[test]
    fn a_payload_past_255_chunks_still_round_trips_after_an_old_rewrite() {
        let mut doc = add("cat", 100, MAC);
        doc.apply_edit(
            &Edit::Add {
                image: hash(),
                name: ImageName::parse("cat").unwrap(),
                extension: SafeExtension::parse("png").unwrap(),
                created_at: Timestamp::from_second(100).unwrap(),
                tags: vec![Tag::parse("funny").unwrap()],
            },
            Stamp::new(100, 0, MAC),
        );
        for n in 0..40 {
            let name = ImageName::parse(&format!("name-{n:02}")).unwrap();
            let stamp = Stamp::new(110 + n, 0, MAC);
            doc.merge_from(&Edit::Rename { image: hash(), name: name.clone() }.delta(stamp));
            doc.apply_edit(&Edit::Rename { image: hash(), name }, stamp);
        }
        let seen = doc.observed_versions();
        doc.merge_from(&Edit::Delete { image: hash(), observed: seen.clone() }.delta(Stamp::new(200, 0, MAC)));
        doc.apply_edit(&Edit::Delete { image: hash(), observed: seen }, Stamp::new(200, 0, MAC));
        assert!(doc.is_trashed());

        let wire = serde_json::to_value(&doc).unwrap();
        let carriers = wire
            .pointer("/tags")
            .and_then(|tags| tags.as_object())
            .map(|tags| tags.keys().filter(|key| key.starts_with(COMPAT_PREFIX)).count())
            .unwrap_or(0);
        assert!(carriers > 255, "the payload needs more than 255 chunks, got {carriers}");
        for key in wire.pointer("/tags").and_then(|tags| tags.as_object()).unwrap().keys() {
            assert!(key.len() <= 64, "{key}");
        }

        let mut rewritten = wire;
        strip_new_fields(&mut rewritten);
        let mut rewritten: ImageDoc = serde_json::from_value(rewritten).unwrap();
        rewritten.normalize();
        assert!(rewritten.view().is_none());
        assert!(rewritten.is_trashed());
    }

    #[test]
    fn unnormalized_captions_are_invalid() {
        let caption = |text: &str, engine: Option<&str>| Edit::Caption {
            image: hash(),
            source: CaptionSource::Ocr,
            value: Some(CaptionValue { text: text.into(), engine: engine.map(Into::into) }),
        };
        assert!(caption("hello world", Some("vision:1")).is_valid());
        assert!(!caption("hello   world", Some("vision:1")).is_valid());
        assert!(!caption("hello", None).is_valid());
    }
}
