//! Warnings: something went wrong that doesn't stop the work, such as a file
//! left behind or a peer's bad bytes skipped. They go to stderr unless a
//! program that owns the screen, like the TUI, takes them with
//! [`set_warning_sink`].

use std::sync::{PoisonError, RwLock};

type Sink = Box<dyn Fn(String) + Send + Sync>;

static SINK: RwLock<Option<Sink>> = RwLock::new(None);

/// Keeps a sink from [`set_warning_sink`] installed. Dropping it sends warnings
/// back to stderr.
#[must_use = "dropping the guard takes the sink away"]
pub struct WarningSink(());

impl Drop for WarningSink {
    fn drop(&mut self) {
        *SINK.write().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

/// Sends every warning from now on to `sink`, in place of stderr, until the
/// returned guard drops. It may be called from any thread, and must not warn
/// itself.
pub fn set_warning_sink(sink: Box<dyn Fn(String) + Send + Sync>) -> WarningSink {
    *SINK.write().unwrap_or_else(PoisonError::into_inner) = Some(sink);
    WarningSink(())
}

/// Tells whoever is watching that `message` went wrong. It is a sentence with no
/// prefix and no newline.
pub fn warn(message: impl std::fmt::Display) {
    let message = message.to_string();
    match &*SINK.read().unwrap_or_else(PoisonError::into_inner) {
        Some(sink) => sink(message),
        None => eprintln!("kura: {message}"),
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use super::*;

    #[test]
    fn a_warning_goes_to_the_sink_until_its_guard_drops() {
        let caught = Arc::new(Mutex::new(Vec::new()));
        let sink = caught.clone();
        let guard = set_warning_sink(Box::new(move |message| sink.lock().unwrap().push(message)));
        warn("while the sink is held");
        drop(guard);
        warn("after the sink is gone");
        let caught = caught.lock().unwrap();
        assert!(caught.contains(&"while the sink is held".to_owned()));
        assert!(!caught.contains(&"after the sink is gone".to_owned()));
    }
}
