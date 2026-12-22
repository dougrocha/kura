use std::{
    collections::HashMap,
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

const OFF_CACHE_TTL: Duration = Duration::from_secs(30);
const CLAIM_CACHE_TTL: Duration = Duration::from_secs(30);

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
    pub name: String,
    /// Its full MagicDNS name, such as `laptop.example.ts.net`.
    pub dns_name: Option<String>,
    pub ips: Vec<IpAddr>,
    /// Tagged nodes belong to the tailnet, not to a person.
    pub tagged: bool,
    pub online: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Tailnet {
    Off { why: String, installed: bool },
    Running { me: Node, login: String, peers: Vec<Node> },
}

pub trait Tailscale: Send + Sync + 'static {
    fn status(&self) -> BoxFuture<'_, Tailnet>;

    fn whois(&self, ip: IpAddr) -> BoxFuture<'_, Option<Node>>;
}

/// 100.64.0.0/10 and fd7a:115c:a1e0::/48, where Tailscale assigns addresses.
pub(crate) fn in_tailnet_range(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 0x40,
        IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

pub(crate) fn is_mine(me: &Node, node: &Node) -> bool {
    node.user == me.user && !node.tagged && node.id != me.id
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Route {
    pub(crate) remote: SocketAddr,
    pub(crate) local: IpAddr,
}

pub(crate) fn route(me: &Node, node: &Node, port: u16) -> Option<Route> {
    let mut theirs: Vec<IpAddr> = node.ips.clone();
    theirs.sort_by_key(IpAddr::is_ipv6);
    theirs.iter().find_map(|them| {
        let ours = me.ips.iter().find(|ip| ip.is_ipv4() == them.is_ipv4())?;
        Some(Route { remote: SocketAddr::new(*them, port), local: *ours })
    })
}

pub(crate) fn find_peer<'a>(peers: impl IntoIterator<Item = &'a Node>, host: &str) -> Option<&'a Node> {
    let host = host.trim_matches(['[', ']']).trim_end_matches('.');
    let ip: Option<IpAddr> = host.parse().ok();
    peers.into_iter().find(|node| match ip {
        Some(ip) => node.ips.contains(&ip),
        None if host.contains('.') => node.dns_name.as_deref().is_some_and(|dns| dns.eq_ignore_ascii_case(host)),
        None => node.name.eq_ignore_ascii_case(host),
    })
}

