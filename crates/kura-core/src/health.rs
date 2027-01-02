use std::{collections::HashSet, path::PathBuf, time::Duration};

use crate::{model::ImageHash, store::files::PictureScan};

pub(crate) const STALE_STAGING: Duration = Duration::from_secs(60 * 60);
pub(crate) const KEEP_CHANGES: i64 = 10_000;
/// How long a deleted image stays restorable before `sweep` purges it.
pub(crate) const KEEP_TRASH_MS: u64 = 30 * 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct Health {
    pub missing_files: Vec<ImageHash>,
    pub orphan_files: Vec<PathBuf>,
    pub foreign_files: Vec<PathBuf>,
    pub stale_staging: Vec<PathBuf>,
    pub orphan_thumbnails: Vec<PathBuf>,
    pub old_changes: u64,
}

impl Health {
    pub fn is_clean(&self) -> bool {
        self.missing_files.is_empty()
            && self.orphan_files.is_empty()
            && self.stale_staging.is_empty()
            && self.orphan_thumbnails.is_empty()
            && self.old_changes == 0
    }
}

pub(crate) struct Findings {
    pub(crate) health: Health,
    pub(crate) orphans: Vec<(ImageHash, String)>,
}

pub(crate) fn compare(
    live_rows: Vec<(ImageHash, String)>,
    held_rows: Vec<(ImageHash, String)>,
    scan: PictureScan,
    thumbnails: Vec<(Option<ImageHash>, PathBuf)>,
    stale_staging: Vec<PathBuf>,
    old_changes: u64,
    path_of: impl Fn(&ImageHash, &str) -> PathBuf,
) -> Findings {
    let on_disk: HashSet<&(ImageHash, String)> = scan.stored.iter().collect();
    let held: HashSet<&(ImageHash, String)> = held_rows.iter().collect();
    let held_hashes: HashSet<&ImageHash> = held_rows.iter().map(|(hash, _)| hash).collect();

    let mut missing_files: Vec<ImageHash> =
        live_rows.iter().filter(|row| !on_disk.contains(row)).map(|(hash, _)| hash.clone()).collect();
    missing_files.sort_by(|a, b| a.as_str().cmp(b.as_str()));

    let mut orphans: Vec<(ImageHash, String)> =
        scan.stored.iter().filter(|file| !held.contains(file)).cloned().collect();
    orphans.sort_by(|a, b| a.0.as_str().cmp(b.0.as_str()).then_with(|| a.1.cmp(&b.1)));

    let mut orphan_thumbnails: Vec<PathBuf> = thumbnails
        .into_iter()
        .filter(|(hash, _)| hash.as_ref().is_none_or(|hash| !held_hashes.contains(hash)))
        .map(|(_, path)| path)
        .collect();
    orphan_thumbnails.sort();

    let mut foreign_files = scan.foreign;
    foreign_files.sort();
    let mut stale_staging = stale_staging;
    stale_staging.sort();

    Findings {
        health: Health {
            missing_files,
            orphan_files: orphans.iter().map(|(hash, ext)| path_of(hash, ext)).collect(),
            foreign_files,
            stale_staging,
            orphan_thumbnails,
            old_changes,
        },
        orphans,
    }
}
