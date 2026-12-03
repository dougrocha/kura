//! Sync while the TUI is open: it starts with the TUI and stops when the TUI
//! quits. What it reports goes to the TUI's footer, never to the terminal.

use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::PathBuf,
    time::Duration,
};

use kura_core::Library;
use kura_server::{
    SYNC_PORT,
    device::Device,
    sync::{self, SyncEvent},
};
use tokio::{
    sync::{
        broadcast::error::RecvError,
        mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel},
    },
    task::JoinHandle,
};

use crate::tui::Mode;

/// How often the TUI pulls from paired devices.
pub const EVERY: Duration = Duration::from_secs(60);

/// Every address, like `kura serve --sync`, so paired devices can reach this one.
pub const BIND: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), SYNC_PORT);

/// The latest thing worth showing about sync.
pub enum SyncNote {
    Event(SyncEvent),
    /// Sync could not start, so this library is not syncing.
    Off(String),
}

impl SyncNote {
    pub fn text(&self) -> String {
        match self {
            Self::Event(SyncEvent::Synced { device, files: 0, .. }) => format!("synced with {device}"),
            Self::Event(SyncEvent::Synced { device, files, .. }) => format!("synced with {device} · {files} image(s)"),
            Self::Event(SyncEvent::Failing { device, why }) => {
                let why = why.strip_prefix("sync failed: ").unwrap_or(why);
                if why.starts_with("couldn't reach") {
                    format!("can't reach {device}")
                } else {
                    why.split([':', '(', ';']).next().unwrap_or(why).trim().to_owned()
                }
            }
            Self::Off(why) => format!("sync is off: {why}"),
        }
    }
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

/// Starts syncing `library` in the background if `mode` is one that syncs: the
/// TUI does, `kura pick` (a quick lookup that exits) never does. The receiver
/// gets what is worth showing.
pub fn open(
    mode: Mode,
    library: Library,
    device: PathBuf,
    bind: SocketAddr,
    every: Duration,
) -> Option<(Live, UnboundedReceiver<SyncNote>)> {
    (mode == Mode::Browse).then(|| {
        let (tx, notes) = unbounded_channel();
        (Live { task: tokio::spawn(run(library, device, bind, every, tx)) }, notes)
    })
}

async fn run(library: Library, device: PathBuf, bind: SocketAddr, every: Duration, notes: UnboundedSender<SyncNote>) {
    let started = match Device::open(&device) {
        Ok(device) => sync::start(library, device, bind, every).await,
        Err(e) => Err(e),
    };
    // Held until this task ends: dropping it stops sync.
    let syncing = match started {
        Ok(syncing) => syncing,
        Err(e) => {
            let _ = notes.send(SyncNote::Off(e.to_string()));
            return;
        }
    };
    let mut events = syncing.events();
    loop {
        match events.recv().await {
            Ok(event) => {
                if notes.send(SyncNote::Event(event)).is_err() {
                    return;
                }
            }
            Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => return,
        }
    }
}

#[cfg(test)]
mod tests {
    use kura_core::LibraryPaths;

    use super::*;

    fn synced(files: u64) -> SyncNote {
        SyncNote::Event(SyncEvent::Synced { device: "arsene".into(), edits: 3, files })
    }

    fn failing(why: &str) -> SyncNote {
        SyncNote::Event(SyncEvent::Failing { device: "arsene".into(), why: why.into() })
    }

    #[test]
    fn the_footer_says_how_sync_is_going_in_a_few_words() {
        assert_eq!(synced(0).text(), "synced with arsene");
        assert_eq!(synced(2).text(), "synced with arsene · 2 image(s)");
        assert_eq!(
            failing("sync failed: couldn't reach 192.168.0.59:7879: is `kura serve --sync` running there? (refused)")
                .text(),
            "can't reach arsene"
        );
        assert_eq!(
            failing("sync failed: arsene has no address kept and wasn't found nearby: pass its address").text(),
            "arsene has no address kept and wasn't found nearby"
        );
        assert_eq!(
            SyncNote::Off("can't listen for sync on 0.0.0.0:7879: in use".into()).text(),
            "sync is off: can't listen for sync on 0.0.0.0:7879: in use"
        );
    }

    #[tokio::test]
    async fn the_tui_syncs_while_open_and_pick_never_does() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let socket = paths.device.join("sync.sock");
        let library = Library::open(paths.clone()).await.unwrap();
        let local: SocketAddr = "127.0.0.1:0".parse().unwrap();

        assert!(open(Mode::Pick, library.clone(), paths.device.clone(), local, EVERY).is_none());
        assert!(!socket.exists(), "pick must not even open the sync port");

        let (live, _notes) = open(Mode::Browse, library, paths.device.clone(), local, EVERY).unwrap();
        for _ in 0..100 {
            if socket.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(socket.exists(), "the TUI never started sync");
        live.stop().await;
        assert!(!socket.exists(), "quitting the TUI leaves sync running");
    }
}
