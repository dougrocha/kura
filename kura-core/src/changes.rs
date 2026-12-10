use std::{collections::VecDeque, time::Duration};

use futures::Stream;
use jiff::Timestamp;
use tokio::sync::watch;

use crate::{error::Result, model::ImageHash, store::Store};

const POLL_INTERVAL: Duration = Duration::from_secs(1);
const BATCH: i64 = 100;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ChangeSeq(pub u64);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ChangeKind {
    Added,
    Renamed,
    Tagged,
    Untagged,
    Deleted,
    Captioned,
}

impl ChangeKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Added => "added",
            Self::Renamed => "renamed",
            Self::Tagged => "tagged",
            Self::Untagged => "untagged",
            Self::Deleted => "deleted",
            Self::Captioned => "captioned",
        }
    }

    pub(crate) fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "added" => Self::Added,
            "renamed" => Self::Renamed,
            "tagged" => Self::Tagged,
            "untagged" => Self::Untagged,
            "deleted" => Self::Deleted,
            "captioned" => Self::Captioned,
            _ => return None,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    pub seq: ChangeSeq,
    pub kind: ChangeKind,
    pub image: ImageHash,
    pub detail: Option<String>,
    pub at: Timestamp,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WatchEvent {
    Change(Change),
    Resync,
}

#[derive(Clone)]
pub(crate) struct Notifier {
    tx: watch::Sender<u64>,
    local: watch::Sender<u64>,
}

impl Notifier {
    pub(crate) fn new() -> Self {
        Self { tx: watch::Sender::new(0), local: watch::Sender::new(0) }
    }

    pub(crate) fn notify_local(&self) {
        self.local.send_modify(|n| *n = n.wrapping_add(1));
    }

    pub(crate) fn subscribe_local(&self) -> watch::Receiver<u64> {
        self.local.subscribe()
    }

    pub(crate) fn notify(&self) {
        self.tx.send_modify(|n| *n = n.wrapping_add(1));
    }
}

struct FeedState {
    store: Store,
    wake: watch::Receiver<u64>,
    after: u64,
    pending: VecDeque<WatchEvent>,
}

pub(crate) async fn watch(
    store: Store,
    since: Option<ChangeSeq>,
) -> Result<impl Stream<Item = Result<WatchEvent>> + Send + 'static> {
    let mut pending = VecDeque::new();
    let (oldest, newest) = store.change_bounds().await?;
    let after = match since {
        None => newest,
        Some(ChangeSeq(since)) if since > newest || oldest.is_some_and(|oldest| since + 1 < oldest) => {
            pending.push_back(WatchEvent::Resync);
            newest
        }
        Some(ChangeSeq(since)) => since,
    };
    let state = FeedState { wake: store.notifier().tx.subscribe(), store, after, pending };

    Ok(futures::stream::unfold(state, |mut st| async move {
        loop {
            if let Some(event) = st.pending.pop_front() {
                return Some((Ok(event), st));
            }
            st.wake.mark_unchanged();
            match st.store.changes_after(st.after, BATCH).await {
                Ok(batch) if batch.through > st.after => {
                    st.after = batch.through;
                    st.pending.extend(batch.changes.into_iter().map(WatchEvent::Change));
                }
                Ok(_) => {
                    let _ = tokio::time::timeout(POLL_INTERVAL, st.wake.changed()).await;
                }
                Err(e) => return Some((Err(e), st)),
            }
        }
    }))
}
