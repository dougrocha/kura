//! This device's sync identity, and the devices it has paired with.
//!
//! Each device makes one key and a self-signed certificate the first time it
//! syncs, and keeps them in its device folder (`LibraryPaths::device`). That
//! folder stays with the machine: a restored backup or a copied library on
//! another machine gets that machine's own key, so it has to pair again.
//! A device is known by its [`Fingerprint`], the sha256 of its certificate.

use std::{
    fmt,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    str::FromStr,
    sync::atomic::{AtomicU64, Ordering},
};

use jiff::Timestamp;
use kura_core::{Error, Result};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, pem::PemObject};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

const KEY_FILE: &str = "device.pem";
const PAIRED_FILE: &str = "paired.json";
const LOCK_FILE: &str = "lock";
const SOCKET_FILE: &str = "sync.sock";
const MAX_NAME: usize = 64;

/// Where a running `kura serve --sync` takes requests to open a pairing window.
pub(crate) fn socket_path(dir: &Path) -> PathBuf {
    dir.join(SOCKET_FILE)
}

/// This device's key and pairings, and the folder they live in.
pub struct Device {
    pub key: DeviceKey,
    pub paired: PairedDevices,
    pub dir: PathBuf,
}

impl Device {
    /// The device in `dir`, which is made (readable by this user only) and given
    /// a key the first time.
    pub fn open(dir: &Path) -> Result<Self> {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(dir).map_err(|e| setup(dir, e))?;
        Ok(Self { key: DeviceKey::load_or_create(dir)?, paired: PairedDevices::in_dir(dir), dir: dir.to_owned() })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(into = "String", try_from = "String")]
pub struct Fingerprint([u8; 32]);

impl Fingerprint {
    pub fn of(cert: &CertificateDer<'_>) -> Self {
        Self(Sha256::digest(cert.as_ref()).into())
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// The first 12 hex digits in groups of four, for people to read and compare.
    pub fn short(&self) -> String {
        let hex = hex::encode(&self.0[..6]);
        format!("{} {} {}", &hex[0..4], &hex[4..8], &hex[8..12])
    }
}

impl fmt::Display for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&hex::encode(self.0))
    }
}

impl fmt::Debug for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Fingerprint({})", self.short())
    }
}

impl FromStr for Fingerprint {
    type Err = String;

    fn from_str(s: &str) -> std::result::Result<Self, String> {
        let mut bytes = [0; 32];
        hex::decode_to_slice(s, &mut bytes).map_err(|_| format!("'{s}' is not a device fingerprint"))?;
        Ok(Self(bytes))
    }
}

impl From<Fingerprint> for String {
    fn from(fingerprint: Fingerprint) -> Self {
        fingerprint.to_string()
    }
}

impl TryFrom<String> for Fingerprint {
    type Error = String;

    fn try_from(s: String) -> std::result::Result<Self, String> {
        s.parse()
    }
}

pub struct DeviceKey {
    key: PrivatePkcs8KeyDer<'static>,
    cert: CertificateDer<'static>,
    fingerprint: Fingerprint,
    name: String,
}

impl DeviceKey {
    /// This device's key from `dir`, made and saved there the first time.
    fn load_or_create(dir: &Path) -> Result<Self> {
        let file = dir.join(KEY_FILE);
        let pem = match read_if_present(&file)? {
            Some(pem) => pem,
            None => {
                // Two processes starting together must not each make a key.
                let _lock = lock(dir)?;
                match read_if_present(&file)? {
                    Some(pem) => pem,
                    None => create(dir, &file)?,
                }
            }
        };
        let key = PrivatePkcs8KeyDer::from_pem_slice(&pem).map_err(|e| setup(&file, e))?;
        let cert = CertificateDer::from_pem_slice(&pem).map_err(|e| setup(&file, e))?;
        Ok(Self { fingerprint: Fingerprint::of(&cert), key, cert, name: host_name() })
    }

    pub fn fingerprint(&self) -> Fingerprint {
        self.fingerprint
    }

    /// What other devices call this one: its host name.
    pub fn name(&self) -> &str {
        &self.name
    }

    pub(crate) fn cert(&self) -> CertificateDer<'static> {
        self.cert.clone()
    }

    pub(crate) fn key(&self) -> PrivateKeyDer<'static> {
        PrivateKeyDer::Pkcs8(self.key.clone_key())
    }
}

