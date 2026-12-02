use std::collections::{BTreeMap, BTreeSet};

use scuttle_sync::Lww;

use super::{CaptionValue, ImageDoc};
use crate::{
    caption::{CaptionSource, Engine, Outcome},
    changes::ChangeKind,
    error::{Result, internal},
    model::{ImageHash, ImageName},
    store::{Query, WriteTx, files::Layout},
};

#[derive(Debug, Default)]
pub(crate) struct Projected {
    pub(crate) changed: bool,
    pub(crate) dropped: Vec<(ImageHash, String)>,
}

pub(crate) async fn project(tx: &mut WriteTx, layout: &Layout, hash: &ImageHash, doc: &ImageDoc) -> Result<Projected> {
    let current = row(tx, hash).await?;
    let view = match doc.view() {
        Some(view) if current.is_some() || has_file(layout, hash, &view.fixed.extension).await => Some(view),
        _ => None,
    };
    let mut out = Projected::default();
    let mut groups = Vec::new();
    if let Some(image) = &current {
        groups.push(image.name.clone());
        groups.extend(image.name.hash_suffix_base(hash));
    }

    let Some(view) = view else {
        if let Some(image) = current {
            let name = match (&doc.name, image.name.is_parked()) {
                (Some(wanted), true) => wanted.value().clone(),
                _ => image.name.clone(),
            };
            tx.delete_image(hash).await?;
            tx.record(ChangeKind::Deleted, hash, Some(name.as_str())).await?;
            out.changed = true;
            out.dropped.push((hash.clone(), image.extension));
            settle(tx, layout, groups, None).await?;
        }
        return Ok(out);
    };
    groups.push(view.name.value().clone());

    let Some(image) = current else {
        tx.insert_image(hash, &ImageName::parked(hash), &view.fixed.extension, Some(view.fixed.created_at)).await?;
        for tag in &view.tags {
            tx.insert_tag(hash, tag).await?;
        }
        sync_captions(tx, hash, view.ocr, view.manual, false).await?;
        settle(tx, layout, groups, Some(hash)).await?;
        let name = row(tx, hash).await?.map(|i| i.name).ok_or_else(|| internal("adding", "the new row vanished"))?;
        tx.record(ChangeKind::Added, hash, Some(name.as_str())).await?;
        out.changed = true;
        return Ok(out);
    };

    if image.created_at.as_second() != view.fixed.created_at.as_second() {
        tx.set_created_at(hash, view.fixed.created_at).await?;
        out.changed = true;
    }
    for tag in view.tags.iter().filter(|t| !image.tags.contains(t)) {
        tx.insert_tag(hash, tag).await?;
        tx.record(ChangeKind::Tagged, hash, Some(tag.as_str())).await?;
        out.changed = true;
    }
    for tag in image.tags.iter().filter(|t| !view.tags.contains(t)) {
        tx.delete_tag(hash, tag).await?;
        tx.record(ChangeKind::Untagged, hash, Some(tag.as_str())).await?;
        out.changed = true;
    }
    out.changed |= sync_captions(tx, hash, view.ocr, view.manual, true).await?;
    out.changed |= settle(tx, layout, groups, None).await?;
    Ok(out)
}

async fn row(tx: &mut WriteTx, hash: &ImageHash) -> Result<Option<crate::model::Image>> {
    Ok(tx.images(Query { hash: Some(hash.as_str()), ..Query::default() }).await?.pop())
}

async fn has_file(layout: &Layout, hash: &ImageHash, extension: &str) -> bool {
    tokio::fs::try_exists(layout.image_path(hash, extension)).await.unwrap_or(false)
}

async fn sync_captions(
    tx: &mut WriteTx,
    hash: &ImageHash,
    ocr: Option<&CaptionValue>,
    manual: Option<&CaptionValue>,
    record: bool,
) -> Result<bool> {
    let (ocr_row, manual_row) = tx.caption_rows(hash).await?;
    let mut changed = false;
    for (source, want, have) in
        [(CaptionSource::Ocr, ocr, ocr_row.as_ref()), (CaptionSource::Manual, manual, manual_row.as_ref())]
    {
        if want == have {
            continue;
        }
        let detail = match want {
            Some(value) => {
                let outcome = Outcome::from_row(value.text.clone());
                let engine = value.engine.clone().map(Engine::from_row);
                tx.put_caption(hash, source, &outcome, engine.as_ref()).await?;
                source.to_string()
            }
            None => {
                tx.delete_caption(hash, source).await?;
                format!("cleared:{source}")
            }
        };
        if record {
            tx.record(ChangeKind::Captioned, hash, Some(&detail)).await?;
        }
        changed = true;
    }
    Ok(changed)
}

const MAX_SETTLES: usize = 10_000;

