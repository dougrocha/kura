use std::{
    ffi::{CStr, CString, c_char},
    path::PathBuf,
    sync::{Mutex, mpsc},
    thread::JoinHandle,
    time::Duration,
};

use kura_core::{ConfigFile, LibraryPaths};
use kura_server::{ServeArgs, sync};

struct Running {
    stop: tokio::sync::oneshot::Sender<()>,
    thread: JoinHandle<()>,
}

impl Running {
    fn stop(self) {
        drop(self.stop);
        let _ = self.thread.join();
    }
}

static RUNNING: Mutex<Option<Running>> = Mutex::new(None);

/// Starts the server for the library in the folder `root` (created if missing),
/// after stopping one this function started before, and blocks until it answers
/// or fails. Returns JSON to free with `kura_free`:
/// the `kura-server ready` line's object, `{"url":"http://127.0.0.1:PORT"}`,
/// or `{"error":"<why>"}`.
///
/// # Safety
/// `root` must be a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kura_start(root: *const c_char) -> *mut c_char {
    let reply = match unsafe { CStr::from_ptr(root) }.to_str() {
        Ok(root) => start(PathBuf::from(root)),
        Err(_) => error("the library folder's path isn't UTF-8"),
    };
    CString::new(reply).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// Frees a reply from `kura_start`.
///
/// # Safety
/// `reply` must come from `kura_start` and not be freed already.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kura_free(reply: *mut c_char) {
    if !reply.is_null() {
        drop(unsafe { CString::from_raw(reply) });
    }
}

fn start(root: PathBuf) -> String {
    kura_server::allow_network_unless_loopback_only();
    start_with(root, |args| args)
}

fn start_with(root: PathBuf, adjust: impl FnOnce(ServeArgs) -> ServeArgs) -> String {
    let mut running = RUNNING.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(old) = running.take() {
        old.stop();
    }
    let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
    let (tx, rx) = mpsc::channel();
    let failed = tx.clone();
    let config = ConfigFile::at(root.join("config.toml"));
    let paths = LibraryPaths::under(root);
    let args = ServeArgs {
        bind: ([127, 0, 0, 1], 0).into(),
        allow_host: Vec::new(),
        sync: true,
        sync_bind: std::env::var("KURA_SYNC_BIND")
            .ok()
            .and_then(|bind| bind.parse().ok())
            .unwrap_or(sync::DEFAULT_BIND),
        sync_every: sync::DEFAULT_PULL_INTERVAL.as_secs(),
        exit_with_stdin: false,
        config_api: true,
        control_on: sync::ControlOn::Loopback,
    };
    let args = adjust(args);
    let serving = std::thread::Builder::new().name("kura-server".into()).spawn(move || {
        let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
            Ok(runtime) => runtime,
            Err(e) => {
                let _ = failed.send(error(&format!("can't start the server: {e}")));
                return;
            }
        };
        let served = runtime.block_on(async {
            tokio::select! {
                served = kura_server::run_reporting(paths, config, args, move |ready| { let _ = tx.send(ready); }) => served,
                _ = stopped => Ok(()),
            }
        });
        runtime.shutdown_timeout(Duration::from_secs(2));
        if let Err(e) = served {
            eprintln!("kura-server: stopped: {e}");
            let _ = failed.send(error(&e.to_string()));
        }
    });
    let thread = match serving {
        Ok(thread) => thread,
        Err(e) => return error(&format!("can't start the server's thread: {e}")),
    };
    *running = Some(Running { stop, thread });
    drop(running);
    rx.recv().unwrap_or_else(|_| error("the server stopped before it was ready"))
}

fn error(why: &str) -> String {
    serde_json::json!({ "error": why }).to_string()
}

#[cfg(test)]
mod tests {
    use std::{io::Read, net::TcpStream};

    use super::*;

    fn address(reply: &str) -> String {
        let reply: serde_json::Value = serde_json::from_str(reply).unwrap();
        reply["url"].as_str().unwrap_or_else(|| panic!("{reply}")).trim_start_matches("http://").to_owned()
    }

    #[test]
    fn starting_again_replaces_the_server_and_opens_the_same_library() {
        let root = tempfile::tempdir().unwrap();
        let offline = |args| ServeArgs { sync: false, ..args };
        let first = address(&start_with(root.path().into(), offline));
        // Held open, not reconnected later: once the first server lets its port go,
        // the second server or another test may be given the same port.
        let mut to_first = TcpStream::connect(&first).unwrap();
        // Set now: macOS refuses socket options once the peer has reset the
        // connection. The first server stops before the read below, so the read
        // ends at once; the timeout only turns a server that kept running into a
        // failure.
        to_first.set_read_timeout(Some(Duration::from_secs(30))).unwrap();

        let second = address(&start_with(root.path().into(), offline));
        assert!(TcpStream::connect(&second).is_ok());
        let closed = match to_first.read(&mut [0]) {
            Ok(0) => true,
            Err(e) => matches!(e.kind(), std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionAborted),
            Ok(_) => false,
        };
        assert!(closed, "the first server still answers");
    }
}

#[cfg(test)]
mod no_url_scheme {
    #[test]
    fn the_app_registers_no_url_scheme_so_only_its_own_scanner_reads_a_pairing_link() {
        let plist = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../../ios/Info.plist")).unwrap();
        assert!(!plist.contains("CFBundleURLTypes"));
    }
}
