//! Asking Tailscale who is calling, so a device signed in as you needs no code.
//!
//! Tailscale decides, on every connection, whether the caller is one of your
//! own devices, and Kura never stores the answer. What Kura keeps is only the
//! code pairings (`paired.json`) and the devices you removed (`blocked.json`).
//!
//! A caller is trusted through Tailscale when all of these hold:
//! 1. `sync.tailscale` is on;
//! 2. Tailscale is running;
//! 3. the connection came in on one of this device's Tailscale addresses;
//! 4. the caller's address is one a tailnet hands out (100.64.0.0/10 or
//!    fd7a:115c:a1e0::/48);
//! 5. `whois` names a node signed in as the same user as this one;
//! 6. that node isn't tagged;
//! 7. that node isn't this device itself (another account on this machine);
//! 8. nothing in `blocked.json` matches the node or the caller's certificate.
//!
//! This module checks 2 to 7 ([`Link::vouch`]); `Device::trust` checks 1 and 8
//! on every request.
//!
//! [`Cli`] is the only code that runs `tailscale`. Anything that goes wrong
//! with it (not installed, not running, hung) reads as "not over Tailscale",
//! and never grants trust.

use std::{
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use futures::future::BoxFuture;
use kura_core::ConfigFile;
use serde::{Deserialize, Serialize};
use tokio::process::Command;

use crate::error::blocking;

/// How long one `tailscale` command gets.
const CLI_TIMEOUT: Duration = Duration::from_secs(2);

/// How long "Tailscale isn't running" is believed before the CLI is asked again,
/// so a machine without Tailscale doesn't run it for every connection.
const OFF_FOR: Duration = Duration::from_secs(30);

/// Where `tailscale` lives, before the search path: the Linux package, a
/// manual or brew install, and the Mac apps' own binary.
const CLI_PATHS: [&str; 4] = [
    "/usr/bin/tailscale",
    "/usr/local/bin/tailscale",
    "/opt/homebrew/bin/tailscale",
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
];

/// Tailscale's stable name for a node. Unlike its key, it survives key rotation.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct NodeId(pub String);

/// The account a node is signed in as.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UserId(pub u64);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    pub id: NodeId,
    pub user: UserId,
    /// The short MagicDNS name, such as `arsene`.
    pub name: String,
    pub ips: Vec<IpAddr>,
    /// Tagged nodes belong to the tailnet, not to a person.
    pub tagged: bool,
    pub online: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Tailnet {
    Off {
        why: String,
        /// Whether Tailscale is on this machine at all. Not having it isn't worth mentioning.
        installed: bool,
    },
    Running {
        me: Node,
        /// The login name of `me`'s user, for people to read.
        login: String,
        peers: Vec<Node>,
    },
}

/// What Kura asks of Tailscale. Tests use a fake.
pub trait Tailscale: Send + Sync + 'static {
    fn status(&self) -> BoxFuture<'_, Tailnet>;

    /// The node that owns `ip`, if Tailscale knows one.
    fn whois(&self, ip: IpAddr) -> BoxFuture<'_, Option<Node>>;

    /// Whether `ip` is an address a tailnet hands out.
    fn is_tailnet_ip(&self, ip: IpAddr) -> bool {
        in_tailnet_range(ip)
    }
}

/// 100.64.0.0/10 and fd7a:115c:a1e0::/48, where Tailscale assigns addresses.
fn in_tailnet_range(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 0x40,
        IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

/// Whether `node` is another of the devices `me` belongs to (conditions 5 to 7).
pub(crate) fn is_mine(me: &Node, node: &Node) -> bool {
    node.user == me.user && !node.tagged && node.id != me.id
}

/// Where to dial `node` from `me`, on `port`, and the address of `me` to leave from.
/// IPv4 when both have one.
pub(crate) fn route(me: &Node, node: &Node, port: u16) -> Option<(SocketAddr, IpAddr)> {
    let mut theirs: Vec<IpAddr> = node.ips.clone();
    theirs.sort_by_key(IpAddr::is_ipv6);
    theirs.iter().find_map(|them| {
        let ours = me.ips.iter().find(|ip| ip.is_ipv4() == them.is_ipv4())?;
        Some((SocketAddr::new(*them, port), *ours))
    })
}

/// The peer of `me` that `host` names: its name, its MagicDNS name with or
/// without a domain, or one of its addresses. The case is ignored.
pub(crate) fn find_peer<'a>(peers: &'a [Node], host: &str) -> Option<&'a Node> {
    let host = host.trim_matches(['[', ']']).trim_end_matches('.');
    let ip: Option<IpAddr> = host.parse().ok();
    peers.iter().find(|node| match ip {
        Some(ip) => node.ips.contains(&ip),
        None => node.name.eq_ignore_ascii_case(host.split('.').next().unwrap_or_default()),
    })
}

