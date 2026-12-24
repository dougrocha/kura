pub mod clipboard;
pub mod error;
pub mod mime_type;

#[cfg(feature = "tui")]
mod tui;
#[cfg(feature = "tui")]
pub use tui::*;

pub use error::{Error, Result};