/// Give every image asking for a name in `queue` the name the docs say it shows,
/// moving aside any image of another clash that holds one of those names.
async fn settle(
    tx: &mut WriteTx,
    layout: &Layout,
    mut queue: Vec<ImageName>,
    quiet: Option<&ImageHash>,
) -> Result<bool> {
    let mut done = BTreeSet::new();
    let mut before: BTreeMap<ImageHash, ImageName> = BTreeMap::new();
    for _ in 0..MAX_SETTLES {
        let Some(group) = queue.pop() else { break };
        if !done.insert(group.as_str().to_ascii_lowercase()) {
            continue;
        }
        let shown = shown_names(tx, layout, &group).await?;
        for (_, name) in &shown {
            let holder = tx.images(Query { name: Some(name.as_str()), ..Query::default() }).await?.pop();
            let Some(holder) = holder.filter(|h| shown.iter().all(|(hash, _)| *hash != h.hash)) else { continue };
            before.entry(holder.hash.clone()).or_insert_with(|| holder.name.clone());
            tx.park_name(&holder.hash).await?;
            if let Some(wanted) = tx.doc(&holder.hash).await?.and_then(|d| d.name) {
                done.remove(&wanted.value().as_str().to_ascii_lowercase());
                queue.push(wanted.value().clone());
            }
        }
        let mut moving = Vec::new();
        for (hash, name) in &shown {
            let Some(image) = row(tx, hash).await? else { continue };
            if image.name != *name {
                before.entry(hash.clone()).or_insert(image.name);
                tx.park_name(hash).await?;
                moving.push((hash, name));
            }
        }
        for (hash, name) in moving {
            tx.set_name(hash, name).await?;
        }
    }
    if !queue.is_empty() {
        return Err(internal("settling names", "names didn't settle"));
    }

    let mut changed = false;
    for (hash, old) in before {
        if Some(&hash) == quiet {
            continue;
        }
        if let Some(image) = row(tx, &hash).await?
            && image.name != old
            && !image.name.is_parked()
        {
            tx.record(ChangeKind::Renamed, &hash, Some(image.name.as_str())).await?;
            changed = true;
        }
    }
    Ok(changed)
}

/// The name each visible image asking for `group` shows. The one whose name has the
/// highest (stamp, hash) shows it, and the others show it with a suffix of their hash.
/// It depends on the docs alone, so every device settles a clash the same way.
async fn shown_names(tx: &mut WriteTx, layout: &Layout, group: &ImageName) -> Result<Vec<(ImageHash, ImageName)>> {
    let mut claimants: Vec<(ImageHash, Lww<ImageName>)> = Vec::new();
    for (hash, doc) in tx.docs_wanting(group.as_str()).await? {
        if visible(tx, layout, &hash, &doc).await?
            && let Some(name) = doc.name
        {
            claimants.push((hash, name));
        }
    }
    claimants.sort_by(|(a, an), (b, bn)| (bn.stamp(), b).cmp(&(an.stamp(), a)));
    let losers: Vec<ImageHash> = claimants.iter().skip(1).map(|(hash, _)| hash.clone()).collect();
    let mut out = Vec::with_capacity(claimants.len());
    for (i, (hash, name)) in claimants.iter().enumerate() {
        let shown =
            if i == 0 { name.value().clone() } else { suffixed(tx, layout, name.value(), hash, &losers).await? };
        out.push((hash.clone(), shown));
    }
    Ok(out)
}

/// `name-<hash prefix>`, with the shortest prefix no other loser of the clash
/// shares, skipping names a visible image asks for.
async fn suffixed(
    tx: &mut WriteTx,
    layout: &Layout,
    name: &ImageName,
    hash: &ImageHash,
    losers: &[ImageHash],
) -> Result<ImageName> {
    for len in [6, 12, 64] {
        let prefix = &hash.as_str()[..len];
        if losers.iter().any(|other| other != hash && other.as_str().starts_with(prefix)) {
            continue;
        }
        let candidate = name.with_hash_suffix(hash, len);
        if !asked_for(tx, layout, &candidate).await? {
            return Ok(candidate);
        }
    }
    let full = name.with_hash_suffix(hash, 64);
    let mut n = 2;
    loop {
        let candidate = full.with_suffix(n);
        if !asked_for(tx, layout, &candidate).await? {
            return Ok(candidate);
        }
        n += 1;
    }
}

async fn asked_for(tx: &mut WriteTx, layout: &Layout, name: &ImageName) -> Result<bool> {
    for (hash, doc) in tx.docs_wanting(name.as_str()).await? {
        if visible(tx, layout, &hash, &doc).await? {
            return Ok(true);
        }
    }
    Ok(false)
}

async fn visible(tx: &mut WriteTx, layout: &Layout, hash: &ImageHash, doc: &ImageDoc) -> Result<bool> {
    let Some(view) = doc.view() else { return Ok(false) };
    Ok(row(tx, hash).await?.is_some() || has_file(layout, hash, &view.fixed.extension).await)
}