/// Tailscale as the rest of sync uses it: the backend, and the setting that turns it on.
#[derive(Clone)]
pub struct Link {
    backend: Arc<dyn Tailscale>,
    config: ConfigFile,
}

impl Link {
    /// The `tailscale` command on this machine, with the setting kept in `config`.
    pub fn real(config: ConfigFile) -> Self {
        Self::new(Cli::default(), config)
    }

    pub fn new(backend: impl Tailscale, config: ConfigFile) -> Self {
        Self { backend: Arc::new(backend), config }
    }

    /// Whether `sync.tailscale` is on. It is read from the file each time, so a
    /// change takes effect at once. A setting that can't be read, or isn't true
    /// or false, turns it off.
    pub fn enabled(&self) -> bool {
        match self.config.get("sync.tailscale").as_ref().map(|v| v.as_deref()) {
            Ok(None | Some("true")) => true,
            Ok(Some("false")) => false,
            other => {
                kura_core::warn(format!("not syncing over Tailscale, sync.tailscale can't be read: {other:?}"));
                false
            }
        }
    }

    /// [`enabled`](Self::enabled) for async code: the file is read on a blocking
    /// thread. A read that couldn't run reads as off, as one that can't be parsed does.
    pub(crate) async fn is_enabled(&self) -> bool {
        let link = self.clone();
        blocking(move || Ok::<_, kura_core::Error>(link.enabled())).await.unwrap_or(false)
    }

    pub fn set_enabled(&self, on: bool) -> Result<(), kura_core::ConfigError> {
        self.config.set("sync.tailscale", if on { "true" } else { "false" })
    }

    pub async fn status(&self) -> Tailnet {
        self.backend.status().await
    }

    /// The node that is calling, when Tailscale vouches that it is one of this
    /// user's other devices (conditions 1 to 7; the block list is `Device::trust`'s).
    /// `local` and `peer` are the two ends of the connection.
    pub(crate) async fn vouch(&self, local: SocketAddr, peer: SocketAddr) -> Option<Node> {
        if !self.backend.is_tailnet_ip(peer.ip()) || !self.is_enabled().await {
            return None;
        }
        let Tailnet::Running { me, .. } = self.backend.status().await else { return None };
        let local = local.ip().to_canonical();
        if !me.ips.iter().any(|ip| ip.to_canonical() == local) {
            return None;
        }
        let node = self.backend.whois(peer.ip().to_canonical()).await?;
        is_mine(&me, &node).then_some(node)
    }
}

/// Runs the `tailscale` command.
struct Cli {
    /// Tried in order, then `tailscale` on the search path.
    paths: Vec<PathBuf>,
    timeout: Duration,
    /// When Tailscale was last found not running, so it isn't asked again for a while.
    off: Mutex<Option<(Instant, Tailnet)>>,
}

impl Default for Cli {
    fn default() -> Self {
        Self::at(CLI_PATHS.iter().map(PathBuf::from).chain([PathBuf::from("tailscale")]).collect(), CLI_TIMEOUT)
    }
}

impl Cli {
    fn at(paths: Vec<PathBuf>, timeout: Duration) -> Self {
        Self { paths, timeout, off: Mutex::new(None) }
    }