pub(crate) fn tunnel_address(interfaces: &[(String, IpAddr)], to: IpAddr) -> Option<IpAddr> {
    let (tunnel, _) = interfaces.iter().find(|(_, ip)| ip.is_ipv6() && in_tailnet_range(*ip))?;
    let mut ours = interfaces.iter().filter(|(name, ip)| name == tunnel && in_tailnet_range(*ip)).map(|(_, ip)| *ip);
    ours.find(|ip| ip.is_ipv4() == to.is_ipv4())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TailscaleSync {
    On,
    Off,
}

impl From<bool> for TailscaleSync {
    fn from(on: bool) -> Self {
        if on { Self::On } else { Self::Off }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TailnetClaim(Node);

impl TailnetClaim {
    pub(crate) fn node(&self) -> &Node {
        &self.0
    }
}

#[cfg(test)]
pub(crate) fn claim(node: Node) -> TailnetClaim {
    TailnetClaim(node)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) struct Arrival {
    local: IpAddr,
    caller: IpAddr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refusal {
    CallerNotOnTailnet,
    SettingOff,
    TailscaleOff,
    ArrivedOffTailnet,
    UnknownToTailscale,
    NotMine,
}

impl Arrival {
    pub(crate) fn new(local: SocketAddr, caller: SocketAddr) -> Self {
        Self { local: local.ip().to_canonical(), caller: caller.ip().to_canonical() }
    }

    fn caller_is_on_tailnet(&self) -> Result<(), Refusal> {
        in_tailnet_range(self.caller).then_some(()).ok_or(Refusal::CallerNotOnTailnet)
    }

    fn came_in_on_my_address(&self, tailnet: Tailnet) -> Result<Node, Refusal> {
        let Tailnet::Running { me, .. } = tailnet else { return Err(Refusal::TailscaleOff) };
        if me.ips.iter().any(|ip| ip.to_canonical() == self.local) { Ok(me) } else { Err(Refusal::ArrivedOffTailnet) }
    }

    fn caller_is_my_node(&self, me: &Node, whois: Option<Node>) -> Result<TailnetClaim, Refusal> {
        let node = whois.ok_or(Refusal::UnknownToTailscale)?;
        if is_mine(me, &node) { Ok(TailnetClaim(node)) } else { Err(Refusal::NotMine) }
    }
}

pub(crate) fn own_device<'a>(me: &Node, peers: &'a [Node], host: &str, port: u16) -> Option<(&'a Node, Route)> {
    let node = find_peer(peers.iter().filter(|node| is_mine(me, node)), host)?;
    Some((node, route(me, node, port)?))
}

type Claims = HashMap<Arrival, (Instant, Result<TailnetClaim, Refusal>)>;

#[derive(Clone)]
pub struct Link {
    backend: Arc<dyn Tailscale>,
    config: ConfigFile,
    claims: Arc<Mutex<Claims>>,
}

impl Link {
    pub fn real(config: ConfigFile) -> Self {
        Self::new(Cli::default(), config)
    }

    pub fn new(backend: impl Tailscale, config: ConfigFile) -> Self {
        Self { backend: Arc::new(backend), config, claims: Arc::default() }
    }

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

    pub(crate) async fn enabled_off_thread(&self) -> bool {
        let link = self.clone();
        blocking(move || Ok::<_, kura_core::Error>(link.enabled())).await.unwrap_or(false)
    }

    pub fn set_enabled(&self, on: bool) -> Result<(), kura_core::ConfigError> {
        self.config.set("sync.tailscale", if on { "true" } else { "false" })
    }

    pub async fn status(&self) -> Tailnet {
        self.backend.status().await
    }

    pub(crate) async fn claim(&self, arrival: Arrival) -> Result<TailnetClaim, Refusal> {
        arrival.caller_is_on_tailnet()?;
        if !self.enabled_off_thread().await {
            return Err(Refusal::SettingOff);
        }
        self.claim_at(arrival, crate::clock::now()).await
    }

    async fn claim_at(&self, arrival: Arrival, now: Instant) -> Result<TailnetClaim, Refusal> {
        let kept = self.claims.lock().expect("no panics while held").get(&arrival).cloned();
        if let Some((at, claim)) = kept
            && now.saturating_duration_since(at) < CLAIM_CACHE_TTL
        {
            return claim;
        }
        let claim = match arrival.came_in_on_my_address(self.backend.status().await) {
            Ok(me) => arrival.caller_is_my_node(&me, self.backend.whois(arrival.caller).await),
            Err(refusal) => Err(refusal),
        };
        let mut claims = self.claims.lock().expect("no panics while held");
        claims.retain(|_, (at, _)| now.saturating_duration_since(*at) < CLAIM_CACHE_TTL);
        claims.insert(arrival, (now, claim.clone()));
        claim
    }
}

struct Cli {
    paths: Vec<PathBuf>,
    timeout: Duration,
    cached_off: Mutex<Option<(Instant, Tailnet)>>,
}

enum Unanswered {
    NotInstalled,
    DidntAnswer,
}

impl Default for Cli {
    fn default() -> Self {
        Self::at(CLI_PATHS.iter().map(PathBuf::from).chain([PathBuf::from("tailscale")]).collect(), CLI_TIMEOUT)
    }
}

impl Cli {
    fn at(paths: Vec<PathBuf>, timeout: Duration) -> Self {
        Self { paths, timeout, cached_off: Mutex::new(None) }
    }

    #[expect(clippy::disallowed_methods, reason = "the one place that runs commands")]
    async fn run(&self, args: &[&str]) -> Result<String, Unanswered> {
        let mut unanswered = Unanswered::NotInstalled;
        for path in &self.paths {
            if path.is_absolute() && !path.exists() {
                continue;
            }
            let mut command = Command::new(path);
            // The Mac's standalone app opens its window instead of answering, unless told it is a CLI.
            command.args(args).env("TAILSCALE_BE_CLI", "1").stdin(Stdio::null()).stderr(Stdio::null());
            command.stdout(Stdio::piped()).kill_on_drop(true);
            let Ok(child) = command.spawn() else { continue };
            unanswered = Unanswered::DidntAnswer;
            if let Ok(Ok(output)) = tokio::time::timeout(self.timeout, child.wait_with_output()).await
                && output.status.success()
            {
                return Ok(String::from_utf8_lossy(&output.stdout).into_owned());
            }
        }
        Err(unanswered)
    }

    async fn ask_status(&self) -> Tailnet {
        match self.run(&["status", "--json"]).await {
            Ok(json) => parse_status(&json),
            Err(Unanswered::DidntAnswer) => Tailnet::Off { why: "Tailscale didn't answer".to_owned(), installed: true },
            Err(Unanswered::NotInstalled) => {
                Tailnet::Off { why: "Tailscale isn't installed".to_owned(), installed: false }
            }
        }
    }
}

impl Tailscale for Cli {
    fn status(&self) -> BoxFuture<'_, Tailnet> {
        Box::pin(async move {
            let recent = self.cached_off.lock().expect("no panics while held").clone();
            if let Some((at, off)) = recent
                && at.elapsed() < OFF_CACHE_TTL
            {
                return off;
            }
            let state = self.ask_status().await;
            *self.cached_off.lock().expect("no panics while held") =
                matches!(state, Tailnet::Off { .. }).then(|| (crate::clock::now(), state.clone()));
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
        let dns_name = full_dns_name(&self.dns);
        let name = dns_name.as_deref().and_then(|dns| dns.split('.').next()).map_or(self.host, str::to_owned);
        Node {
            id: NodeId(self.id),
            user: UserId(self.user),
            name,
            dns_name,
            ips: self.ips,
            tagged: self.tags.is_some_and(|tags| !tags.is_empty()),
            online: self.online,
        }
    }
}

fn full_dns_name(dns: &str) -> Option<String> {
    Some(dns.trim_end_matches('.')).filter(|dns| !dns.is_empty()).map(str::to_owned)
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
    let dns_name = full_dns_name(&node.dns);
    let name = dns_name.as_deref().and_then(|dns| dns.split('.').next()).map_or(node.computed, str::to_owned);
    // Addresses come as `100.64.0.1/32`.
    let ips = node.addresses.iter().filter_map(|a| a.split('/').next()?.parse().ok()).collect();
    Some(Node {
        id: NodeId(node.id),
        user: UserId(node.user),
        name,
        dns_name,
        ips,
        tagged: node.tags.is_some_and(|tags| !tags.is_empty()),
        online: node.online.unwrap_or(false),
    })
}

#[cfg(test)]
mod tests {
    use std::{
        net::Ipv4Addr,
        sync::atomic::{AtomicUsize, Ordering},
    };

    use super::*;
    use crate::{
        device::{Blocked, Device, Fingerprint, Trust},
        tls::Caller,
    };

    #[test]
    fn the_tailnet_ranges_are_only_the_cgnat_block_and_tailscales_ula() {
        let yes = |ip: &str| in_tailnet_range(ip.parse().unwrap());
        assert!(yes("100.64.0.1") && yes("100.100.0.1") && yes("100.127.255.254"));
        assert!(yes("fd7a:115c:a1e0::1234:5678") && yes("::ffff:100.101.102.103"));
        assert!(!yes("100.63.255.255") && !yes("100.128.0.1") && !yes("192.168.0.73") && !yes("127.0.0.1"));
        assert!(!yes("fd7a:115c:a1e1::1") && !yes("fe80::1") && !yes("::1"));
    }

    #[test]
    fn a_phones_tunnel_is_the_interface_with_tailscales_own_range_and_never_the_carriers() {
        let on = |name: &str, ip: &str| (name.to_owned(), ip.parse::<IpAddr>().unwrap());
        let carrier = [on("pdp_ip0", "100.70.1.2"), on("en0", "192.168.0.5"), on("utun3", "fe80::1")];
        let to = |interfaces: &[_], ip: &str| tunnel_address(interfaces, ip.parse().unwrap()).map(|ip| ip.to_string());
        assert_eq!(to(&carrier, "100.64.0.2"), None);
        assert_eq!(to(&[], "100.64.0.2"), None);

        let tailscale = [&carrier[..], &[on("utun4", "100.64.0.9"), on("utun4", "fd7a:115c:a1e0::9")]].concat();
        assert_eq!(to(&tailscale, "100.64.0.2").as_deref(), Some("100.64.0.9"));
        assert_eq!(to(&tailscale, "fd7a:115c:a1e0::2").as_deref(), Some("fd7a:115c:a1e0::9"));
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

    const STATUS: &str = r#"{
        "BackendState": "Running",
        "Self": {
            "ID": "nServer", "UserID": 1, "HostName": "server", "DNSName": "server.example.ts.net.",
            "TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::2"], "Online": true
        },
        "Peer": {
            "nodekey:laptop": {
                "ID": "nLaptop", "UserID": 1, "HostName": "Laptop", "DNSName": "laptop.example.ts.net.",
                "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"], "Online": true
            }
        },
        "User": { "1": { "LoginName": "me@example.com" } }
    }"#;
    const WHOIS_LAPTOP: &str = r#"{
        "Node": {
            "StableID": "nLaptop", "User": 1, "Name": "laptop.example.ts.net.", "ComputedName": "laptop",
            "Addresses": ["100.64.0.1/32", "fd7a:115c:a1e0::1/128"], "Online": true
        }
    }"#;

    fn edited(json: &str, edit: impl FnOnce(&mut serde_json::Value)) -> String {
        let mut value: serde_json::Value = serde_json::from_str(json).unwrap();
        edit(&mut value);
        value.to_string()
    }

    #[test]
    fn peers_are_found_by_name_domain_or_address_and_dialed_over_the_same_family() {
        let Tailnet::Running { me, peers, .. } = parse_status(STATUS) else { panic!("not running") };
        let found = |host: &str| find_peer(&peers, host).map(|n| n.name.as_str());
        for host in ["laptop", "Laptop", "laptop.example.ts.net.", "100.64.0.1", "[fd7a:115c:a1e0::1]"] {
            assert_eq!(found(host), Some("laptop"), "{host}");
        }
        for host in ["lap", "laptop.other.ts.net", "100.64.0.9", "192.168.0.59", ""] {
            assert_eq!(found(host), None, "{host}");
        }
        let laptop = find_peer(&peers, "laptop").unwrap();
        let Route { remote, local } = route(&me, laptop, 17879).unwrap();
        assert_eq!((remote.to_string().as_str(), local.to_string().as_str()), ("100.64.0.1:17879", "100.64.0.2"));
        let v6_only = Node { ips: vec!["fd7a:115c:a1e0::1".parse().unwrap()], ..laptop.clone() };
        let Route { remote, local } = route(&me, &v6_only, 7879).unwrap();
        assert_eq!(
            (remote.to_string().as_str(), local.to_string().as_str()),
            ("[fd7a:115c:a1e0::1]:7879", "fd7a:115c:a1e0::2")
        );
        assert_eq!(route(&me, &Node { ips: vec![], ..laptop.clone() }, 7879), None);
    }

    #[test]
    fn only_a_device_of_mine_that_has_a_route_is_found_to_pair_without_a_code() {
        let Tailnet::Running { me, peers, .. } = parse_status(STATUS) else { panic!("not running") };
        let laptop = find_peer(&peers, "laptop").unwrap().clone();
        let found = |peers: &[Node], host: &str| {
            own_device(&me, peers, host, 7879).map(|(node, route)| (node.name.clone(), route.remote.to_string()))
        };
        let own = |name: &str, address: &str| Some((name.to_owned(), address.to_owned()));
        assert_eq!(found(&peers, "LAPTOP"), own("laptop", "100.64.0.1:7879"));
        assert_eq!(found(&peers, "100.64.0.1"), own("laptop", "100.64.0.1:7879"));
        for host in ["nobody", "192.168.0.5"] {
            assert_eq!(found(&peers, host), None, "{host}");
        }
        let other_user = Node { user: UserId(2), ..laptop.clone() };
        let tagged = Node { tagged: true, ..laptop.clone() };
        let no_address = Node { ips: vec![], ..laptop.clone() };
        assert_eq!(found(&[other_user.clone(), laptop.clone()], "laptop"), own("laptop", "100.64.0.1:7879"));
        for peer in [other_user, tagged, no_address] {
            assert_eq!(found(&[peer], "laptop"), None);
        }
    }

    struct Scripted {
        tailnet: Tailnet,
        whois: Option<Node>,
        runs: Arc<AtomicUsize>,
    }

    impl Tailscale for Scripted {
        fn status(&self) -> BoxFuture<'_, Tailnet> {
            self.runs.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { self.tailnet.clone() })
        }

        fn whois(&self, _: IpAddr) -> BoxFuture<'_, Option<Node>> {
            self.runs.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { self.whois.clone() })
        }
    }

    struct Scene {
        me: Node,
        caller: Node,
        local: IpAddr,
        peer: IpAddr,
        running: bool,
        setting: bool,
        whois_knows_the_caller: bool,
        blocked: Vec<Blocked>,
    }

    struct Decision {
        claim: Result<TailnetClaim, Refusal>,
        trust: Option<Trust>,
        tailscale_runs: usize,
    }

    fn fp(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    impl Scene {
        fn all_conditions_met() -> Self {
            let node = |n: u8, name: &str| Node {
                id: NodeId(name.into()),
                user: UserId(1),
                name: name.into(),
                dns_name: None,
                ips: vec![Ipv4Addr::new(100, 64, 0, n).into()],
                tagged: false,
                online: true,
            };
            let (me, caller) = (node(3, "laptop"), node(2, "arsene"));
            Self {
                local: me.ips[0],
                peer: caller.ips[0],
                me,
                caller,
                running: true,
                setting: true,
                whois_knows_the_caller: true,
                blocked: Vec::new(),
            }
        }

        fn blocked(&self, fingerprint: Fingerprint, node: Option<NodeId>) -> Blocked {
            Blocked { fingerprint, node, name: "arsene".into(), at: jiff::Timestamp::now() }
        }

        async fn decide(&self) -> Decision {
            let tmp = tempfile::tempdir().unwrap();
            let device = Device::open(tmp.path()).unwrap();
            let tailnet = match self.running {
                true => Tailnet::Running {
                    me: self.me.clone(),
                    login: "me@example.com".into(),
                    peers: vec![self.caller.clone()],
                },
                false => Tailnet::Off { why: "Tailscale is turned off".into(), installed: true },
            };
            let runs = Arc::new(AtomicUsize::new(0));
            let backend = Scripted {
                tailnet,
                whois: self.whois_knows_the_caller.then(|| self.caller.clone()),
                runs: runs.clone(),
            };
            let link = Link::new(backend, ConfigFile::at(tmp.path().join("config.toml")));
            link.set_enabled(self.setting).unwrap();
            for blocked in &self.blocked {
                device.remove(blocked.fingerprint, blocked.node.clone(), &blocked.name).unwrap();
            }
            let address = SocketAddr::new(self.peer, 51000);
            let claim = link.claim(Arrival::new(SocketAddr::new(self.local, 7879), address)).await;
            let caller = Caller { fingerprint: fp(2), address, claim: claim.clone().ok() };
            let trust = device.trust(&caller, link.enabled().into()).unwrap();
            Decision { claim, trust, tailscale_runs: runs.load(Ordering::SeqCst) }
        }
    }

    #[tokio::test]
    async fn who_a_caller_is_stays_known_for_30_seconds_then_tailscale_is_asked_again() {
        let scene = Scene::all_conditions_met();
        let tmp = tempfile::tempdir().unwrap();
        let tailnet = Tailnet::Running {
            me: scene.me.clone(),
            login: "me@example.com".into(),
            peers: vec![scene.caller.clone()],
        };
        let runs = Arc::new(AtomicUsize::new(0));
        let backend = Scripted { tailnet, whois: Some(scene.caller.clone()), runs: runs.clone() };
        let link = Link::new(backend, ConfigFile::at(tmp.path().join("config.toml")));
        let arrival = Arrival::new(SocketAddr::new(scene.local, 7879), SocketAddr::new(scene.peer, 51000));
        let now = crate::clock::now();

        let first = link.claim_at(arrival, now).await;
        assert_eq!(first, Ok(TailnetClaim(scene.caller.clone())));
        assert_eq!(runs.load(Ordering::SeqCst), 2);

        assert_eq!(link.claim_at(arrival, now + Duration::from_secs(29)).await, first);
        assert_eq!(runs.load(Ordering::SeqCst), 2, "asked again within 30 s");

        assert_eq!(link.claim_at(arrival, now + Duration::from_secs(31)).await, first);
        assert_eq!(runs.load(Ordering::SeqCst), 4, "kept for longer than 30 s");
    }

    #[tokio::test]
    async fn a_device_of_mine_is_trusted_over_tailscale_when_all_eight_conditions_hold() {
        let scene = Scene::all_conditions_met();
        let decision = scene.decide().await;
        assert_eq!(decision.claim, Ok(TailnetClaim(scene.caller.clone())));
        assert_eq!(decision.trust, Some(Trust::Tailnet(scene.caller.id.clone())));
        assert_eq!(decision.tailscale_runs, 2);

        let mapped =
            Scene { local: "::ffff:100.64.0.3".parse().unwrap(), peer: "::ffff:100.64.0.2".parse().unwrap(), ..scene };
        assert_eq!(mapped.decide().await.trust, Some(Trust::Tailnet(mapped.caller.id.clone())));
    }

    #[tokio::test]
    async fn each_of_the_eight_conditions_broken_alone_refuses() {
        type Break = fn(&mut Scene);
        let cases: [(&str, Break, Option<Refusal>, usize); 10] = [
            ("1 sync.tailscale is off", |s| s.setting = false, Some(Refusal::SettingOff), 0),
            ("2 Tailscale isn't running", |s| s.running = false, Some(Refusal::TailscaleOff), 1),
            (
                "3 it came in on an address that isn't this node's",
                |s| s.local = "192.168.0.5".parse().unwrap(),
                Some(Refusal::ArrivedOffTailnet),
                1,
            ),
            (
                "4 the caller isn't on the tailnet",
                |s| s.peer = "192.168.0.9".parse().unwrap(),
                Some(Refusal::CallerNotOnTailnet),
                0,
            ),
            ("5 another user's node", |s| s.caller.user = UserId(2), Some(Refusal::NotMine), 2),
            ("6 a tagged node", |s| s.caller.tagged = true, Some(Refusal::NotMine), 2),
            ("7 this node itself", |s| s.caller.id = s.me.id.clone(), Some(Refusal::NotMine), 2),
            (
                "whois doesn't know the caller",
                |s| s.whois_knows_the_caller = false,
                Some(Refusal::UnknownToTailscale),
                2,
            ),
            ("8 its certificate was removed", |s| s.blocked = vec![s.blocked(fp(2), None)], None, 2),
            (
                "8 its node was removed, whatever certificate removed it",
                |s| s.blocked = vec![s.blocked(fp(9), Some(s.caller.id.clone()))],
                None,
                2,
            ),
        ];
        for (broken, breakage, refusal, tailscale_runs) in cases {
            let mut scene = Scene::all_conditions_met();
            breakage(&mut scene);
            let decision = scene.decide().await;
            assert_eq!(decision.trust, None, "{broken}");
            assert_eq!(decision.claim.err(), refusal, "{broken}");
            assert_eq!(decision.tailscale_runs, tailscale_runs, "{broken}");
        }
    }

    #[test]
    fn whois_reads_tags_and_refuses_junk() {
        let tagged = edited(WHOIS_LAPTOP, |v| v["Node"]["Tags"] = serde_json::json!(["tag:server"]));
        assert!(parse_whois(&tagged).unwrap().tagged);
        let null_tags = edited(WHOIS_LAPTOP, |v| v["Node"]["Tags"] = serde_json::Value::Null);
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
            Cli::at(paths, Duration::from_secs(60))
        }

        #[tokio::test]
        async fn the_cli_is_run_as_a_cli_and_a_failing_copy_falls_through_to_the_next() {
            let tmp = tempfile::tempdir().unwrap();
            let broken = script(tmp.path(), "broken", "exit 1");
            let fixture = tmp.path().join("status.json");
            std::fs::write(&fixture, super::STATUS).unwrap();
            let fixture = fixture.display();
            let good = script(tmp.path(), "good", &format!("[ \"$TAILSCALE_BE_CLI\" = 1 ] || exit 1\ncat {fixture}"));
            let state = cli(vec![broken, good]).status().await;
            assert!(matches!(state, Tailnet::Running { .. }), "{state:?}");
        }
    }
}
