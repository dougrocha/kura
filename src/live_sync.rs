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

#[cfg(test)]
mod tests {
    use std::{
        future::Future,
        time::{Duration, Instant},
    };

    use kura_core::LibraryPaths;

    use super::*;

    /// Whether `check` comes true within `timeout`, asking every 20 ms.
    async fn eventually<Fut: Future<Output = bool>>(timeout: Duration, mut check: impl FnMut() -> Fut) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            if check().await {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    fn synced(files: u64) -> SyncNote {
        SyncNote::Event(SyncEvent::Synced { device: "arsene".into(), edits: 3, files })
    }

    fn failing(why: &str, unreachable: bool) -> SyncNote {
        SyncNote::Event(SyncEvent::Failing { device: "arsene".into(), why: why.into(), unreachable })
    }

    fn shows(note: SyncNote) -> String {
        note.text().expect("the note has something to show")
    }

    #[test]
    fn the_footer_says_how_sync_is_going_in_a_few_words() {
        assert_eq!(shows(synced(0)), "synced with arsene");
        assert_eq!(shows(synced(1)), "synced with arsene · 1 image");
        assert_eq!(shows(synced(2)), "synced with arsene · 2 images");
        assert_eq!(
            shows(failing("couldn't reach 192.168.0.59:7879: is `kura serve --sync` running there? (refused)", true)),
            "can't reach arsene"
        );
        assert_eq!(
            shows(failing("arsene has no address kept and wasn't found nearby: pass its address", false)),
            "arsene has no address kept and wasn't found nearby"
        );
        assert_eq!(
            shows(failing("192.168.0.59:7879 doesn't speak sync: it answered with something else", false)),
            "192.168.0.59:7879 doesn't speak sync"
        );
        assert_eq!(
            shows(failing("[2001:db8::7]:7879 doesn't speak sync; update Kura there (v1)", false)),
            "[2001:db8::7]:7879 doesn't speak sync"
        );
        assert_eq!(
            shows(SyncNote::Off("can't listen for sync on 0.0.0.0:7879: in use".into())),
            "sync is off: can't listen for sync on 0.0.0.0:7879: in use"
        );
        assert_eq!(SyncNote::Event(SyncEvent::Recovered { device: "arsene".into() }).text(), None);
        let joined = SyncNote::Event(SyncEvent::Joined { device: "arsene".into() });
        assert_eq!(joined.device(), Some("arsene"));
        assert_eq!(shows(joined), "Now syncing with arsene (Tailscale)");
        let off = SyncNote::Event(SyncEvent::TailscaleOff { why: "Tailscale is turned off".into() });
        assert_eq!(shows(off), "Tailscale isn't running: syncing code pairs only");
    }

    #[tokio::test]
    async fn the_tui_syncs_while_open() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::under(tmp.path());
        let socket = kura_server::device::socket_path(&paths.device);
        let library = Library::open(paths.clone()).await.unwrap();
        let local: SocketAddr = "127.0.0.1:0".parse().unwrap();

        // Tailscale is off here, so no round runs the real `tailscale`.
        let settings = kura_core::ConfigFile::at(tmp.path().join("config.toml"));
        settings.set("sync.tailscale", "false").unwrap();
        let (live, _notes) = open(library, paths.device.clone(), local, Link::real(settings));
        let started = eventually(Duration::from_secs(2), || async { socket.exists() });
        assert!(started.await, "the TUI never started sync");
        live.stop().await;
        assert!(!socket.exists(), "quitting the TUI leaves sync running");
    }
}
