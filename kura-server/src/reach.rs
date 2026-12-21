use std::{
    net::IpAddr,
    sync::atomic::{AtomicBool, Ordering},
};

use kura_core::{Error, Result};

pub const LOOPBACK_ONLY: &str = "KURA_LOOPBACK_ONLY";

static NETWORK: AtomicBool = AtomicBool::new(false);

pub fn allow_network_unless_loopback_only() {
    if std::env::var_os(LOOPBACK_ONLY).is_none() {
        NETWORK.store(true, Ordering::Relaxed);
    }
}

pub(crate) fn network_allowed() -> bool {
    NETWORK.load(Ordering::Relaxed)
}

pub(crate) fn check(ip: IpAddr) -> Result<()> {
    if ip.is_loopback() || network_allowed() {
        return Ok(());
    }
    Err(Error::Setup(format!("this run may only listen on this machine, not on {ip}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_test_may_only_listen_on_this_machine() {
        for ours in ["127.0.0.1", "::1"] {
            assert!(check(ours.parse().unwrap()).is_ok(), "{ours}");
        }
        for reachable in ["0.0.0.0", "::", "192.168.0.59", "100.64.0.1"] {
            assert!(check(reachable.parse().unwrap()).is_err(), "{reachable}");
        }
    }
}
