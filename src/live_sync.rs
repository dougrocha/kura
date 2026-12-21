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

pub enum SyncNote {
    Event(SyncEvent),
    Off(String),
}

impl SyncNote {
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

    pub fn footer(&self) -> Footer {
        Footer::Show(match self {
            Self::Event(SyncEvent::Synced { device, files: 0, .. }) => format!("synced with {device}"),
            Self::Event(SyncEvent::Synced { device, files, .. }) => {
                format!("synced with {device} · {}", kura_core::plural(*files, "image"))
            }
            Self::Event(SyncEvent::Failing { device, unreachable: true, .. }) => format!("can't reach {device}"),
            Self::Event(SyncEvent::Failing { why, .. }) => headline(why).to_owned(),
            Self::Event(SyncEvent::Recovered { .. }) => return Footer::Clear,
            Self::Event(SyncEvent::Joined { device }) => format!("Now syncing with {device} (Tailscale)"),
            Self::Event(SyncEvent::TailscaleOff { .. }) => {
                "Tailscale isn't running: syncing paired devices only".to_owned()
            }
            Self::Off(why) => format!("sync is off: {why}"),
        })
    }
}

pub enum Footer {
    Show(String),
    Clear,
}

fn headline(why: &str) -> &str {
    let end = [": ", ";", "("].iter().filter_map(|stop| why.find(stop)).min().unwrap_or(why.len());
    why[..end].trim()
}

pub struct Live {
    task: JoinHandle<()>,
}

impl Drop for Live {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub fn open(library: Library, device: PathBuf, bind: SocketAddr, link: Link) -> (Live, UnboundedReceiver<SyncNote>) {
    let (tx, notes) = unbounded_channel();
    (Live { task: tokio::spawn(run(library, device, bind, link, tx)) }, notes)
}

async fn run(library: Library, device: PathBuf, bind: SocketAddr, link: Link, notes: UnboundedSender<SyncNote>) {
    let mut syncing = match sync::start(
        library,
        &device,
        bind,
        sync::DEFAULT_PULL_INTERVAL,
        link,
        sync::ControlOn::default(),
    )
    .await
    {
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