fn create(dir: &Path, file: &Path) -> Result<Vec<u8>> {
    let key = rcgen::KeyPair::generate().map_err(|e| setup(file, e))?;
    let cert = rcgen::CertificateParams::new(vec!["kura".to_owned()])
        .and_then(|params| params.self_signed(&key))
        .map_err(|e| setup(file, e))?;
    let pem = format!("{}{}", key.serialize_pem(), cert.pem()).into_bytes();
    write_private(dir, file, &pem)?;
    Ok(pem)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairedDevice {
    pub fingerprint: Fingerprint,
    pub name: String,
    pub paired_at: Timestamp,
    /// Where this device was last reached, such as `192.168.0.59:7879`.
    #[serde(default)]
    pub address: Option<String>,
}

/// The devices this one trusts, kept in `paired.json` in the device folder.
/// Every call reads the file, so `kura sync unpair` takes effect on a running
/// server at its next connection.
#[derive(Debug, Clone)]
pub struct PairedDevices {
    dir: PathBuf,
}

impl PairedDevices {
    fn in_dir(dir: &Path) -> Self {
        Self { dir: dir.to_owned() }
    }

    pub fn list(&self) -> Result<Vec<PairedDevice>> {
        let file = self.dir.join(PAIRED_FILE);
        match read_if_present(&file)? {
            Some(json) => serde_json::from_slice(&json).map_err(|e| setup(&file, e)),
            None => Ok(Vec::new()),
        }
    }

    /// Whether a device with that fingerprint was paired. Every decision to
    /// trust a device comes through here.
    pub fn trusts(&self, fingerprint: Fingerprint) -> Result<bool> {
        Ok(self.list()?.iter().any(|d| d.fingerprint == fingerprint))
    }

    /// The paired device `which` names: its exact name, or at least 4 hex digits
    /// of its fingerprint (spaces ignored, any case). Two matches are an error.
    pub fn find(&self, which: &str) -> Result<Option<PairedDevice>> {
        let digits: String = which.chars().filter(|c| !c.is_whitespace()).collect::<String>().to_lowercase();
        let mut found: Vec<_> = self
            .list()?
            .into_iter()
            .filter(|d| d.name == which || digits.len() >= 4 && d.fingerprint.to_string().starts_with(&digits))
            .collect();
        match found.len() {
            0 | 1 => Ok(found.pop()),
            n => Err(Error::Sync(format!(
                "'{which}' matches {n} devices; use more of the fingerprint from `kura sync devices`"
            ))),
        }
    }

    /// Adds `device`, in place of any earlier pairing with the same fingerprint.
    pub fn add(&self, device: PairedDevice) -> Result<()> {
        self.change(|devices| {
            devices.retain(|d| d.fingerprint != device.fingerprint);
            devices.push(device);
            true
        })
        .map(drop)
    }

    /// Whether a device with that fingerprint was paired.
    pub fn remove(&self, fingerprint: Fingerprint) -> Result<bool> {
        self.change(|devices| {
            let before = devices.len();
            devices.retain(|d| d.fingerprint != fingerprint);
            devices.len() != before
        })
    }

    /// Notes where a paired device was reached. Does nothing for one that isn't
    /// paired, or when the address is already the one kept.
    pub fn set_address(&self, fingerprint: Fingerprint, address: &str) -> Result<()> {
        self.change(|devices| match devices.iter_mut().find(|d| d.fingerprint == fingerprint) {
            Some(d) if d.address.as_deref() != Some(address) => {
                d.address = Some(address.to_owned());
                true
            }
            _ => false,
        })
        .map(drop)
    }

    /// Runs `edit` on the list under the device lock, and saves it if `edit` says it changed.
    fn change(&self, edit: impl FnOnce(&mut Vec<PairedDevice>) -> bool) -> Result<bool> {
        let _lock = lock(&self.dir)?;
        let mut devices = self.list()?;
        let changed = edit(&mut devices);
        if changed {
            let file = self.dir.join(PAIRED_FILE);
            let json = serde_json::to_vec_pretty(&devices).map_err(|e| setup(&file, e))?;
            write_private(&self.dir, &file, &json)?;
        }
        Ok(changed)
    }
}

fn read_if_present(file: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(file) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(setup(file, e)),
    }
}

/// Holds the exclusive lock on this device's folder until dropped, so key
/// creation and edits to `paired.json` from different processes take turns.
fn lock(dir: &Path) -> Result<File> {
    let file = dir.join(LOCK_FILE);
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(false);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let lock = options.open(&file).map_err(|e| setup(&file, e))?;
    lock.lock().map_err(|e| setup(&file, e))?;
    Ok(lock)
}

