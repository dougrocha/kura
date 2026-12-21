use std::process::Command;

#[test]
fn setting_a_caption_prints_what_the_verify_kura_search_recipe_expects() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let run = |args: &[&str]| {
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
        assert!(output.status.success(), "kura {args:?} failed: {}", String::from_utf8_lossy(&output.stderr));
        String::from_utf8(output.stdout).unwrap()
    };
    let path = root.join("one.png");
    image::RgbImage::from_pixel(4, 4, image::Rgb([1, 7, 0])).save(&path).unwrap();

    let _ = run(&["add", path.to_str().unwrap(), "-n", "alpha", "-t", "cat"]);
    assert_eq!(run(&["caption", "alpha", "volcano"]), "Updated the caption of alpha\n");
    assert_eq!(run(&["caption", "alpha", "volcano"]), "alpha already has that caption\n");
}
