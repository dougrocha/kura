use std::{
    fmt,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    marker::PhantomData,
    path::{Path, PathBuf},
    str::FromStr,
    sync::atomic::{AtomicU64, Ordering},
};

use jiff::Timestamp;
use kura_core::{Error, Result};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, pem::PemObject};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};

use crate::{
    tailnet::{NodeId, TailscaleSync},
    tls::Caller,
};

const KEY_FILE: &str = "device.pem";
const PAIRED_FILE: &str = "paired.json";
const BLOCKED_FILE: &str = "blocked.json";
const SYNCED_FILE: &str = "synced.json";
const LOCK_FILE: &str = "lock";
#[cfg(unix)]
const SOCKET_FILE: &str = "sync.sock";
const CONTROL_FILE: &str = "sync.control";
const MAX_NAME: usize = 64;

#[cfg(unix)]
pub fn socket_path(dir: &Path) -> PathBuf {
    dir.join(SOCKET_FILE)
}

pub fn control_path(dir: &Path) -> PathBuf {
    dir.join(CONTROL_FILE)
}

pub struct Device {
    pub key: DeviceKey,
    pub paired: PairedDevices,
    pub blocked: BlockedDevices,
    pub(crate) synced: SyncedStamps,
    pub dir: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Trust {
    Paired,
    Tailnet(NodeId),
}

impl Device {
    pub fn open(dir: &Path) -> Result<Self> {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(dir).map_err(|e| setup(dir, e))?;
        Ok(Self {
            key: DeviceKey::load_or_create(dir)?,
            paired: PairedDevices(Store::in_dir(dir, PAIRED_FILE)),
            blocked: BlockedDevices(Store::in_dir(dir, BLOCKED_FILE)),
            synced: SyncedStamps(Store::in_dir(dir, SYNCED_FILE)),
            dir: dir.to_owned(),
        })
    }

    pub(crate) fn trust(&self, caller: &Caller, tailscale: TailscaleSync) -> Result<Option<Trust>> {
        if self.paired.trusts(caller.fingerprint)? {
            return Ok(Some(Trust::Paired));
        }
        let (TailscaleSync::On, Some(claim)) = (tailscale, &caller.claim) else { return Ok(None) };
        let node = &claim.node().id;
        if self.blocked.blocks(caller.fingerprint, Some(node))? {
            return Ok(None);
        }
        Ok(Some(Trust::Tailnet(node.clone())))
    }

    pub fn remove(&self, fingerprint: Fingerprint, node: Option<NodeId>, name: &str) -> Result<Removed> {
        let held = DeviceLock::acquire(&self.dir)?;
        self.blocked.add_held(&held, Blocked { fingerprint, node, name: clean_name(name), at: Timestamp::now() })?;
        let was_paired = self.paired.remove_held(&held, fingerprint)?;
        Ok(if was_paired { Removed::WasPaired } else { Removed::OnlyBlocked })
    }

    /// With `remove`, the only change to the two lists: each holds the lock across both, so no
    /// certificate is ever paired and blocked at once.
    pub fn pair(&self, device: PairedDevice) -> Result<()> {
        pair(&self.paired, &self.blocked, device)
    }
}

/// What `Device::remove` found: the device is blocked either way.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Removed {
    /// It had been paired, and that pairing is gone.
    WasPaired,
    /// It was never paired, only seen on Tailscale, so only the block is new.
    OnlyBlocked,
}

pub(crate) fn pair(paired: &PairedDevices, blocked: &BlockedDevices, device: PairedDevice) -> Result<()> {
    let held = DeviceLock::acquire(&paired.0.dir)?;
    blocked.lift_certificate_held(&held, device.fingerprint)?;
    paired.add_held(&held, device)
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(into = "String", try_from = "String")]
pub struct Fingerprint([u8; 32]);

impl Fingerprint {
    pub fn of(cert: &CertificateDer<'_>) -> Self {
        Self(Sha256::digest(cert.as_ref()).into())
    }

