//! Warnings: something went wrong that doesn't stop the work, such as a file
//! left behind or a peer's bad bytes skipped. They go to stderr unless a
//! program that owns the screen, like the TUI, takes them with
//! [`set_warning_sink`].

use std::sync::{PoisonError, RwLock};

type Sink = Box<dyn Fn(String) + Send + Sync>;

static SINK: RwLock<Option<Sink>> = RwLock::new(None);

/// Sends every warning from now on to `sink`, in place of stderr. It may be
/// called from any thread, and must not warn itself.
pub fn set_warning_sink(sink: Box<dyn Fn(String) + Send + Sync>) {
    *SINK.write().unwrap_or_else(PoisonError::into_inner) = Some(sink);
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
