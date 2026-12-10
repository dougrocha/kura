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

const CLI_TIMEOUT: Duration = Duration::from_secs(2);

const OFF_FOR: Duration = Duration::from_secs(30);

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
        installed: bool,
    },
    Running {
        me: Node,
        /// The login name of `me`'s user, for people to read.
        login: String,
        peers: Vec<Node>,
    },
}

pub trait Tailscale: Send + Sync + 'static {
    fn status(&self) -> BoxFuture<'_, Tailnet>;

    fn whois(&self, ip: IpAddr) -> BoxFuture<'_, Option<Node>>;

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

pub(crate) fn is_mine(me: &Node, node: &Node) -> bool {
    node.user == me.user && !node.tagged && node.id != me.id
}

pub(crate) fn route(me: &Node, node: &Node, port: u16) -> Option<(SocketAddr, IpAddr)> {
    let mut theirs: Vec<IpAddr> = node.ips.clone();
    theirs.sort_by_key(IpAddr::is_ipv6);
    theirs.iter().find_map(|them| {
        let ours = me.ips.iter().find(|ip| ip.is_ipv4() == them.is_ipv4())?;
        Some((SocketAddr::new(*them, port), *ours))
    })
}

pub(crate) fn find_peer<'a>(peers: &'a [Node], host: &str) -> Option<&'a Node> {
    let host = host.trim_matches(['[', ']']).trim_end_matches('.');
    let ip: Option<IpAddr> = host.parse().ok();
    peers.iter().find(|node| match ip {
        Some(ip) => node.ips.contains(&ip),
        None => node.name.eq_ignore_ascii_case(host.split('.').next().unwrap_or_default()),
    })
}

#[derive(Clone)]
pub struct Link {
    backend: Arc<dyn Tailscale>,
    config: ConfigFile,
}

impl Link {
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

struct Cli {
    paths: Vec<PathBuf>,
    timeout: Duration,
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

    async fn run(&self, args: &[&str]) -> Result<String, bool> {
        let mut found = false;
        for path in &self.paths {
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
        assert!(enabled("library = \"relative\"\n"));
    }

    const STATUS: &str = include_str!("../tests/fixtures/tailscale/status.arsene.json");
    const WHOIS_MACBOOK: &str = include_str!("../tests/fixtures/tailscale/whois.macbook.json");
    const WHOIS_SELF: &str = include_str!("../tests/fixtures/tailscale/whois.arsene.json");

    fn edited(json: &str, edit: impl FnOnce(&mut serde_json::Value)) -> String {
        let mut value: serde_json::Value = serde_json::from_str(json).unwrap();
        edit(&mut value);
        value.to_string()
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
        for junk in ["", "peer not found", "{}", r#"{"Node":null}"#] {
            assert_eq!(parse_whois(junk), None, "{junk}");
        }
    }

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
        async fn the_cli_is_run_as_a_cli_and_a_failing_copy_falls_through_to_the_next() {
            let tmp = tempfile::tempdir().unwrap();
            let broken = script(tmp.path(), "broken", "exit 1");
            let fixture = format!("{}/tests/fixtures/tailscale/status.arsene.json", env!("CARGO_MANIFEST_DIR"));
            let good = script(tmp.path(), "good", &format!("[ \"$TAILSCALE_BE_CLI\" = 1 ] || exit 1\ncat {fixture}"));
            let state = cli(vec![broken, good]).status().await;
            assert!(matches!(state, Tailnet::Running { .. }), "{state:?}");
        }
    }
}