    pub(crate) fn from_bytes(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    pub fn short(&self) -> String {
        let hex = kura_core::hex::encode(&self.0[..6]);
        format!("{} {} {}", &hex[0..4], &hex[4..8], &hex[8..12])
    }
}

impl fmt::Display for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&kura_core::hex::encode(self.0))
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
        kura_core::hex::decode_to_slice(s, &mut bytes).map_err(|_| format!("'{s}' is not a device fingerprint"))?;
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
    fn load_or_create(dir: &Path) -> Result<Self> {
        let file = dir.join(KEY_FILE);
        let pem = match read_if_present(&file)? {
            Some(pem) => pem,
            None => {
                let _lock = DeviceLock::acquire(dir)?;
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
    #[serde(default)]
    pub address: Option<String>,
}

#[derive(Debug, Clone)]
struct Store<T> {
    dir: PathBuf,
    file: &'static str,
    items: PhantomData<fn() -> T>,
}

impl<T: Serialize + DeserializeOwned> Store<T> {
    fn in_dir(dir: &Path, file: &'static str) -> Self {
        Self { dir: dir.to_owned(), file, items: PhantomData }
    }

    fn list(&self) -> Result<Vec<T>> {
        let file = self.dir.join(self.file);
        match read_if_present(&file)? {
            Some(json) => serde_json::from_slice(&json).map_err(|e| setup(&file, e)),
            None => Ok(Vec::new()),
        }
    }

    fn change(&self, edit: impl FnOnce(&mut Vec<T>) -> bool) -> Result<bool> {
        self.change_held(&DeviceLock::acquire(&self.dir)?, edit)
    }

    fn change_held(&self, _held: &DeviceLock, edit: impl FnOnce(&mut Vec<T>) -> bool) -> Result<bool> {
        let mut items = self.list()?;
        let changed = edit(&mut items);
        if changed {
            let file = self.dir.join(self.file);
            let json = serde_json::to_vec_pretty(&items).map_err(|e| setup(&file, e))?;
            write_private(&self.dir, &file, &json)?;
        }
        Ok(changed)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SyncedAt {
    pub(crate) fingerprint: Fingerprint,
    pub(crate) at: Timestamp,
}

#[derive(Debug, Clone)]
pub(crate) struct SyncedStamps(Store<SyncedAt>);

impl SyncedStamps {
    pub(crate) fn load(&self) -> Vec<SyncedAt> {
        self.0.list().unwrap_or_else(|e| {
            kura_core::warn(format!("ignoring the last-sync times: {e}"));
            Vec::new()
        })
    }

    pub(crate) fn change(&self, edit: impl FnOnce(&mut Vec<SyncedAt>)) -> Result<()> {
        let _held = DeviceLock::acquire(&self.0.dir)?;
        let mut stamps = self.0.list().unwrap_or_default();
        edit(&mut stamps);
        let file = self.0.dir.join(self.0.file);
        let json = serde_json::to_vec_pretty(&stamps).map_err(|e| setup(&file, e))?;
        write_private(&self.0.dir, &file, &json)
    }
}

pub fn name_match<T>(
    devices: impl IntoIterator<Item = T>,
    which: &str,
    identity: impl Fn(&T) -> (&str, Fingerprint),
) -> Result<Option<T>> {
    let digits: String = which.chars().filter(|c| !c.is_whitespace()).collect::<String>().to_lowercase();
    let mut found: Vec<_> = devices
        .into_iter()
        .filter(|d| {
            let (name, fingerprint) = identity(d);
            name == which || digits.len() >= 4 && fingerprint.to_string().starts_with(&digits)
        })
        .collect();
    match found.len() {
        0 | 1 => Ok(found.pop()),
        n => Err(Error::Sync(format!(
            "'{which}' matches {n} devices; use more of the fingerprint from `kura sync devices`"
        ))),
    }
}

#[derive(Debug, Clone)]
pub struct PairedDevices(Store<PairedDevice>);

impl PairedDevices {
    pub fn list(&self) -> Result<Vec<PairedDevice>> {
        self.0.list()
    }

    pub fn trusts(&self, fingerprint: Fingerprint) -> Result<bool> {
        Ok(self.list()?.iter().any(|d| d.fingerprint == fingerprint))
    }

    pub fn find(&self, which: &str) -> Result<Option<PairedDevice>> {
        name_match(self.list()?, which, |d| (&d.name, d.fingerprint))
    }

    fn add_held(&self, held: &DeviceLock, device: PairedDevice) -> Result<()> {
        self.0
            .change_held(held, |devices| {
                devices.retain(|d| d.fingerprint != device.fingerprint);
                devices.push(device);
                true
            })
            .map(drop)
    }

    fn remove_held(&self, held: &DeviceLock, fingerprint: Fingerprint) -> Result<bool> {
        self.0.change_held(held, |devices| {
            let before = devices.len();
            devices.retain(|d| d.fingerprint != fingerprint);
            devices.len() != before
        })
    }

    pub fn set_address(&self, fingerprint: Fingerprint, address: &str) -> Result<()> {
        self.0
            .change(|devices| match devices.iter_mut().find(|d| d.fingerprint == fingerprint) {
                Some(d) if d.address.as_deref() != Some(address) => {
                    d.address = Some(address.to_owned());
                    true
                }
                _ => false,
            })
            .map(drop)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Blocked {
    pub fingerprint: Fingerprint,
    #[serde(default)]
    pub node: Option<NodeId>,
    pub name: String,
    pub at: Timestamp,
}

#[derive(Debug, Clone)]
pub struct BlockedDevices(Store<Blocked>);

impl BlockedDevices {
    pub fn list(&self) -> Result<Vec<Blocked>> {
        self.0.list()
    }

    pub fn blocks(&self, fingerprint: Fingerprint, node: Option<&NodeId>) -> Result<bool> {
        Ok(self.list()?.iter().any(|b| b.fingerprint == fingerprint || node.is_some() && b.node.as_ref() == node))
    }

    fn add_held(&self, held: &DeviceLock, blocked: Blocked) -> Result<()> {
        self.0
            .change_held(held, |list| {
                list.retain(|b| b.fingerprint != blocked.fingerprint);
                list.push(blocked);
                true
            })
            .map(drop)
    }

    pub(crate) fn lift_certificate(&self, fingerprint: Fingerprint) -> Result<bool> {
        self.lift_certificate_held(&DeviceLock::acquire(&self.0.dir)?, fingerprint)
    }

    fn lift_certificate_held(&self, held: &DeviceLock, fingerprint: Fingerprint) -> Result<bool> {
        self.0.change_held(held, |list| {
            let before = list.len();
            list.retain(|b| b.fingerprint != fingerprint);
            list.len() != before
        })
    }

    pub(crate) fn lift_node(&self, node: &NodeId) -> Result<Vec<Blocked>> {
        let mut lifted = Vec::new();
        self.0.change(|list| {
            let (gone, kept) = std::mem::take(list).into_iter().partition(|b| b.node.as_ref() == Some(node));
            *list = kept;
            lifted = gone;
            !lifted.is_empty()
        })?;
        Ok(lifted)
    }
}

fn read_if_present(file: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(file) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(setup(file, e)),
    }
}

pub(crate) struct DeviceLock {
    _file: File,
}

impl DeviceLock {
    pub(crate) fn acquire(dir: &Path) -> Result<Self> {
        let file = dir.join(LOCK_FILE);
        let mut options = OpenOptions::new();
        options.write(true).create(true).truncate(false);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let lock = options.open(&file).map_err(|e| setup(&file, e))?;
        lock.lock().map_err(|e| setup(&file, e))?;
        Ok(Self { _file: lock })
    }
}

pub(crate) fn write_private(dir: &Path, file: &Path, bytes: &[u8]) -> Result<()> {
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

/// iOS gives every app the host name `localhost`, and the phone's own name only
/// to apps Apple grants it to.
#[cfg(target_os = "ios")]
fn host_name() -> String {
    "iPhone".to_owned()
}

#[cfg(windows)]
fn host_name() -> String {
    use windows_sys::Win32::System::SystemInformation::{ComputerNamePhysicalDnsHostname, GetComputerNameExW};
    let mut buf = [0u16; 256];
    let mut len = buf.len() as u32;
    let ok = unsafe { GetComputerNameExW(ComputerNamePhysicalDnsHostname, buf.as_mut_ptr(), &mut len) } != 0;
    let name = if ok { String::from_utf16_lossy(&buf[..len as usize]) } else { String::new() };
    clean_name(&name)
}

#[cfg(not(any(target_os = "ios", windows)))]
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
    use crate::tailnet::{Node, UserId, claim};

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
        me.pair(device("mac")).unwrap();
        me.pair(device("macbook")).unwrap();
        assert_eq!(Device::open(tmp.path()).unwrap().paired.list().unwrap(), [device("macbook")]);

        assert_eq!(me.paired.find("macbook").unwrap().unwrap().fingerprint, fingerprint);
        let hex = fingerprint.to_string();
        assert_eq!(me.paired.find(&hex[..3]).unwrap(), None);
        assert_eq!(me.paired.find(&hex[..6]).unwrap().unwrap().name, "macbook");

        me.paired.set_address(fingerprint, "10.0.0.2:7879").unwrap();
        assert_eq!(me.paired.find("macbook").unwrap().unwrap().address.as_deref(), Some("10.0.0.2:7879"));
        let twin = PairedDevice { fingerprint: fp(9), ..device("macbook") };
        me.pair(twin).unwrap();
        assert!(me.paired.find("macbook").is_err(), "a name two devices share is ambiguous");
        assert_eq!(me.remove(fingerprint, None, "macbook").unwrap(), Removed::WasPaired);
        assert_eq!(me.remove(fingerprint, None, "macbook").unwrap(), Removed::OnlyBlocked);
    }

    fn caller(fingerprint: Fingerprint, node: Option<Node>) -> Caller {
        Caller { fingerprint, address: "100.64.0.2:5000".parse().unwrap(), claim: node.map(claim) }
    }

    fn node(id: &str) -> Node {
        Node {
            id: NodeId(id.into()),
            user: UserId(1),
            name: id.into(),
            dns_name: None,
            ips: vec![],
            tagged: false,
            online: true,
        }
    }

    fn fp(n: u8) -> Fingerprint {
        format!("{n:02x}").repeat(32).parse().unwrap()
    }

    #[test]
    fn a_paired_device_is_trusted_on_any_route_and_tailscale_only_when_it_vouches_is_on_and_it_was_not_removed() {
        let tmp = tempfile::tempdir().unwrap();
        let me = Device::open(tmp.path()).unwrap();
        let paired =
            PairedDevice { fingerprint: fp(1), name: "mac".into(), paired_at: Timestamp::now(), address: None };
        me.pair(paired).unwrap();

        for tailscale in [TailscaleSync::On, TailscaleSync::Off] {
            assert_eq!(me.trust(&caller(fp(1), None), tailscale).unwrap(), Some(Trust::Paired));
        }
        assert_eq!(me.trust(&caller(fp(2), None), TailscaleSync::On).unwrap(), None);
        let claim = caller(fp(2), Some(node("n2")));
        assert_eq!(me.trust(&claim, TailscaleSync::On).unwrap(), Some(Trust::Tailnet(NodeId("n2".into()))));
        assert_eq!(me.trust(&claim, TailscaleSync::Off).unwrap(), None);
        me.remove(fp(2), None, "x").unwrap();
        assert_eq!(me.trust(&claim, TailscaleSync::On).unwrap(), None);
        assert!(me.blocked.lift_certificate(fp(2)).unwrap());
        me.remove(fp(9), Some(NodeId("n2".into())), "x").unwrap();
        assert_eq!(me.trust(&claim, TailscaleSync::On).unwrap(), None);
        assert_eq!(
            me.trust(&caller(fp(2), Some(node("n3"))), TailscaleSync::On).unwrap(),
            Some(Trust::Tailnet(NodeId("n3".into())))
        );
        assert_eq!(me.blocked.lift_node(&NodeId("n2".into())).unwrap().len(), 1);
        assert_eq!(me.trust(&claim, TailscaleSync::On).unwrap(), Some(Trust::Tailnet(NodeId("n2".into()))));
    }

    #[test]
    fn removing_blocks_however_the_device_was_trusted_and_the_block_survives_a_restart() {
        let tmp = tempfile::tempdir().unwrap();
        let me = Device::open(tmp.path()).unwrap();
        assert_eq!(me.blocked.list().unwrap(), [], "a missing blocked.json is empty");
        assert!(!tmp.path().join(BLOCKED_FILE).exists());
        let paired =
            PairedDevice { fingerprint: fp(1), name: "mac".into(), paired_at: Timestamp::now(), address: None };
        me.pair(paired).unwrap();

        assert_eq!(me.remove(fp(1), Some(NodeId("n1".into())), "mac\u{202E}").unwrap(), Removed::WasPaired);
        assert_eq!(me.remove(fp(2), None, "iphone").unwrap(), Removed::OnlyBlocked);
        assert!(!me.paired.trusts(fp(1)).unwrap());

        let reopened = Device::open(tmp.path()).unwrap();
        let blocked = reopened.blocked.list().unwrap();
        assert_eq!(blocked.len(), 2);
        assert_eq!(
            (blocked[0].fingerprint, blocked[0].node.clone(), blocked[0].name.as_str()),
            (fp(1), Some(NodeId("n1".into())), "mac")
        );
        assert!(reopened.blocked.blocks(fp(1), None).unwrap());
        assert!(reopened.blocked.blocks(fp(7), Some(&NodeId("n1".into()))).unwrap());
        assert!(!reopened.blocked.blocks(fp(7), Some(&NodeId("n7".into()))).unwrap());
        assert!(!reopened.blocked.blocks(fp(7), None).unwrap());

        fs::write(tmp.path().join(BLOCKED_FILE), "not json").unwrap();
        assert!(reopened.trust(&caller(fp(5), Some(node("n5"))), TailscaleSync::On).is_err());
    }

    #[test]
    fn removing_a_device_seen_only_over_tailscale_blocks_its_node_and_pairing_lifts_the_block() {
        let tmp = tempfile::tempdir().unwrap();
        let me = Device::open(tmp.path()).unwrap();
        let on = TailscaleSync::On;
        let seen_as_n1 = |certificate| caller(certificate, Some(node("n1")));
        assert_eq!(me.trust(&seen_as_n1(fp(1)), on).unwrap(), Some(Trust::Tailnet(NodeId("n1".into()))));

        assert_eq!(me.remove(fp(1), Some(NodeId("n1".into())), "iphone").unwrap(), Removed::OnlyBlocked);
        assert_eq!(me.trust(&seen_as_n1(fp(1)), on).unwrap(), None, "its certificate is blocked");
        assert_eq!(me.trust(&seen_as_n1(fp(2)), on).unwrap(), None, "so is whatever else its node shows");
        assert_eq!(me.trust(&caller(fp(2), Some(node("n2"))), on).unwrap(), Some(Trust::Tailnet(NodeId("n2".into()))));

        let paired =
            PairedDevice { fingerprint: fp(1), name: "iphone".into(), paired_at: Timestamp::now(), address: None };
        me.pair(paired).unwrap();
        assert_eq!(me.blocked.list().unwrap(), []);
        assert_eq!(me.trust(&seen_as_n1(fp(1)), on).unwrap(), Some(Trust::Paired));
        assert_eq!(me.trust(&seen_as_n1(fp(2)), on).unwrap(), Some(Trust::Tailnet(NodeId("n1".into()))));
    }
}