    /// The output of `tailscale <args>`: from the first copy that exists and
    /// succeeds. `Err` says whether any copy was found at all.
    async fn run(&self, args: &[&str]) -> Result<String, bool> {
        let mut found = false;
        for path in &self.paths {
            // A bare name is found on the search path, by the command itself.
            if path.is_absolute() && !path.exists() {
                continue;
            }
            let mut command = Command::new(path);
            // The Mac's standalone app opens its window instead of answering, unless told it is a CLI.
            command.args(args).env("TAILSCALE_BE_CLI", "1").stdin(Stdio::null()).stderr(Stdio::null());
            command.stdout(Stdio::piped()).kill_on_drop(true);
            let Ok(child) = command.spawn() else { continue };
            found = true;
            if let Ok(Ok(output)) = tokio::time::timeout(self.timeout, child.wait_with_output()).await
                && output.status.success()
            {
                return Ok(String::from_utf8_lossy(&output.stdout).into_owned());
            }
        }
        Err(found)
    }

    async fn ask_status(&self) -> Tailnet {
        match self.run(&["status", "--json"]).await {
            Ok(json) => parse_status(&json),
            Err(true) => Tailnet::Off { why: "Tailscale didn't answer".to_owned(), installed: true },
            Err(false) => Tailnet::Off { why: "Tailscale isn't installed".to_owned(), installed: false },
        }
    }
}

impl Tailscale for Cli {
    fn status(&self) -> BoxFuture<'_, Tailnet> {
        Box::pin(async move {
            let recent = self.off.lock().expect("no panics while held").clone();
            if let Some((at, off)) = recent
                && at.elapsed() < OFF_FOR
            {
                return off;
            }
            let state = self.ask_status().await;
            *self.off.lock().expect("no panics while held") =
                matches!(state, Tailnet::Off { .. }).then(|| (Instant::now(), state.clone()));
            state
        })
    }

    fn whois(&self, ip: IpAddr) -> BoxFuture<'_, Option<Node>> {
        Box::pin(async move {
            let ip = ip.to_string();
            parse_whois(&self.run(&["whois", "--json", &ip]).await.ok()?)
        })
    }
}

#[derive(Deserialize)]
struct StatusJson {
    #[serde(rename = "BackendState", default)]
    state: String,
    #[serde(rename = "Self")]
    me: Option<StatusNode>,
    #[serde(rename = "Peer", default)]
    peers: std::collections::BTreeMap<String, StatusNode>,
    #[serde(rename = "User", default)]
    users: std::collections::BTreeMap<String, StatusUser>,
}

#[derive(Deserialize)]
struct StatusUser {
    #[serde(rename = "LoginName", default)]
    login: String,
}

#[derive(Deserialize)]
struct StatusNode {
    #[serde(rename = "ID")]
    id: String,
    #[serde(rename = "UserID", default)]
    user: u64,
    #[serde(rename = "HostName", default)]
    host: String,
    #[serde(rename = "DNSName", default)]
    dns: String,
    #[serde(rename = "TailscaleIPs", default)]
    ips: Vec<IpAddr>,
    #[serde(rename = "Tags", default)]
    tags: Option<Vec<String>>,
    #[serde(rename = "Online", default)]
    online: bool,
}

impl StatusNode {
    fn into_node(self) -> Node {
        // The host name an iPhone reports is "localhost"; its MagicDNS name is the one people know.
        let dns = self.dns.trim_end_matches('.').split('.').next().unwrap_or_default().to_owned();
        let name = if dns.is_empty() { self.host } else { dns };
        Node {
            id: NodeId(self.id),
            user: UserId(self.user),
            name,
            ips: self.ips,
            tagged: self.tags.is_some_and(|tags| !tags.is_empty()),
            online: self.online,
        }
    }
}

/// What `tailscale status --json` says. Anything but a running Tailscale is `Off`.
fn parse_status(json: &str) -> Tailnet {
    let off = |why: &str| Tailnet::Off { why: why.to_owned(), installed: true };
    let Ok(status) = serde_json::from_str::<StatusJson>(json) else {
        return off("Tailscale's status isn't something Kura understands");
    };
    if status.state != "Running" {
        return off(&match status.state.as_str() {
            "NeedsLogin" | "NoState" => "Tailscale needs you to sign in".to_owned(),
            "Stopped" => "Tailscale is turned off".to_owned(),
            other => format!("Tailscale is {}", other.to_lowercase()),
        });
    }
    let Some(me) = status.me else { return off("Tailscale doesn't say which device this is") };
    let login = status.users.get(&me.user.to_string()).map(|u| u.login.clone()).unwrap_or_default();
    let peers = status.peers.into_values().map(StatusNode::into_node).collect();
    Tailnet::Running { me: me.into_node(), login, peers }
}

