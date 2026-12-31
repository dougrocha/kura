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

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ImageDoc {
    #[serde(default)]
    pub(crate) fixed: Option<Fixed>,
    #[serde(default)]
    pub(crate) present: Option<Lww<bool>>,
    #[serde(default)]
    pub(crate) name: Option<Lww<ImageName>>,
    #[serde(default)]
    pub(crate) tags: LwwSet<Tag>,
    #[serde(default)]
    pub(crate) ocr: Option<Lww<Option<CaptionValue>>>,
    #[serde(default)]
    pub(crate) manual: Option<Lww<Option<CaptionValue>>>,
}

impl Merge for ImageDoc {
    fn merge_from(&mut self, other: &Self) -> bool {
        let fixed = self.fixed.merge_from(&other.fixed);
        let present = self.present.merge_from(&other.present);
        let name = self.name.merge_from(&other.name);
        let tags = self.tags.merge_from(&other.tags);
        let ocr = self.ocr.merge_from(&other.ocr);
        let manual = self.manual.merge_from(&other.manual);
        fixed | present | name | tags | ocr | manual
    }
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
            tags: self.tags.iter().cloned().collect(),
            ocr: self.caption(CaptionSource::Ocr),
            manual: self.caption(CaptionSource::Manual),
        })
    }

    fn is_kept(&self) -> bool {
        self.present.as_ref().is_some_and(|p| *p.value() || self.last_user_edit().is_some_and(|edit| edit > p.stamp()))
    }

    // Leaves out `ocr`: devices write it by themselves, so a scan would bring back a deleted image.
    fn last_user_edit(&self) -> Option<Stamp> {
        let name = self.name.iter().map(Lww::stamp);
        let tags = self.tags.entries().map(|(_, entry)| entry.stamp());
        let manual = self.manual.iter().map(Lww::stamp);
        name.chain(tags).chain(manual).max()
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
            let edit = if *present.value() { add.clone() } else { Some(Edit::Delete { image: image.clone() }) };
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
            (false, true, _, Some(last)) => edits.push((Edit::Delete { image: image.clone() }, last)),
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
        present.chain(name).chain(tags).chain(ocr).chain(manual)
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
        present.into_iter().chain(name).chain(tags).chain(ocr).chain(manual).collect()
    }

    pub(crate) fn is_valid(&self) -> bool {
        let caption = |source, field: &Option<Lww<Option<CaptionValue>>>| {
            field.as_ref().and_then(|c| c.value().as_ref()).is_none_or(|v| v.is_valid(source))
        };
        caption(CaptionSource::Ocr, &self.ocr) && caption(CaptionSource::Manual, &self.manual)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum Edit {
    Add { image: ImageHash, name: ImageName, extension: SafeExtension, created_at: Timestamp, tags: Vec<Tag> },
    Delete { image: ImageHash },
    Rename { image: ImageHash, name: ImageName },
    Tag { image: ImageHash, tag: Tag, present: bool },
    Caption { image: ImageHash, source: CaptionSource, value: Option<CaptionValue> },
}

impl Edit {
    pub(crate) fn image(&self) -> &ImageHash {
        match self {
            Self::Add { image, .. }
            | Self::Delete { image }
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
                for tag in tags {
                    doc.tags.insert(tag.clone(), stamp);
                }
            }
            Self::Delete { .. } => doc.present = Some(Lww::new(false, stamp)),
            Self::Rename { name, .. } => doc.name = Some(Lww::new(name.clone(), stamp)),
            Self::Tag { tag, present, .. } => {
                doc.tags.write(tag.clone(), *present, stamp);
            }
            Self::Caption { source, value, .. } => {
                let field = Some(Lww::new(value.clone(), stamp));
                match source {
                    CaptionSource::Ocr => doc.ocr = field,
                    CaptionSource::Manual => doc.manual = field,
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
        doc.merge_from(&Edit::Delete { image: hash() }.delta(Stamp::new(150, 0, ARSENE)));
        assert!(doc.view().is_none());
        doc.merge_from(&add("cat", 120, MAC));
        assert!(doc.view().is_none(), "an add older than the delete stays deleted");
        doc.merge_from(&add("cat", 300, MAC));
        assert!(doc.view().is_some());
    }

    #[test]
    fn a_repair_never_changes_whether_a_delete_or_an_edit_won_nor_undoes_a_rename_it_has_not_seen() {
        let fork = ReplicaId::from_bytes([3; 32]);
        let tag = Edit::Tag { image: hash(), tag: Tag::parse("cats").unwrap(), present: true };
        let caption = CaptionValue { text: "typed".into(), engine: None };
        let caption = Edit::Caption { image: hash(), source: CaptionSource::Manual, value: Some(caption) };
        let delete = Edit::Delete { image: hash() };
        let unseen = Edit::Rename { image: hash(), name: ImageName::parse("offline").unwrap() };
        let unseen = unseen.delta(Stamp::new(150, 0, ARSENE));
        let (early, late) = (Stamp::new(200, 0, MAC), Stamp::new(200, 1, MAC));
        for (lost, won) in [(&delete, &tag), (&delete, &caption), (&tag, &delete), (&caption, &delete)] {
            let shared = add("cat", 100, MAC);
            let mut mine = shared.clone();
            mine.merge_from(&lost.delta(early));
            mine.merge_from(&won.delta(late));
            let before = mine.view().is_some();
            for (forked, held) in [(early, won.delta(late)), (late, lost.delta(early))] {
                let mut peer = shared.clone();
                peer.merge_from(&held);
                peer.merge_from(&unseen);
                let mut healed = mine.clone();
                for (edit, stamp) in mine.reassert(&hash(), &[forked].into(), &held, fork) {
                    healed.merge_from(&edit.delta(stamp));
                    peer.merge_from(&edit.delta(stamp));
                }
                healed.merge_from(&unseen);
                for doc in [healed, peer] {
                    assert_eq!(doc.view().is_some(), before, "{won:?} won, {forked:?} was cut");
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
