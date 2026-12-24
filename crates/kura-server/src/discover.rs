use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};

use kura_core::{Error, Result};
use mdns_sd::{IfKind, ResolvedService, ServiceDaemon, ServiceEvent, ServiceInfo};

use crate::device::{Device, Fingerprint, clean_name};

pub(crate) fn lan_addresses() -> Vec<IpAddr> {
    let mut lan: Vec<IpAddr> = if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .map(|interface| interface.ip())
        .filter(|ip| matches!(ip, IpAddr::V4(v4) if v4.is_private()))
        .collect();
    lan.sort();
    lan.dedup();
    lan
}

pub(crate) fn interfaces() -> Vec<(String, IpAddr)> {
    let all = if_addrs::get_if_addrs().unwrap_or_default();
    all.into_iter().map(|interface| (interface.name.clone(), interface.ip())).collect()
}

const SERVICE: &str = "_kura._tcp.local.";
const VERSION: &str = "1";
const MAX_DNS_LABEL: usize = 63;

#[derive(Clone)]
pub enum Discovery {
    Off,
    OnDemand,
    Shared(SharedDaemon),
}

#[derive(Clone)]
pub struct SharedDaemon {
    daemon: Arc<Daemon>,
    /// The daemon keeps one listener per service type, so browses take turns.
    browsing: Arc<Mutex<()>>,
}

impl Discovery {
    pub async fn shared() -> Result<Self> {
        spawn(|| Ok(Self::Shared(SharedDaemon { daemon: Arc::new(Daemon::new()?), browsing: Arc::default() }))).await
    }

    pub fn announce(&self, device: &Device, port: u16) -> Result<()> {
        let Self::Shared(SharedDaemon { daemon, .. }) = self else { return Ok(()) };
        for loopback in [IfKind::LoopbackV4, IfKind::LoopbackV6] {
            daemon.disable_interface(loopback).map_err(why)?;
        }
        register(daemon, device.key.name(), device.key.fingerprint(), port)
    }
}

struct Daemon(ServiceDaemon);

impl Daemon {
    fn new() -> Result<Self> {
        crate::reach::check(Ipv4Addr::UNSPECIFIED.into())?;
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
    let instance = truncate(name, MAX_DNS_LABEL);
    let host = host_name(fingerprint);
    let txt = [("fp", fingerprint.to_string()), ("v", VERSION.to_owned())];
    let info = ServiceInfo::new(SERVICE, instance, &host, (), port, &txt[..]).map_err(why)?.enable_addr_auto();
    daemon.register(info).map_err(why)
}

/// Never the machine's own `.local` name: macOS and Avahi treat a second claim
/// on that name as another machine and rename this one (`Mac-2.local`).
fn host_name(fingerprint: Fingerprint) -> String {
    format!("kura-{}.local.", &fingerprint.to_string()[..12])
}

fn truncate(text: &str, max: usize) -> &str {
    let mut end = text.len().min(max);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Nearby {
    pub name: String,
    pub fingerprint: Fingerprint,
    pub address: SocketAddr,
}

const NEARBY_LISTEN: Duration = Duration::from_millis(1500);

pub async fn nearby_devices(discovery: &Discovery, device: &Device) -> Result<Vec<Nearby>> {
    let mut nearby = browse(discovery, NEARBY_LISTEN, None).await?;
    nearby.retain(|n| n.fingerprint != device.key.fingerprint());
    Ok(nearby)
}

pub async fn find(discovery: &Discovery, fingerprint: Fingerprint, wait: Duration) -> Result<Option<Nearby>> {
    Ok(browse(discovery, wait, Some(fingerprint)).await?.into_iter().find(|n| n.fingerprint == fingerprint))
}

async fn browse(discovery: &Discovery, wait: Duration, wanted: Option<Fingerprint>) -> Result<Vec<Nearby>> {
    let discovery = discovery.clone();
    spawn(move || match discovery {
        Discovery::Off => Ok(Vec::new()),
        Discovery::OnDemand => listen(&*Daemon::new()?, wait, wanted),
        Discovery::Shared(SharedDaemon { daemon, browsing }) => {
            let _turn = browsing.lock().unwrap_or_else(PoisonError::into_inner);
            listen(&daemon, wait, wanted)
        }
    })
    .await
}

fn listen(daemon: &ServiceDaemon, wait: Duration, wanted: Option<Fingerprint>) -> Result<Vec<Nearby>> {
    let events = daemon.browse(SERVICE).map_err(why)?;
    let deadline = crate::clock::now() + wait;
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
    let _ = daemon.stop_browse(SERVICE);
    let mut found: Vec<Nearby> = found.into_iter().map(|(_, n)| n).collect();
    found.sort_by(|a, b| a.name.cmp(&b.name).then(a.fingerprint.cmp(&b.fingerprint)));
    Ok(found)
}

fn parse(service: &ResolvedService) -> Option<Nearby> {
    let fingerprint: Fingerprint = service.get_property_val_str("fp")?.parse().ok()?;
    let mut addresses: Vec<IpAddr> =
        service.get_addresses().iter().map(|a| a.to_ip_addr()).filter(|a| !is_link_local_v6(a)).collect();
    addresses.sort_by_key(|a| (a.is_ipv6(), *a));
    let address = SocketAddr::new(*addresses.first()?, service.get_port());
    Some(Nearby { name: clean_name(&mdns_sd::instance_name_unescaped(&service.fullname)), fingerprint, address })
}

fn is_link_local_v6(address: &IpAddr) -> bool {
    matches!(address, IpAddr::V6(v6) if v6.is_unicast_link_local())
}

fn why(e: mdns_sd::Error) -> Error {
    Error::Sync(e.to_string())
}

async fn spawn<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    tokio::task::spawn_blocking(work).await.map_err(|e| Error::Sync(format!("discovery stopped: {e}")))?
}

#[cfg(test)]
mod tests {
    use super::*;

    const FP: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    fn service(txt: &[(&str, &str)], addresses: &str) -> ResolvedService {
        ServiceInfo::new(SERVICE, "server", "server.local.", addresses, 7879, txt).unwrap().as_resolved_service()
    }

    #[test]
    fn a_service_with_a_fingerprint_is_a_nearby_device() {
        let device = parse(&service(&[("fp", FP), ("v", "1")], "fe80::1,2001:db8::7,192.168.0.59")).unwrap();
        assert_eq!(device.name, "server");
        assert_eq!(device.fingerprint, FP.parse().unwrap());
        assert_eq!(device.address, "192.168.0.59:7879".parse().unwrap());
    }

    #[test]
    fn a_device_with_only_a_link_local_address_is_not_offered() {
        assert!(parse(&service(&[("fp", FP)], "fe80::1")).is_none());
    }
}
