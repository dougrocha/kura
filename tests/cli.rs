use std::{path::Path, process::Command};

struct Kura {
    dir: tempfile::TempDir,
}

impl Kura {
    fn new() -> Self {
        Self { dir: tempfile::tempdir().unwrap() }
    }

    fn run(&self, args: &[&str]) -> String {
        let root = self.dir.path();
        let output = Command::new(env!("CARGO_BIN_EXE_kura"))
            .env("KURA_LOOPBACK_ONLY", "1")
            .arg("--library")
            .arg(root.join("library"))
            .arg("--state")
            .arg(root.join("state"))
            .args(args)
            .env("KURA_CONFIG", root.join("config.toml"))
            .env_remove("KURA_STATE")
            .output()
            .unwrap();
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(output.status.success(), "kura {args:?} failed: {stdout}{}", String::from_utf8_lossy(&output.stderr));
        stdout
    }

    fn png(&self, name: &str, seed: u8) -> String {
        let path = self.dir.path().join(name);
        image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 7, 0])).save(&path).unwrap();
        path.to_str().unwrap().to_owned()
    }

    fn pictures(&self) -> Vec<String> {
        let dir = self.dir.path().join("library/pictures");
        let mut names: Vec<String> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap())
            .filter(|e| e.file_type().unwrap().is_file())
            .map(|e| e.file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }
}

fn hash_in(line: &str, prefix: &str) -> String {
    let rest = line.trim_end().strip_prefix(prefix).unwrap_or_else(|| panic!("{line:?} doesn't start with {prefix:?}"));
    let hash = rest.strip_prefix('(').and_then(|r| r.strip_suffix(')')).unwrap_or_else(|| panic!("{line:?}"));
    assert!(hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit()), "{line:?}");
    hash.to_owned()
}

#[test]
fn adding_listing_tagging_renaming_and_removing_print_what_the_verify_kura_recipe_expects() {
    let kura = Kura::new();
    let one = kura.png("one.png", 1);
    let two = kura.png("two.png", 2);

    let hash = hash_in(&kura.run(&["add", &one, "-n", "alpha", "-t", "cat"]), "Added: alpha ");
    assert_eq!(kura.pictures(), [format!("{hash}.png")]);

    let again = kura.run(&["add", &one, "-n", "other"]);
    assert_eq!(hash_in(&again, "Already stored as 'alpha' "), hash);
    assert_eq!(kura.run(&["list"]), "alpha  [cat]\n");

    let _ = kura.run(&["add", &two, "-n", "beta", "-t", "dog"]);
    assert_eq!(kura.run(&["list"]), "beta  [dog]\nalpha  [cat]\n", "newest first");
    assert_eq!(kura.run(&["list", "-t", "cat"]), "alpha  [cat]\n");
    assert_eq!(kura.run(&["tags"]), "cat (1)\ndog (1)\n");

    assert_eq!(kura.run(&["tag", "alpha", "bird"]), "Tagged alpha with bird\n");
    assert_eq!(kura.run(&["rename", "alpha", "gamma"]), "Renamed to gamma\n");
    assert_eq!(kura.run(&["list"]), "beta  [dog]\ngamma  [bird, cat]\n");

    assert_eq!(hash_in(&kura.run(&["remove", "gamma"]), "Removed: gamma "), hash);
    assert_eq!(kura.run(&["list"]), "beta  [dog]\n");
    assert_eq!(kura.run(&["doctor"]), "Library is healthy.\n");
    assert!(!Path::new(&kura.dir.path().join("library/pictures").join(format!("{hash}.png"))).exists());
}