/// Writes `file` readable by this user only, through a temporary file so a
/// crash never leaves half of it.
fn write_private(dir: &Path, file: &Path, bytes: &[u8]) -> Result<()> {
    fs::create_dir_all(dir).map_err(|e| setup(dir, e))?;
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let unique = format!("{}.{}.tmp", std::process::id(), COUNTER.fetch_add(1, Ordering::Relaxed));
    let temp = file.with_extension(unique);
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut out = options.open(&temp).map_err(|e| setup(&temp, e))?;
    out.write_all(bytes).and_then(|()| out.sync_all()).map_err(|e| setup(&temp, e))?;
    fs::rename(&temp, file).map_err(|e| setup(file, e))
}

fn host_name() -> String {
    let mut buf = [0u8; 256];
    // SAFETY: gethostname writes at most `buf.len()` bytes into `buf`.
    let ok = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) } == 0;
    let name = if ok {
        String::from_utf8_lossy(buf.split(|&b| b == 0).next().unwrap_or_default()).into_owned()
    } else {
        String::new()
    };
    clean_name(name.strip_suffix(".local").unwrap_or(&name))
}

/// A device name safe to store and print, whether it's ours or came from the
/// network: no control or invisible formatting characters, at most 64 characters.
pub(crate) fn clean_name(name: &str) -> String {
    let invisible = |c: char| {
        c.is_control()
            || matches!(c, '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{2069}' | '\u{FEFF}')
    };
    let name: String = name.chars().filter(|&c| !invisible(c)).take(MAX_NAME).collect();
    if name.trim().is_empty() { "unnamed device".to_owned() } else { name.trim().to_owned() }
}

fn setup(path: &Path, e: impl fmt::Display) -> Error {
    Error::Setup(format!("sync device file {}: {e}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_device_keeps_its_key_and_two_devices_differ() {
        let tmp = tempfile::tempdir().unwrap();
        let first = Device::open(&tmp.path().join("a")).unwrap();
        let again = Device::open(&tmp.path().join("a")).unwrap();
        let other = Device::open(&tmp.path().join("b")).unwrap();
        assert_eq!(first.key.fingerprint(), again.key.fingerprint());
        assert_ne!(first.key.fingerprint(), other.key.fingerprint());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode(&first.dir.join(KEY_FILE)), 0o600);
            assert_eq!(mode(&first.dir), 0o700);
        }
    }

    #[test]
    fn pairings_are_kept_replaced_found_and_removed() {
        let tmp = tempfile::tempdir().unwrap();
        let me = Device::open(tmp.path()).unwrap();
        let fingerprint = me.key.fingerprint();
        let device = |name: &str| PairedDevice {
            fingerprint,
            name: name.to_owned(),
            paired_at: Timestamp::UNIX_EPOCH,
            address: None,
        };
        assert_eq!(me.paired.list().unwrap(), []);
        me.paired.add(device("mac")).unwrap();
        me.paired.add(device("macbook")).unwrap();
        assert_eq!(Device::open(tmp.path()).unwrap().paired.list().unwrap(), [device("macbook")]);

        let hex = fingerprint.to_string();
        let spaced = format!("{} {}", hex[..4].to_uppercase(), &hex[4..8]);
        assert_eq!(me.paired.find(&spaced).unwrap().unwrap().name, "macbook");
        assert_eq!(me.paired.find("macbook").unwrap().unwrap().fingerprint, fingerprint);
        assert_eq!(me.paired.find(&hex[..3]).unwrap(), None);

        me.paired.set_address(fingerprint, "10.0.0.2:7879").unwrap();
        assert_eq!(me.paired.find("macbook").unwrap().unwrap().address.as_deref(), Some("10.0.0.2:7879"));
        assert!(me.paired.trusts(fingerprint).unwrap());
        assert!(me.paired.remove(fingerprint).unwrap());
        assert!(!me.paired.remove(fingerprint).unwrap());
        assert!(!me.paired.trusts(fingerprint).unwrap());
    }

    #[test]
    fn names_lose_control_and_invisible_characters() {
        assert_eq!(clean_name("ar\u{202E}sene\u{200B}\n"), "arsene");
        assert_eq!(clean_name("\u{FEFF} "), "unnamed device");
    }
}
