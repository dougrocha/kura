//! Finding Kura devices on the local network by name, with Bonjour (mDNS).
//!
//! A device serving sync announces `_kura._tcp.local.`: its name as the
//! instance, the sync port, and a TXT record with `fp` (its certificate
//! fingerprint) and `v` (the record's version). Nothing here is trusted: mDNS
//! is unauthenticated, every sync connection is pinned to a paired
//! fingerprint, and pairing needs the code shown on the real device. A device
//! that lies on the network only makes a connection fail.
//!
//! `mdns-sd` runs its own thread and needs no async runtime, so the calls that
//! wait run on blocking threads.
//!
//! A running sync shares one [`Discovery`] between announcing and browsing. The
//! calls that browse take it as an `Option`: with `None` (the CLI, which has no
//! server) they make a daemon of their own for the one call.

use std::{
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex, PoisonError},
    time::{Duration, Instant},
};

use kura_core::{Error, Result};
use mdns_sd::{IfKind, ResolvedService, ServiceDaemon, ServiceEvent, ServiceInfo};

use crate::device::{Device, Fingerprint, clean_name};

const SERVICE: &str = "_kura._tcp.local.";
/// The TXT record's version, for a later change that older devices can tell apart.
const VERSION: &str = "1";
/// The longest a DNS label, such as an instance name, can be.
const MAX_LABEL: usize = 63;

/// One mDNS daemon, for announcing this device and browsing for others.
/// Cloning shares it; when the last clone drops, the daemon stops and this
/// device is off the network.
#[derive(Clone)]
pub struct Discovery {
    daemon: Arc<Daemon>,
    /// The daemon keeps one listener per service type, so browses take turns.
    browsing: Arc<Mutex<()>>,
}

impl Discovery {
    pub async fn new() -> Result<Self> {
        spawn(|| Ok(Self { daemon: Arc::new(Daemon::new()?), browsing: Arc::default() })).await
    }

    /// Announces `device` as serving sync on `port`, on every network interface
    /// it has except loopback, until the last clone of this drops.
    pub fn announce(&self, device: &Device, port: u16) -> Result<()> {
        for loopback in [IfKind::LoopbackV4, IfKind::LoopbackV6] {
            self.daemon.disable_interface(loopback).map_err(why)?;
        }
        register(&self.daemon, device.key.name(), device.key.fingerprint(), port)
    }
}

/// A daemon that shuts down when dropped.
struct Daemon(ServiceDaemon);

impl Daemon {
    fn new() -> Result<Self> {
        ServiceDaemon::new().map(Self).map_err(why)
    }
}

impl std::ops::Deref for Daemon {
    type Target = ServiceDaemon;

    fn deref(&self) -> &ServiceDaemon {
        &self.0
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.shutdown();
    }
}

fn register(daemon: &ServiceDaemon, name: &str, fingerprint: Fingerprint, port: u16) -> Result<()> {
    let instance = truncate(name, MAX_LABEL);
    let host = host_name(fingerprint);
    let txt = [("fp", fingerprint.to_string()), ("v", VERSION.to_owned())];
    // No address: `enable_addr_auto` fills in this machine's, and follows them as they change.
    let info = ServiceInfo::new(SERVICE, instance, &host, (), port, &txt[..]).map_err(why)?.enable_addr_auto();
    daemon.register(info).map_err(why)
}

/// The host name the announcement claims. It must never be the machine's own
/// `.local` name: macOS and Avahi treat a second claim on that name as another
/// machine and rename this one (`Mac-2.local`). So it is Kura's own, made
/// from the fingerprint.
fn host_name(fingerprint: Fingerprint) -> String {
    format!("kura-{}.local.", &fingerprint.to_string()[..12])
}

/// `text` cut to at most `max` bytes, at a character boundary.
fn truncate(text: &str, max: usize) -> &str {
    let mut end = text.len().min(max);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// A Kura device seen on the network.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Nearby {
    pub name: String,
    pub fingerprint: Fingerprint,
    /// `ip:port`, IPv4 when it has one.
    pub address: String,
}

/// The devices announcing sync on this network after listening for `wait`,
/// this one included when it is serving, by name.
pub async fn nearby(discovery: Option<&Discovery>, wait: Duration) -> Result<Vec<Nearby>> {
    browse(discovery, wait, None).await
}

/// How long `kura sync devices`, `kura sync pair <name>` and the app listen for devices nearby.
pub const LOOK: Duration = Duration::from_millis(1500);

/// The devices announcing sync on this network, other than `device`.
pub async fn nearby_devices(discovery: Option<&Discovery>, device: &Device) -> Result<Vec<Nearby>> {
    let mut nearby = nearby(discovery, LOOK).await?;
    nearby.retain(|n| n.fingerprint != device.key.fingerprint());
    Ok(nearby)
}

/// The device with `fingerprint`, as soon as it answers, or `None` after `wait`.
pub async fn find(discovery: Option<&Discovery>, fingerprint: Fingerprint, wait: Duration) -> Result<Option<Nearby>> {
    Ok(browse(discovery, wait, Some(fingerprint)).await?.into_iter().find(|n| n.fingerprint == fingerprint))
}

async fn browse(discovery: Option<&Discovery>, wait: Duration, wanted: Option<Fingerprint>) -> Result<Vec<Nearby>> {
    let shared = discovery.cloned();
    spawn(move || match shared {
        Some(shared) => {
            let _turn = shared.browsing.lock().unwrap_or_else(PoisonError::into_inner);
            listen(&shared.daemon, wait, wanted)
        }
        None => {
            let daemon = Daemon::new()?;
            listen(&daemon, wait, wanted)
        }
    })
    .await
}