#[derive(Deserialize)]
struct WhoisJson {
    #[serde(rename = "Node")]
    node: WhoisNode,
}

#[derive(Deserialize)]
struct WhoisNode {
    #[serde(rename = "StableID")]
    id: String,
    #[serde(rename = "User", default)]
    user: u64,
    #[serde(rename = "Name", default)]
    dns: String,
    #[serde(rename = "ComputedName", default)]
    computed: String,
    #[serde(rename = "Addresses", default)]
    addresses: Vec<String>,
    #[serde(rename = "Tags", default)]
    tags: Option<Vec<String>>,
    #[serde(rename = "Online", default)]
    online: Option<bool>,
}

/// The node `tailscale whois --json` names, or `None` for anything else.
fn parse_whois(json: &str) -> Option<Node> {
    let node = serde_json::from_str::<WhoisJson>(json).ok()?.node;
    let dns = node.dns.trim_end_matches('.').split('.').next().unwrap_or_default().to_owned();
    let name = if dns.is_empty() { node.computed } else { dns };
    // Addresses come as `100.64.0.1/32`.
    let ips = node.addresses.iter().filter_map(|a| a.split('/').next()?.parse().ok()).collect();
    Some(Node {
        id: NodeId(node.id),
        user: UserId(node.user),
        name,
        ips,
        tagged: node.tags.is_some_and(|tags| !tags.is_empty()),
        online: node.online.unwrap_or(false),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_tailnet_ranges_are_only_the_cgnat_block_and_tailscales_ula() {
        let yes = |ip: &str| in_tailnet_range(ip.parse().unwrap());
        assert!(yes("100.64.0.1") && yes("100.122.236.77") && yes("100.127.255.254"));
        assert!(yes("fd7a:115c:a1e0::112f:ec4f") && yes("::ffff:100.103.130.84"));
        assert!(!yes("100.63.255.255") && !yes("100.128.0.1") && !yes("192.168.0.73") && !yes("127.0.0.1"));
        assert!(!yes("fd7a:115c:a1e1::1") && !yes("fe80::1") && !yes("::1"));
    }

    #[test]
    fn the_setting_is_on_by_default_and_a_setting_that_cannot_be_read_turns_it_off() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("config.toml");
        let enabled = |text: &str| {
            std::fs::write(&file, text).unwrap();
            Link::real(ConfigFile::at(&file)).enabled()
        };
        assert!(enabled("") && enabled("[sync]\ntailscale = true\n"));
        assert!(!enabled("[sync]\ntailscale = false\n"));
        assert!(!enabled("[sync]\ntailscale = \"yes\"\n") && !enabled("sync = ["));
        // Another setting being wrong doesn't touch it.
        assert!(enabled("library = \"relative\"\n"));
    }

    // Captured from `tailscale status --json` and `whois --json` on arsene, with the login
    // changed to me@example.com and the endpoints and keys dropped.
    const STATUS: &str = include_str!("../tests/fixtures/tailscale/status.arsene.json");
    const WHOIS_MACBOOK: &str = include_str!("../tests/fixtures/tailscale/whois.macbook.json");
    const WHOIS_SELF: &str = include_str!("../tests/fixtures/tailscale/whois.arsene.json");

    /// `json` with `edit` applied to it.
    fn edited(json: &str, edit: impl FnOnce(&mut serde_json::Value)) -> String {
        let mut value: serde_json::Value = serde_json::from_str(json).unwrap();
        edit(&mut value);
        value.to_string()
    }

    #[test]
    fn a_running_status_names_me_my_login_and_the_peers() {
        let Tailnet::Running { me, login, peers } = parse_status(STATUS) else { panic!("not running") };
        assert_eq!(
            (me.name.as_str(), me.id.0.as_str(), me.user),
            ("arsene", "nnk9C9U6jc11CNTRL", UserId(1340213473388163))
        );
        assert_eq!(me.ips, ["100.122.236.77".parse::<IpAddr>().unwrap(), "fd7a:115c:a1e0::112f:ec4f".parse().unwrap()]);
        assert_eq!(login, "me@example.com");
        let mut names: Vec<_> = peers.iter().map(|p| p.name.as_str()).collect();
        names.sort_unstable();
        // The iPhone reports its host name as "localhost": its MagicDNS name is used.
        assert_eq!(names, ["douglass-macbook-pro", "iphone-15-pro-max", "macbook-rex"]);
        assert!(peers.iter().all(|p| p.user == me.user && !p.tagged && p.online && is_mine(&me, p)));
    }

    #[test]
    fn a_tailscale_that_isnt_running_is_off_with_the_reason() {
        let off = |state: &str| parse_status(&edited(STATUS, |v| v["BackendState"] = state.into()));
        let why = |state: &str| match off(state) {
            Tailnet::Off { why, installed: true } => why,
            other => panic!("{other:?}"),
        };
        assert_eq!(why("Stopped"), "Tailscale is turned off");
        assert_eq!(why("NeedsLogin"), "Tailscale needs you to sign in");
        assert_eq!(why("Starting"), "Tailscale is starting");
        for junk in ["", "not json", "{}", "[]", r#"{"BackendState":"Running"}"#] {
            assert!(matches!(parse_status(junk), Tailnet::Off { .. }), "{junk}");
        }
    }

    #[test]
    fn tagged_and_other_users_nodes_are_not_mine_and_nor_is_this_device() {
        let Tailnet::Running { me, .. } = parse_status(STATUS) else { panic!("not running") };
        let status = edited(STATUS, |v| {
            for (i, peer) in v["Peer"].as_object_mut().unwrap().values_mut().enumerate() {
                match i {
                    0 => peer["Tags"] = serde_json::json!(["tag:server"]),
                    1 => peer["UserID"] = 42.into(),
                    _ => {}
                }
            }
        });
        let Tailnet::Running { peers, .. } = parse_status(&status) else { panic!("not running") };
        let mine: Vec<_> = peers.iter().filter(|p| is_mine(&me, p)).collect();
        assert_eq!(mine.len(), 1, "{peers:?}");
        assert_eq!(peers.iter().filter(|p| p.tagged).count(), 1);
        assert!(!is_mine(&me, &me), "this device is not another of mine");
    }

    #[test]
    fn peers_are_found_by_name_domain_or_address_and_dialed_over_the_same_family() {
        let Tailnet::Running { me, peers, .. } = parse_status(STATUS) else { panic!("not running") };
        let found = |host: &str| find_peer(&peers, host).map(|n| n.name.as_str());
        for host in [
            "douglass-macbook-pro",
            "Douglass-MacBook-Pro",
            "douglass-macbook-pro.tail828c71.ts.net.",
            "100.103.130.84",
            "[fd7a:115c:a1e0::382f:8255]",
        ] {
            assert_eq!(found(host), Some("douglass-macbook-pro"), "{host}");
        }
        for host in ["douglass", "100.103.130.85", "192.168.0.59", ""] {
            assert_eq!(found(host), None, "{host}");
        }
        let macbook = find_peer(&peers, "douglass-macbook-pro").unwrap();
        let (remote, local) = route(&me, macbook, 17879).unwrap();
        assert_eq!(
            (remote.to_string().as_str(), local.to_string().as_str()),
            ("100.103.130.84:17879", "100.122.236.77")
        );
        let v6_only = Node { ips: vec!["fd7a:115c:a1e0::382f:8255".parse().unwrap()], ..macbook.clone() };
        let (remote, local) = route(&me, &v6_only, 7879).unwrap();
        assert_eq!(
            (remote.to_string().as_str(), local.to_string().as_str()),
            ("[fd7a:115c:a1e0::382f:8255]:7879", "fd7a:115c:a1e0::112f:ec4f")
        );
        assert_eq!(route(&me, &Node { ips: vec![], ..macbook.clone() }, 7879), None);
    }

    #[test]
    fn whois_names_the_node_that_owns_an_address() {
        let node = parse_whois(WHOIS_MACBOOK).unwrap();
        assert_eq!((node.name.as_str(), node.id.0.as_str()), ("douglass-macbook-pro", "nk6NYDjzHj11CNTRL"));
        assert_eq!(node.user, UserId(1340213473388163));
        assert_eq!(
            node.ips,
            ["100.103.130.84".parse::<IpAddr>().unwrap(), "fd7a:115c:a1e0::382f:8255".parse().unwrap()]
        );
        assert!(node.online && !node.tagged);
        assert_eq!(parse_whois(WHOIS_SELF).unwrap().name, "arsene");

        let tagged = edited(WHOIS_MACBOOK, |v| v["Node"]["Tags"] = serde_json::json!(["tag:server"]));
        assert!(parse_whois(&tagged).unwrap().tagged);
        let null_tags = edited(WHOIS_MACBOOK, |v| v["Node"]["Tags"] = serde_json::Value::Null);
        assert!(!parse_whois(&null_tags).unwrap().tagged);
        // "peer not found" is printed to stderr, with nothing on stdout.
        for junk in ["", "peer not found", "{}", r#"{"Node":null}"#] {
            assert_eq!(parse_whois(junk), None, "{junk}");
        }
    }

    /// The Mac's standalone app has to be told it is a CLI, or it opens its window.
    #[cfg(unix)]
    mod cli {
        use std::os::unix::fs::PermissionsExt;

        use super::*;

        fn script(dir: &std::path::Path, name: &str, body: &str) -> PathBuf {
            let path = dir.join(name);
            std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
            path
        }

        fn cli(paths: Vec<PathBuf>) -> Cli {
            Cli::at(paths, Duration::from_millis(300))
        }

        #[tokio::test]
        async fn a_missing_cli_is_off_and_not_installed() {
            let cli = cli(vec![PathBuf::from("/nonexistent/tailscale")]);
            let state = cli.status().await;
            assert!(matches!(state, Tailnet::Off { installed: false, .. }), "{state:?}");
            assert_eq!(cli.whois("100.64.0.1".parse().unwrap()).await, None);
        }

        #[tokio::test]
        async fn a_hung_cli_is_off_within_the_timeout() {
            let tmp = tempfile::tempdir().unwrap();
            let hung = script(tmp.path(), "tailscale", "sleep 30");
            let cli = cli(vec![hung]);
            let started = Instant::now();
            let state = cli.status().await;
            assert!(matches!(state, Tailnet::Off { installed: true, .. }), "{state:?}");
            assert_eq!(cli.whois("100.64.0.1".parse().unwrap()).await, None);
            assert!(started.elapsed() < Duration::from_secs(2), "{:?}", started.elapsed());
        }

        #[tokio::test]
        async fn the_cli_is_run_as_a_cli_and_a_failing_copy_falls_through_to_the_next() {
            let tmp = tempfile::tempdir().unwrap();
            let broken = script(tmp.path(), "broken", "exit 1");
            let fixture = format!("{}/tests/fixtures/tailscale/status.arsene.json", env!("CARGO_MANIFEST_DIR"));
            // It only answers when told it is a CLI, as the Mac's app does.
            let good = script(tmp.path(), "good", &format!("[ \"$TAILSCALE_BE_CLI\" = 1 ] || exit 1\ncat {fixture}"));
            let state = cli(vec![broken, good]).status().await;
            assert!(matches!(state, Tailnet::Running { .. }), "{state:?}");
        }

        #[tokio::test]
        async fn an_off_tailscale_is_not_asked_again_for_30_seconds() {
            let tmp = tempfile::tempdir().unwrap();
            let count = tmp.path().join("count");
            let counting = script(tmp.path(), "tailscale", &format!("echo run >> {}\nexit 1", count.display()));
            let cli = cli(vec![counting]);
            for _ in 0..5 {
                assert!(matches!(cli.status().await, Tailnet::Off { .. }));
            }
            assert_eq!(std::fs::read_to_string(count).unwrap().lines().count(), 1);
        }
    }
}
