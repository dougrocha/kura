//! Sync while the TUI is open: it starts with the TUI and stops when the TUI
//! quits. What it reports goes to the TUI's footer, never to the terminal.

use std::{net::SocketAddr, path::PathBuf};

use kura_core::Library;
use kura_server::{
    sync::{self, SyncEvent},
    tailnet::Link,
};
use tokio::{
    sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel},
    task::JoinHandle,
};

/// The latest thing worth showing about sync.
pub enum SyncNote {
    Event(SyncEvent),
    /// Sync could not start, so this library is not syncing.
    Off(String),
}

impl SyncNote {
    /// The device the note is about, if it is about one.
    pub fn device(&self) -> Option<&str> {
        match self {
            Self::Event(
                SyncEvent::Synced { device, .. }
                | SyncEvent::Failing { device, .. }
                | SyncEvent::Recovered { device }
                | SyncEvent::Joined { device },
            ) => Some(device),
            Self::Event(SyncEvent::TailscaleOff { .. }) | Self::Off(_) => None,
        }
    }

    /// What the footer shows for this note, or `None` when it takes the last note away.
    pub fn text(&self) -> Option<String> {
        Some(match self {
            Self::Event(SyncEvent::Synced { device, files: 0, .. }) => format!("synced with {device}"),
            Self::Event(SyncEvent::Synced { device, files, .. }) => {
                format!("synced with {device} · {}", kura_core::plural(*files, "image"))
            }
            Self::Event(SyncEvent::Failing { device, unreachable: true, .. }) => format!("can't reach {device}"),
            Self::Event(SyncEvent::Failing { why, .. }) => headline(why).to_owned(),
            Self::Event(SyncEvent::Recovered { .. }) => return None,
            Self::Event(SyncEvent::Joined { device }) => format!("Now syncing with {device} (Tailscale)"),
            Self::Event(SyncEvent::TailscaleOff { .. }) => {
                "Tailscale isn't running: syncing code pairs only".to_owned()
            }
            Self::Off(why) => format!("sync is off: {why}"),
        })
    }
}

/// The first part of `why`: up to a ": ", a ";" or a "(". Not a bare ":", which
/// an address's port has.
fn headline(why: &str) -> &str {
    let end = [": ", ";", "("].iter().filter_map(|stop| why.find(stop)).min().unwrap_or(why.len());
    why[..end].trim()
}

/// A running background sync. Dropping it does not stop it: call [`Live::stop`].
pub struct Live {
    task: JoinHandle<()>,
}

impl Live {
    /// Stops sync and waits until its socket is gone.
    pub async fn stop(self) {
        self.task.abort();
        let _ = self.task.await;
    }
}

/// Starts syncing `library` in the background, listening on `bind`. The
/// receiver gets what is worth showing.
pub fn open(library: Library, device: PathBuf, bind: SocketAddr, link: Link) -> (Live, UnboundedReceiver<SyncNote>) {
    let (tx, notes) = unbounded_channel();
    (Live { task: tokio::spawn(run(library, device, bind, link, tx)) }, notes)
}

async fn run(library: Library, device: PathBuf, bind: SocketAddr, link: Link, notes: UnboundedSender<SyncNote>) {
    // Held until this task ends: dropping it stops sync.
    let mut syncing = match sync::start(library, &device, bind, sync::DEFAULT_EVERY, link).await {
        Ok(syncing) => syncing,
        Err(e) => {
            let _ = notes.send(SyncNote::Off(e.to_string()));
            return;
        }
    };
    while let Some(event) = syncing.next_event().await {
        if notes.send(SyncNote::Event(event)).is_err() {
            return;
        }
    }
}