/// Collects what `daemon` resolves for `wait`, or until `wanted` resolves.
fn listen(daemon: &ServiceDaemon, wait: Duration, wanted: Option<Fingerprint>) -> Result<Vec<Nearby>> {
    let events = daemon.browse(SERVICE).map_err(why)?;
    let deadline = Instant::now() + wait;
    // The instance's full name goes with each, so a removal can find it.
    let mut found: Vec<(String, Nearby)> = Vec::new();
    while let Ok(event) = events.recv_deadline(deadline) {
        match event {
            ServiceEvent::ServiceResolved(service) => {
                let Some(device) = parse(&service) else { continue };
                found.retain(|(_, n)| n.fingerprint != device.fingerprint);
                // A service can resolve in steps, one address family at a time: wait for an IPv4 one.
                let done = wanted == Some(device.fingerprint) && service.get_addresses().iter().any(|a| a.is_ipv4());
                found.push((service.fullname, device));
                if done {
                    break;
                }
            }
            ServiceEvent::ServiceRemoved(_, fullname) => found.retain(|(name, _)| *name != fullname),
            _ => {}
        }
    }
    // The daemon may be shared and outlive this: stop its search.
    let _ = daemon.stop_browse(SERVICE);
    let mut found: Vec<Nearby> = found.into_iter().map(|(_, n)| n).collect();
    found.sort_by(|a, b| a.name.cmp(&b.name).then(a.fingerprint.cmp(&b.fingerprint)));
    Ok(found)
}

/// The device a resolved service describes, or `None` when its TXT record has
/// no valid `fp` or it has no address to connect to. Its name came off the network.
fn parse(service: &ResolvedService) -> Option<Nearby> {
    let fingerprint: Fingerprint = service.get_property_val_str("fp")?.parse().ok()?;
    // Link-local IPv6 needs an interface to connect, which an `ip:port` can't carry.
    let mut addresses: Vec<IpAddr> =
        service.get_addresses().iter().map(|a| a.to_ip_addr()).filter(|a| !is_link_local_v6(a)).collect();
    addresses.sort_by_key(|a| (a.is_ipv6(), *a));
    let address = SocketAddr::new(*addresses.first()?, service.get_port());
    Some(Nearby {
        name: clean_name(&mdns_sd::instance_name_unescaped(&service.fullname)),
        fingerprint,
        address: address.to_string(),
    })
}

fn is_link_local_v6(address: &IpAddr) -> bool {
    matches!(address, IpAddr::V6(v6) if v6.segments()[0] & 0xffc0 == 0xfe80)
}

fn why(e: mdns_sd::Error) -> Error {
    Error::Sync(e.to_string())
}

async fn spawn<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    tokio::task::spawn_blocking(work).await.map_err(|e| Error::Sync(format!("discovery stopped: {e}")))?
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_announced_host_is_kuras_own_never_the_machines() {
        let fingerprint: Fingerprint = "ab".repeat(32).parse().unwrap();
        assert_eq!(host_name(fingerprint), "kura-abababababab.local.");
    }

    use super::*;

    const FP: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    fn service(txt: &[(&str, &str)], addresses: &str) -> ResolvedService {
        ServiceInfo::new(SERVICE, "arsene", "arsene.local.", addresses, 7879, txt).unwrap().as_resolved_service()
    }

    #[test]
    fn a_service_with_a_fingerprint_is_a_nearby_device() {
        let device = parse(&service(&[("fp", FP), ("v", "1")], "fe80::1,2001:db8::7,192.168.0.59")).unwrap();
        assert_eq!(device.name, "arsene");
        assert_eq!(device.fingerprint, FP.parse().unwrap());
        assert_eq!(device.address, "192.168.0.59:7879");
    }

    #[test]
    fn a_service_without_a_valid_fingerprint_is_skipped() {
        assert!(parse(&service(&[("v", "1")], "192.168.0.59")).is_none());
        assert!(parse(&service(&[("fp", "not hex")], "192.168.0.59")).is_none());
        assert!(parse(&service(&[("fp", &FP[..60])], "192.168.0.59")).is_none());
    }

    #[test]
    fn a_name_from_the_network_is_cleaned() {
        let service =
            ServiceInfo::new(SERVICE, "ar\u{202E}sene", "arsene.local.", "192.168.0.59", 7879, &[("fp", FP)][..])
                .unwrap()
                .as_resolved_service();
        assert_eq!(parse(&service).unwrap().name, "arsene");
    }

    /// Announces and browses over the machine's real multicast, loopback included,
    /// so it needs a host that allows multicast: run it by hand with
    /// `cargo test -p kura-server announced_devices -- --ignored`.
    #[test]
    #[ignore = "needs multicast on this machine, which CI hosts often lack"]
    fn announced_devices_are_found() {
        let fingerprint: Fingerprint = FP.parse().unwrap();
        let announcing = Daemon::new().unwrap();
        register(&announcing, "kura-discover-test", fingerprint, 7879).unwrap();
        let browsing = Daemon::new().unwrap();
        let found = listen(&browsing, Duration::from_secs(5), Some(fingerprint)).unwrap();
        let device = found.first().expect("the announcement was found");
        assert_eq!(device.name, "kura-discover-test");
        assert!(device.address.ends_with(":7879"), "{}", device.address);
    }
}
