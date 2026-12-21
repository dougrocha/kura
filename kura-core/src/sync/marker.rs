use std::{
    path::{Path, PathBuf},
    sync::{Mutex, PoisonError},
};

use scuttle_sync::ReplicaId;

#[derive(Debug, Clone)]
pub(crate) struct Marks {
    dir: PathBuf,
}

impl Marks {
    pub(crate) fn new(dir: PathBuf) -> Self {
        Self { dir }
    }

    fn path(&self, replica: ReplicaId) -> PathBuf {
        self.dir.join(replica.to_string())
    }

    pub(crate) fn read(&self, replica: ReplicaId) -> u64 {
        read(&self.path(replica))
    }

    pub(crate) fn remove(&self, replica: ReplicaId) {
        let _ = std::fs::remove_file(self.path(replica));
    }

    pub(crate) fn raise(&self, replica: ReplicaId, seq: u64) {
        static RAISING: Mutex<()> = Mutex::new(());
        let _turn = RAISING.lock().unwrap_or_else(PoisonError::into_inner);
        let path = self.path(replica);
        if read(&path) >= seq {
            return;
        }
        let result = std::fs::create_dir_all(&self.dir).and_then(|()| {
            let temp = path.with_extension("tmp");
            std::fs::write(&temp, seq.to_string())?;
            std::fs::rename(&temp, &path)
        });
        if let Err(e) = result {
            crate::warn(format!("couldn't update the sync mark in {}: {e}", self.dir.display()));
        }
    }
}

fn read(path: &Path) -> u64 {
    std::fs::read_to_string(path).ok().and_then(|s| s.trim().parse().ok()).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marks_only_go_up() {
        let tmp = tempfile::tempdir().unwrap();
        let marks = Marks::new(tmp.path().join("marks"));
        let id = ReplicaId::from_bytes([7; 32]);
        assert_eq!(marks.read(id), 0);
        marks.raise(id, 5);
        marks.raise(id, 3);
        assert_eq!(marks.read(id), 5);
    }
}
