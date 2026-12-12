//! Checks on `.claude/skills/verify-kura/kv.sh`, the script agents use to drive
//! throwaway Kura instances. Each test enforces a rule the skill used to state in prose.

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
};

fn kv_sh() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join(".claude/skills/verify-kura/kv.sh")
}

/// The scratch and evidence folders kv.sh uses for one run id, removed on drop.
struct Run {
    id: String,
}

impl Run {
    fn new(test: &str) -> Self {
        let run = Self { id: format!("rt{}{test}", std::process::id()) };
        run.cleanup();
        run
    }

    fn scratch(&self) -> PathBuf {
        PathBuf::from(format!("/tmp/kv-{}", self.id))
    }

    fn evidence(&self) -> PathBuf {
        PathBuf::from(format!("/tmp/kura-verify/{}", self.id))
    }

    fn cleanup(&self) {
        let _ = fs::remove_dir_all(self.scratch());
        let _ = fs::remove_dir_all(self.evidence());
    }

    /// Runs kv.sh with a fake `rex` first on PATH that prints `screen` for
    /// `capture` and records every `send` in the returned log.
    fn kv(&self, args: &[&str], screen: &str) -> (Output, String) {
        let fake = tempfile::tempdir().unwrap();
        let screen_file = fake.path().join("screen");
        let log = fake.path().join("log");
        fs::write(&screen_file, screen).unwrap();
        let rex = fake.path().join("rex");
        fs::write(
            &rex,
            format!(
                "#!/bin/sh\ncase \"$1\" in\n  capture) cat '{}' ;;\n  send) echo \"$*\" >> '{}' ;;\nesac\n",
                screen_file.display(),
                log.display()
            ),
        )
        .unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&rex, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path = format!("{}:{}", fake.path().display(), std::env::var("PATH").unwrap_or_default());
        let output = Command::new("bash")
            .arg(kv_sh())
            .args(args)
            .env("KV_RUN", &self.id)
            .env("KV_TYPE_TRIES", "1")
            .env("PATH", path)
            .output()
            .unwrap();
        (output, fs::read_to_string(&log).unwrap_or_default())
    }

    fn with_tui(&self, name: &str) {
        let dir = self.scratch().join(name);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("env"), format!("KV_RUN={}\nKV_SOCK=\n", self.id)).unwrap();
        fs::write(dir.join("tui-block"), "block-1\n").unwrap();
    }
}

impl Drop for Run {
    fn drop(&mut self) {
        self.cleanup();
    }
}

const LIST_SCREEN: &str = "┌Images  [/] search  [r] rename──┐┌Preview─────────────┐\n│> alpha                          ││                    │\n";
const SEARCH_SCREEN: &str = "┌Images  [/] search  [r] rename──┐┌Preview─────────────┐\n│> alpha                          ││                    │\n┌Search  name, tags, text, #tag──┐\n│                                 │\n";

#[test]
fn kv_sh_uses_only_tools_macos_and_linux_both_have() {
    let script = fs::read_to_string(kv_sh()).unwrap();
    for (n, line) in script.lines().enumerate() {
        if line.trim_start().starts_with('#') {
            continue;
        }
        assert!(
            !line.contains("/proc"),
            "kv.sh:{}: macOS has no /proc; use ps and lsof (or ss) as `cmdline` and `listeners` do\n{line}",
            n + 1
        );
        let bare_setsid = line.match_indices("setsid").any(|(i, _)| !line[..i].ends_with("os."));
        assert!(
            !bare_setsid,
            "kv.sh:{}: macOS has no setsid command; start a session with python3's os.setsid as `cmd_up` does\n{line}",
            n + 1
        );
    }
}

#[test]
fn type_refuses_when_no_text_box_is_open() {
    let run = Run::new("typelist");
    run.with_tui("t");
    let (output, sent) = run.kv(&["type", "t", "cat"], LIST_SCREEN);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success(), "kv.sh type ran with no text box open: {stderr}");
    assert!(stderr.contains("press / first"), "the refusal should name the fix: {stderr}");
    assert_eq!(sent, "", "no keys may reach the list");
}

#[test]
fn type_sends_into_an_open_search_box() {
    let run = Run::new("typesearch");
    run.with_tui("t");
    let (output, sent) = run.kv(&["type", "t", "cat"], SEARCH_SCREEN);
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    assert_eq!(sent, "send -b block-1 cat\n");
}

#[test]
fn down_fails_when_evidence_holds_a_private_key() {
    let run = Run::new("downkey");
    fs::create_dir_all(run.scratch()).unwrap();
    let copied = run.evidence().join("sync/device.pem");
    fs::create_dir_all(copied.parent().unwrap()).unwrap();
    fs::write(&copied, "-----BEGIN PRIVATE KEY-----\nMC4CAQ\n-----END PRIVATE KEY-----\n").unwrap();
    let (output, _) = run.kv(&["down"], "");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success(), "kv.sh down passed with a key in the evidence: {stderr}");
    assert!(stderr.contains(&copied.display().to_string()), "the failure should name the file: {stderr}");

    fs::remove_file(&copied).unwrap();
    fs::create_dir_all(run.scratch()).unwrap();
    let (output, _) = run.kv(&["down"], "");
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
}
