#![allow(dead_code, reason = "each test binary uses some of these")]

use std::path::Path;

use kura_core::{ImageFilter, Library, LibraryPaths, Limits};

pub fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_dir(&entry.path(), &target);
        } else if entry.file_name() != "kura.lock" {
            std::fs::copy(entry.path(), &target).unwrap();
        }
    }
}

pub async fn assert_every_row_has_its_file(lib: &Library) {
    for image in lib.list(&ImageFilter::all()).await.unwrap() {
        assert!(lib.path_of(&image).exists(), "row {} without its file", image.name());
    }
}

pub fn quick() -> Limits {
    Limits { flush_pictures: false, ..Limits::default() }
}

pub async fn open_paths(paths: LibraryPaths) -> kura_core::Result<Library> {
    Library::open_with(paths, quick()).await
}
