use std::{
    io::{BufRead, BufReader, Read, Write},
    net::TcpStream,
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
};

struct Server {
    child: Child,
    stdin: Option<ChildStdin>,
    _stdout: BufReader<ChildStdout>,
    sync_address: String,
    url: String,
}

struct Shown {
    child: Child,
    link: String,
}

impl Drop for Shown {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

struct Kura {
    dir: tempfile::TempDir,
    server: Option<Server>,
}

impl Kura {
    fn new() -> Self {
        let dir = tempfile::Builder::new().prefix("k").tempdir().unwrap();
        std::fs::write(dir.path().join("config.toml"), "[sync]\ntailscale = false\n").unwrap();
        Self { dir, server: None }
    }

    /// Started only after the library holds its images: a running server pokes its paired devices
    /// whenever another process edits the library, and that would pull behind the test's back.
    fn serve(&mut self) {
        let mut child = Self::command(&self.dir)
            .args(["serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind", "127.0.0.1:0", "--exit-with-stdin"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let mut stdout = BufReader::new(child.stdout.take().unwrap());
        let mut sync_address = None;
        let ready = loop {
            let mut line = String::new();
            assert!(stdout.read_line(&mut line).unwrap() > 0, "the server exited before it was ready");
            if let Some(rest) = line.strip_prefix("kura-server: sync on ") {
                sync_address = rest.split(' ').next().map(str::to_owned);
            }
            if let Some(ready) = line.strip_prefix("kura-server ready ") {
                break ready.to_owned();
            }
        };
        let url = ready.split("\"url\":\"http://").nth(1).unwrap().split('"').next().unwrap().to_owned();
        let sync_address = sync_address.unwrap();
        self.server = Some(Server { child, stdin: Some(stdin), _stdout: stdout, sync_address, url });
    }

    fn server(&self) -> &Server {
        self.server.as_ref().expect("the server is running")
    }

    fn sync_address(&self) -> String {
        self.server().sync_address.clone()
    }

    fn command(dir: &tempfile::TempDir) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_kura"));
        command
            .arg("--library")
            .arg(dir.path().join("library"))
            .arg("--state")
            .arg(dir.path().join("state"))
            .env("KURA_CONFIG", dir.path().join("config.toml"))
            .env("KURA_LOOPBACK_ONLY", "1")
            .env_remove("KURA_STATE");
        command
    }

    fn run(&self, args: &[&str]) -> String {
        let output = Self::command(&self.dir).args(args).output().unwrap();
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(output.status.success(), "kura {args:?} failed: {stdout}{}", String::from_utf8_lossy(&output.stderr));
        stdout
    }

    fn show_link(&self) -> Shown {
        let mut child = Self::command(&self.dir).args(["sync", "pair"]).stdout(Stdio::piped()).spawn().unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines().map(Result::unwrap);
        let line = lines.find(|line| line.contains("kura://")).expect("`kura sync pair` prints its link");
        Shown { child, link: line.split('\'').nth(1).unwrap().to_owned() }
    }

    fn run_until_refused(&self, args: &[&str]) {
        while Self::command(&self.dir).args(args).output().unwrap().status.success() {}
    }

    fn png(&self, name: &str, seed: u8) -> String {
        let path = self.dir.path().join(name);
        image::RgbImage::from_pixel(4, 4, image::Rgb([seed, 7, 0])).save(&path).unwrap();
        path.to_str().unwrap().to_owned()
    }

    #[cfg(unix)]
    fn control(&self, method: &str, path: &str) -> String {
        let socket = self.dir.path().join("state/device/sync.sock");
        exchange(std::os::unix::net::UnixStream::connect(socket).unwrap(), method, path, None)
    }

    #[cfg(not(unix))]
    fn control(&self, method: &str, path: &str) -> String {
        let published = std::fs::read_to_string(self.dir.path().join("state/device/sync.control")).unwrap();
        let (token, port) = published.strip_prefix("tcp://").unwrap().split_once("@127.0.0.1:").unwrap();
        let stream = TcpStream::connect(("127.0.0.1", port.parse::<u16>().unwrap())).unwrap();
        exchange(stream, method, path, Some(token))
    }

    fn images(&self) -> String {
        exchange(TcpStream::connect(&self.server().url).unwrap(), "GET", "/images", None)
    }

    fn replica(&self) -> String {
        let status = self.run(&["sync", "status"]);
        status.lines().next().unwrap().strip_prefix("This library syncs as ").unwrap().to_owned()
    }

    fn stop(&mut self) {
        let mut server = self.server.take().unwrap();
        drop(server.stdin.take());
        let _ = server.child.wait();
    }

    fn list_sorted(&self) -> Vec<String> {
        let mut lines: Vec<String> = self.run(&["list"]).lines().map(str::to_owned).collect();
        lines.sort();
        lines
    }
}

impl Drop for Kura {
    fn drop(&mut self) {
        if let Some(server) = &mut self.server {
            let _ = server.child.kill();
            let _ = server.child.wait();
        }
    }
}

fn exchange(mut stream: impl Read + Write, method: &str, path: &str, token: Option<&str>) -> String {
    let auth = token.map(|token| format!("Authorization: Bearer {token}\r\n")).unwrap_or_default();
    write!(
        stream,
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\n{auth}Connection: close\r\nContent-Length: 0\r\n\r\n"
    )
    .unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).unwrap();
    let (head, body) = response.split_once("\r\n\r\n").unwrap();
    assert!(head.starts_with("HTTP/1.1 200"), "{method} {path}: {response}");
    body.to_owned()
}

fn field_is_null(body: &str, key: &str) -> bool {
    body.contains(&format!("\"{key}\":null"))
}

fn field(body: &str, key: &str) -> String {
    let after = body.split(&format!("\"{key}\":\"")).nth(1).unwrap_or_else(|| panic!("no {key} in {body}"));
    after.split('"').next().unwrap().to_owned()
}

fn only_device(body: &str, address: &str, last_synced: &str) -> String {
    let row =
        body.strip_prefix("{\"paired\":[{").and_then(|r| r.strip_suffix("}]}")).unwrap_or_else(|| panic!("{body}"));
    assert!(!row.contains("},{"), "one device: {body}");
    let paired_at = field(body, "paired_at");
    assert!(
        row.ends_with(&format!(
            "\"address\":\"{address}\",\"paired_at\":\"{paired_at}\",\"last_synced\":{last_synced},\"last_error\":null,\"problem\":null,\"trust\":[\"paired\"]"
        )),
        "{body}"
    );
    field(body, "short")
}

fn status_origins(status: &str, replica: &str) -> Vec<String> {
    let lines: Vec<&str> = status.lines().collect();
    assert_eq!(lines.len(), 5, "{status}");
    assert_eq!(lines[0], format!("This library syncs as {replica}"));
    assert_eq!(lines[1], "It holds edits from:");
    assert_eq!(lines[4], "2 edit(s) kept to pass on, 1 device(s) known");
    let mut origins: Vec<String> = lines[2..4]
        .iter()
        .map(|line| {
            let origin = line.strip_suffix("  (this library)").unwrap_or(line);
            origin.trim().strip_suffix("  up to #1").unwrap_or_else(|| panic!("{line:?}")).to_owned()
        })
        .collect();
    assert!(lines[2..4].iter().filter(|l| l.ends_with("  (this library)")).count() == 1, "{status}");
    origins.sort();
    origins
}

#[test]
fn pairing_and_pulling_two_real_instances_print_what_the_verify_kura_recipe_expects() {
    let mut a = Kura::new();
    let mut b = Kura::new();
    let (one, two) = (a.png("one.png", 1), b.png("two.png", 2));
    let _ = a.run(&["add", &one, "-n", "alpha", "-t", "cat"]);
    let _ = b.run(&["add", &two, "-n", "beta", "-t", "dog"]);

    a.serve();
    b.serve();
    let (a_address, b_address) = (a.sync_address(), b.sync_address());

    let shown = a.show_link();
    let link = shown.link.clone();
    assert!(link.starts_with(&format!("kura://pair?address={a_address}&key=")), "{link}");

    let a_here = a.control("GET", "/sync/device");
    let paired = b.run(&["sync", "pair", &link]);
    assert_eq!(paired, format!("Paired with {} ({}).\n", field(&a_here, "name"), field(&a_here, "short")));

    drop(shown);
    b.run_until_refused(&["sync", "pair", &link]);

    let b_here = b.control("GET", "/sync/device");
    let on_a = only_device(&a.control("GET", "/sync/devices"), &b_address, "null");
    let on_b = only_device(&b.control("GET", "/sync/devices"), &a_address, "null");
    assert_eq!((on_a.as_str(), on_b.as_str()), (field(&b_here, "short").as_str(), field(&a_here, "short").as_str()));

    let pulled = format!("Pulled from {a_address}: 1 edit(s) applied, 1 file(s) fetched\n");
    assert_eq!(b.run(&["sync", "pull", &a_address]), pulled);
    assert_eq!(b.list_sorted(), ["alpha  [cat]", "beta  [dog]"]);
    let pulled = format!("Pulled from {b_address}: 1 edit(s) applied, 1 file(s) fetched\n");
    assert_eq!(a.run(&["sync", "pull", &b_address]), pulled);
    assert_eq!(a.list_sorted(), ["alpha  [cat]", "beta  [dog]"]);

    let (a_images, b_images) = (a.images(), b.images());
    let hashes = |images: &str| images.matches("\"hash\":").count();
    assert_eq!((hashes(&a_images), hashes(&b_images)), (2, 2));
    for name in ["alpha", "beta"] {
        let row = |images: &str| {
            images
                .split("{\"hash\"")
                .find(|r| r.contains(&format!("\"name\":\"{name}\"")))
                .map(|r| r.split(",\"created_at").next().unwrap().to_owned())
        };
        assert_eq!(row(&a_images), row(&b_images), "{name}");
        assert!(row(&a_images).is_some());
    }
    let (a_replica, b_replica) = (a.replica(), b.replica());
    let mut both = vec![a_replica.clone(), b_replica.clone()];
    both.sort();
    assert_eq!(status_origins(&a.run(&["sync", "status"]), &a_replica), both);
    assert_eq!(status_origins(&b.run(&["sync", "status"]), &b_replica), both);

    let null = |kura: &Kura| field_is_null(&kura.control("GET", "/sync/devices"), "last_synced");
    assert!(null(&a) && null(&b), "a CLI pull leaves last_synced null");
    let round = b.control("POST", "/sync/now");
    assert!(!field_is_null(&round, "last_synced") && field_is_null(&round, "last_error"), "{round}");
    assert!(!null(&b));

    a.stop();
    let _ = b.run(&["tag", "beta", "bird"]);
    let pulled = format!("Pulled from {b_address}: 1 edit(s) applied, 0 file(s) fetched\n");
    assert_eq!(a.run(&["sync", "pull", &b_address]), pulled);
    assert_eq!(a.list_sorted(), ["alpha  [cat]", "beta  [bird, dog]"]);
    assert_eq!(a.list_sorted(), b.list_sorted());
}
