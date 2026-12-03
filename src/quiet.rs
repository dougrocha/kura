//! While the TUI owns the screen, a line on stderr (a sync hiccup, a library
//! warning) would be drawn over it, so stderr goes nowhere until it quits.

use std::{fs::OpenOptions, os::fd::AsRawFd, panic};

const STDERR: libc::c_int = libc::STDERR_FILENO;

/// Sends stderr to /dev/null until the guard is dropped. A panic message still
/// gets through, since it is the one thing that must be seen.
pub fn stderr() -> Guard {
    // SAFETY: `dup` and `dup2` only copy and replace file descriptors.
    unsafe {
        let saved = libc::dup(STDERR);
        if saved >= 0
            && let Ok(null) = OpenOptions::new().write(true).open("/dev/null")
        {
            libc::dup2(null.as_raw_fd(), STDERR);
            let hook = panic::take_hook();
            panic::set_hook(Box::new(move |info| {
                libc::dup2(saved, STDERR);
                hook(info);
            }));
        }
        Guard { saved }
    }
}

pub struct Guard {
    saved: libc::c_int,
}

impl Drop for Guard {
    fn drop(&mut self) {
        if self.saved >= 0 {
            // SAFETY: as above; `saved` is ours and is closed once.
            unsafe {
                libc::dup2(self.saved, STDERR);
                libc::close(self.saved);
            }
        }
    }
}
