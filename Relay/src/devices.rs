//! Registered phones (devices.json) and whether the phone app is open on a phone right now.

use crate::agents::grants::Grant;
use crate::auth::is_device_id;
use crate::debug;
use crate::desk::{Moment, CLAIM_LIFE};
use crate::info;
use crate::net::Url;
use crate::notice::SeenDevices;
use crate::util::{now_iso, sha256_hex, Json};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::fs::{File, TryLockError};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// One phone that asked for pushes: where its push gateway is and the secret that lets this
/// helper push to it, and to no other phone. The helper never sees an APNs token.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct Device {
    /// The app's install id (8 hex), which it also puts at the end of its Rex client label
    /// ("… #<id>"). One registration per id.
    pub device_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_name: Option<String>,
    /// sandbox | production. Informational: the gateway knows which APNs host the phone is on.
    pub environment: String,
    /// The gateway's origin (`https://host`), one the helper's allowlist holds.
    pub gateway: String,
    /// Who registered it, as the Rex server identified them (`auth::identity_of`). Only the
    /// same identity may replace or remove this registration.
    pub owner: String,
    /// Sent as the bearer token of every push to this phone. Never logged.
    pub push_secret: String,
    /// True while the phone's user has notifications from this computer switched off
    /// (`set_push_paused`). A paused phone is sent nothing; the rest of its registration
    /// stays, so switching back on needs nothing new from the gateway.
    #[serde(default)]
    pub paused: bool,
    /// The phone's presence key (`presence.rs`), given only to computers the phone confirmed
    /// as its owner's own. None: no desk presence across computers for this phone. Never
    /// logged.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub presence_key: Option<String>,
    /// What the phone's app can take in a push (`push::UNNAMED_RECORDS`). 0: an app that said
    /// nothing, from before this field.
    #[serde(default)]
    pub push_version: u64,
    /// `owner` says which computer it is of, where that isn't this one (`relay::identity_at`). False in an
    /// entry of a version from before that.
    #[serde(default)]
    pub placed: bool,
    /// What the phone calls each Rex server it reaches in a way that this helper can't tell (SSH), by the
    /// server's own address (`relay::Server::at`). Its pushes name the server so.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub known_as: BTreeMap<String, String>,
    /// What someone at this computer allowed the phone (agents/grants.rs). It lasts as long as
    /// this registration: its owner and its secret.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant: Option<Grant>,
    /// Another number after each registration, each change of `grant` and each time it is read from
    /// the file, in memory only. No number is given twice.
    #[serde(skip)]
    pub change: u64,
    #[serde(default)]
    pub registered_at: String,
    #[serde(default)]
    pub updated_at: String,
}

/// Leaves the secret out, so a `{:?}` in a log line or a failed assertion can't leak it.
impl std::fmt::Debug for Device {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Device")
            .field("device_id", &self.device_id)
            .field("device_name", &self.device_name)
            .field("environment", &self.environment)
            .field("gateway", &self.gateway)
            .field("owner", &self.owner)
            .field("paused", &self.paused)
            .finish_non_exhaustive()
    }
}

/// True for a stored gateway address the helper could send to at all. Whether it is still
/// one the helper may push through is the allowlist's call (`DeviceStore::keep_gateways`).
fn gateway_usable(s: &str) -> bool {
    Url::parse(s).is_some_and(|u| u.secure || u.is_loopback())
}

/// What the helper keeps of a secret it must recognise again without holding on to it.
pub fn secret_hash(secret: &str) -> String {
    sha256_hex(secret.as_bytes())
}

/// How long after a first `401` a second one must come before the secret is given up.
pub const STRIKE_GAP: f64 = 60.0;

/// The gateway's `401` answers per secret (by hash), kept in memory. One `401` can be a
/// passing fault at the gateway; a second one a minute or more later means the phone really
/// took the secret back.
#[derive(Debug, Default)]
pub struct Strikes(HashMap<String, f64>);

impl Strikes {
    /// Notes a `401` for this secret at `now`. True when it is the second one at least
    /// `STRIKE_GAP` after the first: drop the registration.
    pub fn refused(&mut self, hash: &str, now: f64) -> bool {
        match self.0.get(hash) {
            Some(first) if now - first >= STRIKE_GAP => {
                self.0.remove(hash);
                true
            }
            Some(_) => false,
            None => {
                self.0.insert(hash.to_string(), now);
                false
            }
        }
    }

    /// The gateway took the secret again, or the registration is gone: start over.
    pub fn clear(&mut self, hash: &str) {
        self.0.remove(hash);
    }
}

impl Device {
    pub fn new(device_id: &str, gateway: &str, push_secret: &str, environment: &str, owner: &str) -> Device {
        let now = now_iso();
        Device {
            device_id: device_id.into(),
            device_name: None,
            environment: environment.into(),
            gateway: gateway.into(),
            owner: owner.into(),
            push_secret: push_secret.into(),
            paused: false,
            presence_key: None,
            push_version: 0,
            placed: true,
            known_as: BTreeMap::new(),
            grant: None,
            change: 0,
            registered_at: now.clone(),
            updated_at: now,
        }
    }

    /// The gateway hands out 43 base64url characters. Anything else that could sit in a header
    /// and a JSON file is refused.
    pub fn is_valid_secret(s: &str) -> bool {
        (16..=128).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    }

    /// A name a phone may give a server: a short word, nothing that could break a line or a push.
    pub fn is_valid_name(s: &str) -> bool {
        (1..=128).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_graphic())
    }

    /// An entry of devices.json this helper can use. One written before the gateway (it has an
    /// APNs token and no secret) is not, and neither is one that doesn't say who registered it.
    fn usable(&self) -> bool {
        is_device_id(&self.device_id) && Device::is_valid_secret(&self.push_secret) && gateway_usable(&self.gateway) && !self.owner.is_empty()
    }

    pub fn allows(&self, what: &str) -> bool {
        self.grant.as_ref().is_some_and(|g| g.allows.iter().any(|a| a == what))
    }

    /// The name for log lines.
    pub fn who(&self) -> String {
        self.device_name.clone().unwrap_or_else(|| format!("#{}", self.device_id))
    }
}

/// devices.json: the registered phones, one per device id. Next to it, seen_devices.json: every
/// device id that ever registered, which outlives an unregister; dropped_secrets.json: the
/// hashes of secrets the gateway refused; and private_phones.json: which phones want no names
/// and words in their notifications, whatever becomes of their registrations.
pub struct DeviceStore {
    pub path: PathBuf,
    pub devices: Vec<Device>,
    seen: SeenDevices,
    /// SHA-256 of secrets the gateway refused, oldest first. Never the secrets themselves.
    dropped: Vec<String>,
    wishes: Wishes,
    /// A dry run keeps the seen ids in memory only, so it doesn't use up a phone's notice.
    dry_run: bool,
    /// What devices.json looked like when this process last read or wrote it, to notice when
    /// `rex-duo-helper forget` changed it.
    stamp: Option<Stamp>,
    /// The file was read again, and `sync` has not said so yet.
    reread: bool,
    /// The last `Device::change` given.
    changes: u64,
}

/// What tells one version of a file from the next. Every write goes through a rename, which
/// alone changes it.
type Stamp = crate::platform::FileStamp;

fn stamp(path: &Path) -> Option<Stamp> {
    crate::platform::file_stamp(path)
}

/// The most refused secrets remembered. Past it the oldest goes: by then the phone has long
/// had a new one.
pub const DROPPED_LIMIT: usize = 256;
/// The most phones whose wish for notifications without words is remembered.
const PRIVATE_LIMIT: usize = 256;

/// A state file written by `write_json`, read through `read_secret` (on Windows one that others
/// could read is made private first, and a link or a file of another user's is refused).
/// Anything that can't be read is `T::default()`, and logged unless the file is not there.
pub(crate) fn read_json<T: serde::de::DeserializeOwned + Default>(path: &Path) -> T {
    match crate::platform::read_secret(path) {
        Ok(data) => serde_json::from_slice(&data).unwrap_or_else(|e| {
            info!("could not read {}: {e}", path.display());
            T::default()
        }),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => T::default(),
        Err(e) => {
            info!("could not read {}: {e}", path.display());
            T::default()
        }
    }
}

/// Writes through a temporary file that only this user can read from the moment it exists.
pub(crate) fn write_json<T: Serialize + ?Sized>(path: &Path, value: &T) {
    let _ = try_write_json(path, value);
}

/// `write_json` for a caller that acts on a failure. The failure is logged here either way.
pub(crate) fn try_write_json<T: Serialize + ?Sized>(path: &Path, value: &T) -> Result<(), String> {
    let write = || -> std::io::Result<()> {
        use std::io::Write;
        crate::platform::write_private_with(path, |f| {
            f.write_all(&serde_json::to_vec_pretty(value)?)?;
            Ok(())
        })
    };
    write().map_err(|e| {
        let why = format!("could not write {}: {e}", path.display());
        info!("{why}");
        why
    })
}

/// private_phones.json: what each phone said of names and words in its notifications
/// (`set_push_private`, `PushMessage::private`), the newest last. In doubt they are left out:
/// words that got out can't be taken back.
#[derive(Default, Serialize, Deserialize)]
struct Wishes {
    /// The file could not be read once, so a phone that is not listed may have wanted none.
    lost: bool,
    phones: Vec<Wish>,
    /// The file does not say all of this.
    #[serde(skip)]
    unsaved: bool,
}

#[derive(Serialize, Deserialize)]
struct Wish {
    device_id: String,
    /// Who had registered the phone then. It says nothing for anyone else.
    owner: String,
    private: bool,
}

impl Wishes {
    fn read(path: &Path) -> Wishes {
        let why = match crate::platform::read_secret(path) {
            Ok(data) => match serde_json::from_slice(&data) {
                Ok(wishes) => return wishes,
                Err(e) => e.to_string(),
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Wishes::default(),
            Err(e) => e.to_string(),
        };
        info!("could not read {}: {why}; phones get no words until they ask for them", path.display());
        Wishes { lost: true, phones: vec![], unsaved: true }
    }
}

const PRIVATE_FILE: &str = "private_phones.json";
const SEEN_FILE: &str = "seen_devices.json";
const DROPPED_FILE: &str = "dropped_secrets.json";
const LOCK_FILE: &str = "devices.lock";
/// How long a change of the registrations waits for another process's.
const LOCK_WAIT: Duration = Duration::from_secs(2);

/// Held while devices.json is read, changed and written, by the running helper and by `forget`:
/// neither writes back what the other has just removed. The system lets go of it when a process
/// ends, however it ends, so the file that stays behind holds up nobody.
fn lock(devices: &Path) -> Result<File, String> {
    let path = devices.with_file_name(LOCK_FILE);
    let open = || crate::platform::open_private(&path);
    let take = || -> std::io::Result<File> {
        let file = open().or_else(|e| match e.kind() {
            ErrorKind::NotFound => path.parent().map_or(Ok(()), crate::platform::create_state_dir).and_then(|()| open()),
            // Left by a run as another user: it is no lock for this one.
            ErrorKind::PermissionDenied => std::fs::remove_file(&path).and_then(|()| open()),
            _ => Err(e),
        })?;
        let until = Instant::now() + LOCK_WAIT;
        loop {
            match file.try_lock() {
                Ok(()) => return Ok(file),
                Err(TryLockError::WouldBlock) if Instant::now() < until => std::thread::sleep(Duration::from_millis(10)),
                Err(e) => return Err(e.into()),
            }
        }
    };
    take().map_err(|e| {
        let why = format!("could not lock {}: {e}", path.display());
        info!("{why}");
        why
    })
}

/// The usable entries of a devices.json, one per device id.
fn usable_devices(entries: &[Value]) -> Vec<Device> {
    let mut devices: Vec<Device> = vec![];
    for d in entries.iter().filter_map(|e| serde_json::from_value::<Device>(e.clone()).ok()) {
        if d.usable() && !is_registered(&devices, &d.device_id) {
            devices.push(d);
        }
    }
    devices
}

/// The usable entries whose secret the gateway has not refused. One it has may still be in the
/// file, when that could not be written.
fn live_devices(entries: &[Value], dropped: &[String]) -> Vec<Device> {
    let mut devices = usable_devices(entries);
    devices.retain(|d| !dropped.contains(&secret_hash(&d.push_secret)));
    devices
}

fn is_registered(devices: &[Device], id: &str) -> bool {
    devices.iter().any(|d| d.device_id == id)
}

impl DeviceStore {
    pub fn open(path: PathBuf) -> DeviceStore {
        DeviceStore::load(path, false)
    }

    /// `open` for `--dry-run`: never writes seen_devices.json, and leaves a devices.json from an
    /// older helper as it is.
    pub fn open_dry_run(path: PathBuf) -> DeviceStore {
        DeviceStore::load(path, true)
    }

    fn load(path: PathBuf, dry_run: bool) -> DeviceStore {
        let stamp = stamp(&path);
        let entries: Vec<Value> = read_json(&path);
        let dropped: Vec<String> = read_json::<Vec<String>>(&path.with_file_name(DROPPED_FILE))
            .into_iter()
            .filter(|h| h.len() == 64 && h.bytes().all(|b| b.is_ascii_hexdigit()))
            .collect();
        // Entries from before the push gateway hold an APNs token and no secret. They can't be
        // used any more, so they go; the phone registers again the next time its app connects.
        let devices = live_devices(&entries, &dropped);
        // A phone registered before seen_devices.json existed (an older helper) counts as seen,
        // and so does one whose old entry was just dropped.
        let on_disk = SeenDevices::new(read_json::<Vec<String>>(&path.with_file_name(SEEN_FILE)));
        let mut seen = on_disk.clone();
        for id in entries.iter().filter_map(|e| e.str("device_id")) {
            seen.observe_keeping(id, |s| is_registered(&devices, s));
        }
        let wishes = Wishes::read(&path.with_file_name(PRIVATE_FILE));
        let mut store = DeviceStore { stamp, path, devices: vec![], seen, dropped, wishes, dry_run, reread: false, changes: 0 };
        store.take_in(devices);
        if store.seen != on_disk {
            store.save_seen();
        }
        if store.devices.len() != entries.len() && !dry_run {
            debug!("dropped {} registration(s) this helper can't use", entries.len() - store.devices.len());
            if let Ok(_lock) = store.lock() {
                let _ = store.save();
            }
        }
        store
    }

    /// The registrations as they are in the file. Each gets a new number: what was asked before
    /// they were read may be about others.
    fn take_in(&mut self, devices: Vec<Device>) {
        self.devices = devices;
        for d in &mut self.devices {
            self.changes += 1;
            d.change = self.changes;
        }
    }

    fn read(&mut self) {
        self.take_in(live_devices(&read_json::<Vec<Value>>(&self.path), &self.dropped));
    }

    /// Before each change: the lock, to hold until it is written, and the registrations as the
    /// file has them now.
    fn lock(&mut self) -> Result<File, String> {
        let lock = lock(&self.path)?;
        self.read_if_changed();
        Ok(lock)
    }

    fn read_if_changed(&mut self) {
        let now = stamp(&self.path);
        if now != self.stamp {
            self.read();
            self.stamp = now;
            self.reread = true;
        }
    }

    /// Writes devices.json, with the lock held. When that fails, the registrations in memory go back to the ones
    /// in the file, so what the helper does now and what it does after a restart are the same.
    fn save(&mut self) -> Result<(), String> {
        let written = try_write_json(&self.path, &self.devices);
        if written.is_err() {
            self.read();
        }
        self.stamp = stamp(&self.path);
        written
    }

    /// Reads devices.json again if something else wrote it since this process last did:
    /// `rex-duo-helper forget` removes a phone while the helper runs. Called before the
    /// registrations are used. True when it was read again since the last call, here or for a
    /// change.
    pub fn sync(&mut self) -> bool {
        self.read_if_changed();
        std::mem::take(&mut self.reread)
    }

    /// Drops registrations whose gateway `allowed` no longer takes (it left config.json).
    /// Returns how many went.
    pub fn keep_gateways(&mut self, allowed: impl Fn(&str) -> bool) -> usize {
        if self.devices.iter().all(|d| allowed(&d.gateway)) {
            return 0;
        }
        // A file that could not be written keeps them, and so does the helper.
        let lock = if self.dry_run { None } else { self.lock().ok() };
        if lock.is_none() && !self.dry_run {
            return 0;
        }
        let before = self.devices.len();
        self.devices.retain(|d| allowed(&d.gateway));
        if lock.is_some() {
            let _ = self.save();
        }
        before - self.devices.len()
    }

    /// The registration of a device id, if it has one.
    pub fn get(&self, device_id: &str) -> Option<&Device> {
        self.devices.iter().find(|d| d.device_id == device_id)
    }

    /// True when `identity` registered at least one phone here.
    pub fn owns_any(&self, identity: &str) -> bool {
        self.devices.iter().any(|d| d.owner == identity)
    }

    /// True for a secret the gateway refused. It can't be registered again.
    pub fn is_dropped(&self, secret: &str) -> bool {
        self.dropped.contains(&secret_hash(secret))
    }

    /// The gateway refused this secret for good: remembers its hash and removes the
    /// registration that still holds it (not one the phone has replaced meanwhile). True when
    /// a registration went. One that could not be taken out of the file is gone all the same
    /// (`live_devices`), and leaves the file with the next change.
    pub fn drop_secret(&mut self, device_id: &str, secret: &str) -> bool {
        let hash = secret_hash(secret);
        if !self.dropped.contains(&hash) {
            if self.dropped.len() >= DROPPED_LIMIT {
                self.dropped.remove(0);
            }
            self.dropped.push(hash);
            if !self.dry_run {
                write_json(&self.path.with_file_name(DROPPED_FILE), &self.dropped);
            }
        }
        let is_it = |d: &Device| d.device_id == device_id && d.push_secret == secret;
        let went = self.devices.iter().any(is_it);
        if went {
            let lock = self.lock();
            self.devices.retain(|d| !is_it(d));
            if lock.is_ok() {
                let _ = self.save();
            }
        }
        went
    }

    /// An array of ids, oldest first.
    fn save_seen(&self) {
        if !self.dry_run {
            write_json(&self.path.with_file_name(SEEN_FILE), &self.seen.ids().collect::<Vec<_>>());
        }
    }

    /// True the first time this device id registers: not after a new secret, an unregister or a
    /// restart. A full seen set drops its oldest id that isn't registered now.
    pub fn first_sight(&mut self, device_id: &str) -> bool {
        let devices = &self.devices;
        let new = self.seen.observe_keeping(device_id, |s| is_registered(devices, s));
        if new {
            self.save_seen();
        }
        new
    }

    /// Adds a phone, or replaces the registration its device id already has (the phone rotated
    /// its secret, or the app was installed again). Only the same registration sent again keeps
    /// what the phone was allowed. An error when the file could not be written: the
    /// registrations are then as they were.
    pub fn register(&mut self, mut d: Device) -> Result<Device, String> {
        let _lock = self.lock()?;
        if let Some(old) = self.devices.iter().find(|o| o.device_id == d.device_id) {
            d.registered_at = old.registered_at.clone();
            d.grant = old.grant.clone().filter(|_| (&old.owner, &old.push_secret) == (&d.owner, &d.push_secret));
        }
        self.changes += 1;
        d.change = self.changes;
        self.devices.retain(|o| o.device_id != d.device_id);
        self.devices.push(d.clone());
        self.save()?;
        Ok(d)
    }

    /// Whether the notifications to this phone, registered by `owner`, go without names and words.
    pub fn is_private(&self, device_id: &str, owner: &str) -> bool {
        self.wishes.phones.iter().find(|w| w.device_id == device_id && w.owner == owner).map_or(self.wishes.lost, |w| w.private)
    }

    /// Notes what the phone wants and writes the file. An error when it could not be written: the
    /// phone gets no words then, whatever it asked for.
    pub fn set_private(&mut self, device_id: &str, owner: &str, private: bool) -> Result<(), String> {
        if !self.wishes.unsaved && self.is_private(device_id, owner) == private {
            return Ok(());
        }
        let phones = &mut self.wishes.phones;
        phones.retain(|w| w.device_id != device_id || w.owner != owner);
        if phones.len() >= PRIVATE_LIMIT {
            if let Some(i) = phones.iter().position(|w| !is_registered(&self.devices, &w.device_id)) {
                phones.remove(i);
            }
        }
        phones.push(Wish { device_id: device_id.into(), owner: owner.into(), private });
        let written = try_write_json(&self.path.with_file_name(PRIVATE_FILE), &self.wishes);
        self.wishes.unsaved = written.is_err();
        if let (Err(_), Some(w)) = (&written, self.wishes.phones.last_mut()) {
            w.private = true;
        }
        written
    }

    /// Pauses or resumes a registered phone and writes the file when the value changed. False
    /// when the device id has no registration. An error when the file could not be written:
    /// the phone then has the value it had.
    pub fn set_paused(&mut self, device_id: &str, paused: bool) -> Result<bool, String> {
        self.set(device_id, |d, _| std::mem::replace(&mut d.paused, paused) != paused)
    }

    /// Notes what a registered phone is allowed; None takes all of it back. As `set_paused` in
    /// all else.
    pub fn allow(&mut self, device_id: &str, grant: Option<Grant>) -> Result<bool, String> {
        self.set(device_id, |d, number| {
            d.change = number;
            std::mem::replace(&mut d.grant, grant.clone()) != grant
        })
    }

    /// `change` says whether it changed anything. It is given a new number.
    fn set(&mut self, device_id: &str, change: impl FnOnce(&mut Device, u64) -> bool) -> Result<bool, String> {
        let _lock = self.lock()?;
        self.changes += 1;
        let Some(d) = self.devices.iter_mut().find(|d| d.device_id == device_id) else { return Ok(false) };
        if change(d, self.changes) {
            d.updated_at = now_iso();
            self.save()?;
        }
        Ok(true)
    }

    /// Removes a phone's registration. False when it has none. An error when the file could
    /// not be written: the phone is then still registered.
    pub fn remove(&mut self, device_id: &str) -> Result<bool, String> {
        let _lock = self.lock()?;
        let before = self.devices.len();
        self.devices.retain(|d| d.device_id != device_id);
        if self.devices.len() == before {
            return Ok(false);
        }
        self.save()?;
        Ok(true)
    }
}

/// `rex-duo-helper forget <device_id>`: removes a phone's registration from devices.json, for
/// when the account that registered it can no longer unregister it itself. The running helper
/// notices the file changed (`DeviceStore::sync`). True if the phone was registered.
pub fn forget(path: &Path, device_id: &str) -> Result<bool, String> {
    if !is_device_id(device_id) {
        return Err("a device id is 8 lowercase hex digits, as `rex-duo-helper status` and the log show it".into());
    }
    if !path.exists() {
        return Ok(false);
    }
    let _lock = lock(path)?;
    let mut devices = usable_devices(&read_json::<Vec<Value>>(path));
    if !is_registered(&devices, device_id) {
        return Ok(false);
    }
    devices.retain(|d| d.device_id != device_id);
    try_write_json(path, &devices)?;
    Ok(true)
}

/// A connected client, as `client.list` reports it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ClientSnapshot {
    pub client_id: String,
    pub kind: Option<String>,
    pub platform: Option<String>,
    pub name: Option<String>,
    pub label: Option<String>,
    pub connection_state: Option<String>,
    /// The process behind the connection, as the server saw it (`principal.pid` of a peer on
    /// this machine). Desk presence reads it (`desk::is_local_desktop_app`).
    pub pid: Option<u32>,
}

impl ClientSnapshot {
    pub fn parse(c: &Value) -> Option<ClientSnapshot> {
        let id = c.str("client_id")?;
        let info = c.obj("info").cloned().unwrap_or(Value::Null);
        let s = |v: &Value, k: &str| v.str(k).map(String::from);
        Some(ClientSnapshot {
            client_id: id.into(),
            kind: s(&info, "kind"),
            platform: s(&info, "platform"),
            name: s(&info, "name"),
            label: s(&info, "label"),
            connection_state: s(c, "connection_state"),
            pid: c
                .obj("principal")
                .filter(|p| matches!(p.str("kind"), Some("peer" | "windows_peer")))
                .and_then(|p| p.get("pid")?.as_u64())
                .and_then(|p| u32::try_from(p).ok()),
        })
    }
}

/// The device id at the end of a label: "Alex's iPhone #a1b2c3d4" -> "a1b2c3d4".
pub fn device_id_from_label(label: Option<&str>) -> Option<String> {
    let label = label?;
    let id = label[label.rfind('#')? + 1..].trim().to_lowercase();
    is_device_id(&id).then_some(id)
}

/// True while the phone app of this device is in front: an iOS app client whose label ends in
/// "#<device_id>" holds an in-front claim (`push_presence {active: true}`) younger than
/// `desk::CLAIM_LIFE`. A connection alone doesn't count, so a phone in a pocket stops counting
/// within minutes even when its app never said it went to the background.
pub fn is_app_claimed(d: &Device, clients: &[ClientSnapshot], claims: &HashMap<String, Moment>, now: Moment) -> bool {
    clients.iter().any(|c| {
        c.kind.as_deref() == Some("app")
            && c.platform.as_deref() == Some("ios")
            && c.connection_state.as_deref() != Some("lost")
            && claims.get(&c.client_id).is_some_and(|at| at.elapsed_to(&now) < CLAIM_LIFE)
            && device_id_from_label(c.label.as_deref()).is_some_and(|id| id == d.device_id)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const GATEWAY: &str = "https://push.example.workers.dev";

    fn secret(c: char) -> String {
        c.to_string().repeat(43)
    }

    const OWNER: &str = "tailscale:12345";

    fn phone(id: &str, c: char) -> Device {
        Device::new(id, GATEWAY, &secret(c), "sandbox", OWNER)
    }

    fn dev() -> Device {
        phone("a1b2c3d4", 's')
    }

    /// An entry as the helper wrote it before the gateway: a token, no secret.
    fn legacy(id: &str) -> Value {
        json!({"device_id": id, "device_name": "iPhone", "environment": "sandbox",
            "registered_at": "2026-11-16T19:56:39Z", "tailscale_node": "iphone194",
            "token": "4514dd00000000000000000000000000", "updated_at": "2026-11-16T22:40:18Z"})
    }

    fn app(id: &str, label: &str, state: &str, platform: &str) -> ClientSnapshot {
        ClientSnapshot {
            client_id: id.into(),
            kind: Some("app".into()),
            platform: Some(platform.into()),
            name: Some(crate::app_name!().into()),
            label: Some(label.into()),
            connection_state: Some(state.into()),
            pid: None,
        }
    }


    #[test]
    fn label_device_id() {
        assert_eq!(device_id_from_label(Some("Alex's iPhone #A1B2C3D4")).as_deref(), Some("a1b2c3d4"));
        assert_eq!(device_id_from_label(Some("Alex's iPhone")), None);
        assert_eq!(device_id_from_label(Some("Room #1")), None);
    }

    #[test]
    fn client_snapshot_parsing() {
        let c = ClientSnapshot::parse(&json!({"client_id": "client:1", "connection_state": "connected",
            "info": {"kind": "app", "platform": "ios", "label": "iPhone #abcd1234"},
            "principal": {"kind": "tailscale", "node": "alexs-iphone"}}))
        .unwrap();
        assert_eq!(c.label.as_deref(), Some("iPhone #abcd1234"));
        assert_eq!(c.connection_state.as_deref(), Some("connected"));
        assert_eq!(c.pid, None);
        let mac = |principal: Value| ClientSnapshot::parse(&json!({"client_id": "client:2", "info": {"kind": "app", "platform": "macos"}, "principal": principal})).unwrap().pid;
        assert_eq!(mac(json!({"kind": "peer", "transport": "unix", "uid": 501, "gid": 20, "pid": 16013})), Some(16013));
        assert_eq!(mac(json!({"kind": "peer", "uid": 501})), None, "a peer without a pid");
        assert_eq!(mac(json!({"kind": "tailscale", "pid": 7})), None, "only a peer's pid is a process here");
        assert_eq!(mac(json!({"kind": "peer", "pid": -1})), None);
        assert_eq!(mac(json!({"kind": "peer", "pid": "7"})), None);
    }

    #[test]
    fn only_a_live_claim_is_open() {
        let at = |s: f64| Moment { wall: 1000.0 + s, mono: Some(s) };
        let c = [app("c1", "x #a1b2c3d4", "connected", "ios")];
        let mut claims = HashMap::new();
        // Connected alone is not open.
        assert!(!is_app_claimed(&dev(), &[app("c1", "iPhone #A1B2C3D4", "connected", "ios")], &claims, at(0.0)));
        assert!(!is_app_claimed(&dev(), &c, &claims, at(0.0)));
        claims.insert("c1".to_string(), at(0.0));
        assert!(is_app_claimed(&dev(), &c, &claims, at(CLAIM_LIFE - 1.0)));
        assert!(!is_app_claimed(&dev(), &c, &claims, at(CLAIM_LIFE)), "a claim lasts 3 minutes");
        claims.insert("c1".to_string(), at(CLAIM_LIFE));
        assert!(is_app_claimed(&dev(), &c, &claims, at(CLAIM_LIFE + 60.0)), "renewed");
        assert!(!is_app_claimed(&dev(), &[app("c1", "x #a1b2c3d4", "lost", "ios")], &claims, at(CLAIM_LIFE + 60.0)));
        assert!(!is_app_claimed(&dev(), &[app("c1", "x #ffff0000", "connected", "ios")], &claims, at(CLAIM_LIFE + 60.0)));
        assert!(!is_app_claimed(&dev(), &[app("c1", "x #a1b2c3d4", "connected", "macos")], &claims, at(CLAIM_LIFE + 60.0)));
        // Matched by the id at the end of the label, in any case.
        assert!(is_app_claimed(&dev(), &[app("c1", "x #A1B2C3D4", "connected", "ios")], &claims, at(CLAIM_LIFE + 60.0)));
        assert!(!is_app_claimed(&dev(), &[app("c1", "iPhone", "connected", "ios")], &claims, at(CLAIM_LIFE + 60.0)));
        // A clock set back ends a claim rather than stretch it.
        assert!(!is_app_claimed(&dev(), &c, &claims, Moment { wall: 0.0, mono: Some(CLAIM_LIFE + 1.0) }));
    }

    fn temp_store(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("seen-{tag}-{}-{}", std::process::id(), crate::util::now()));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("devices.json")
    }

    fn on_disk(path: &Path) -> Vec<Value> {
        serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
    }

    #[test]
    fn device_store_round_trip() {
        let path = temp_store("round");
        let mut s = DeviceStore::open(path.clone());
        let first = s.register(phone("a1b2c3d4", 'a')).unwrap();
        // Same device id, new secret: replaces the old entry and keeps when it first registered.
        let mut again = phone("a1b2c3d4", 'b');
        again.registered_at = "later".into();
        s.register(again).unwrap();
        s.register(phone("ffff0000", 'c')).unwrap();
        let loaded = DeviceStore::open(path.clone()).devices;
        assert_eq!(loaded.len(), 2);
        assert_eq!(loaded[0].push_secret, secret('b'));
        assert_eq!(loaded[0].registered_at, first.registered_at);
        assert!(!s.remove("00000000").unwrap());
        assert!(!s.remove("A1B2C3D4").unwrap(), "ids are lowercase");
        assert!(s.remove("a1b2c3d4").unwrap());
        assert_eq!(on_disk(&path), [serde_json::to_value(&s.devices[0]).unwrap()]);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_devices_file_is_loaded_as_it_is_and_through_a_link() {
        use std::os::unix::fs::PermissionsExt;
        let path = temp_store("loose");
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        let file = serde_json::to_vec(&vec![dev()]).unwrap();
        std::fs::write(&path, &file).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(DeviceStore::open_dry_run(path.clone()).devices.len(), 1);
        assert_eq!(mode(&path), 0o644);
        // A link in its place, as from a dotfiles folder, is read through.
        let elsewhere = path.with_file_name("elsewhere.json");
        std::fs::rename(&path, &elsewhere).unwrap();
        std::os::unix::fs::symlink(&elsewhere, &path).unwrap();
        assert_eq!(DeviceStore::open_dry_run(path.clone()).devices.len(), 1);
        assert_eq!(mode(&elsewhere), 0o644);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn the_file_has_the_new_shape_and_only_its_owner_reads_it() {
        use std::os::unix::fs::PermissionsExt;
        let path = temp_store("shape");
        let mut d = dev();
        d.device_name = Some("Alex's iPhone".into());
        DeviceStore::open(path.clone()).register(d).unwrap();
        let file = on_disk(&path);
        let keys: Vec<&str> = file[0].as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(keys, ["device_id", "device_name", "environment", "gateway", "owner", "paused", "placed", "push_secret", "push_version", "registered_at", "updated_at"]);
        assert_eq!(file[0]["paused"], false);
        assert_eq!(file[0]["owner"], OWNER);
        assert_eq!(file[0]["gateway"], GATEWAY);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(!path.with_extension("json.tmp").exists());
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn what_a_phone_said_of_words_outlives_its_registration() {
        let path = temp_store("private");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        s.set_private("a1b2c3d4", OWNER, true).unwrap();
        // The gateway refused its secret, or it was unregistered, and Beacon started again.
        for way in 0..5 {
            match way {
                0 => assert!(s.drop_secret("a1b2c3d4", &secret('a'))),
                1 => assert!(s.remove("a1b2c3d4").unwrap()),
                2 => assert_eq!(s.keep_gateways(|_| false), 1),
                // `forget`, with a Beacon that runs and with one that starts after it.
                _ => assert!(forget(&path, "a1b2c3d4").unwrap()),
            }
            if way == 3 {
                assert!(s.sync());
            } else {
                s = DeviceStore::open(path.clone());
            }
            assert!(s.get("a1b2c3d4").is_none());
            assert!(s.is_private("a1b2c3d4", OWNER) && !s.is_private("ffff0000", OWNER));
            assert!(!s.is_private("a1b2c3d4", "tailscale:777"), "someone else's phone now");
            s.register(phone("a1b2c3d4", 'c')).unwrap();
        }
        s.set_private("a1b2c3d4", OWNER, false).unwrap();
        assert!(!DeviceStore::open(path.clone()).is_private("a1b2c3d4", OWNER));
        // A full list lets go of a phone that is not registered.
        s.set_private("a1b2c3d4", OWNER, true).unwrap();
        (0..PRIVATE_LIMIT).for_each(|n| s.set_private(&format!("{n:08x}"), OWNER, true).unwrap());
        assert_eq!(s.wishes.phones.len(), PRIVATE_LIMIT);
        assert!(s.is_private("a1b2c3d4", OWNER) && !s.is_private("00000000", OWNER) && s.is_private("00000001", OWNER));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_phone_gets_no_words_while_its_wish_cannot_be_read_or_saved() {
        let path = temp_store("private-lost");
        let file = path.with_file_name(PRIVATE_FILE);
        std::fs::write(&file, "[{").unwrap();
        let mut s = DeviceStore::open(path.clone());
        assert!(s.is_private("a1b2c3d4", OWNER));
        // One phone says it, and the others stay in doubt after a restart too.
        s.set_private("a1b2c3d4", OWNER, false).unwrap();
        let mut s = DeviceStore::open(path.clone());
        assert!(!s.is_private("a1b2c3d4", OWNER) && s.is_private("ffff0000", OWNER));
        // A folder in the way of the file: neither wish can be saved.
        std::fs::remove_file(&file).unwrap();
        std::fs::create_dir_all(file.join("in the way")).unwrap();
        assert!(s.set_private("a1b2c3d4", OWNER, true).is_err() && s.is_private("a1b2c3d4", OWNER));
        assert!(s.set_private("a1b2c3d4", OWNER, true).is_err(), "it is still not saved");
        assert!(s.set_private("a1b2c3d4", OWNER, false).is_err() && s.is_private("a1b2c3d4", OWNER));
        std::fs::remove_dir_all(&file).unwrap();
        s.set_private("a1b2c3d4", OWNER, true).unwrap();
        assert!(DeviceStore::open(path.clone()).is_private("a1b2c3d4", OWNER));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_refused_phone_is_gone_though_the_file_could_not_be_written() {
        let path = temp_store("refused-unsaved");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        let before = std::fs::read(&path).unwrap();
        // A folder in the way of the file: it can't be written or read.
        std::fs::remove_file(&path).unwrap();
        std::fs::create_dir_all(path.join("in the way")).unwrap();
        assert!(s.drop_secret("a1b2c3d4", &secret('a')));
        assert!(!s.owns_any(OWNER));
        // The file is there again with the phone in it: for a Beacon that runs and a new one.
        std::fs::remove_dir_all(&path).unwrap();
        std::fs::write(&path, before).unwrap();
        s.sync();
        assert!(!s.owns_any(OWNER));
        assert!(!DeviceStore::open(path.clone()).owns_any(OWNER));
        assert!(on_disk(&path).is_empty(), "and out of the file");
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_pause_is_stored_with_the_phone_and_survives_a_reload() {
        let path = temp_store("paused");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        s.register(phone("ffff0000", 'b')).unwrap();
        assert!(s.set_paused("a1b2c3d4", true).unwrap());
        assert!(!s.set_paused("00000000", true).unwrap(), "no such phone");
        assert_eq!(on_disk(&path)[0]["paused"], true);
        assert!(!path.with_extension("json.tmp").exists());
        // The next start reads it back, with the secret and everything else as it was.
        let mut again = DeviceStore::open(path.clone());
        let paused: Vec<bool> = again.devices.iter().map(|d| d.paused).collect();
        assert_eq!(paused, [true, false]);
        assert_eq!(serde_json::to_value(&again.devices).unwrap(), serde_json::to_value(&s.devices).unwrap());
        assert_eq!(again.get("a1b2c3d4").unwrap().push_secret, secret('a'));
        // Setting the value it already has writes nothing.
        let before = stamp(&path);
        assert!(again.set_paused("a1b2c3d4", true).unwrap());
        assert_eq!(stamp(&path), before);
        assert!(again.set_paused("a1b2c3d4", false).unwrap());
        assert!(DeviceStore::open(path.clone()).devices.iter().all(|d| !d.paused));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    fn grant() -> Option<Grant> {
        Some(Grant::new("k", vec!["answers".into()]))
    }

    #[test]
    fn what_a_phone_was_allowed_goes_with_its_registration() {
        let path = temp_store("grant");
        let mut s = DeviceStore::open(path.clone());
        let allowed = |s: &DeviceStore| {
            let of = |s: &DeviceStore| s.get("a1b2c3d4").is_some_and(|d| d.allows("answers"));
            assert_eq!(of(s), of(&DeviceStore::open(path.clone())), "it is on disk as it is here");
            of(s)
        };
        assert!(!s.allow("a1b2c3d4", grant()).unwrap(), "no such phone");
        type Way<'a> = &'a dyn Fn(&mut DeviceStore);
        let ends: [Way; 7] = [
            &|s| assert!(s.allow("a1b2c3d4", None).unwrap()),
            &|s| assert!(s.remove("a1b2c3d4").unwrap()),
            &|s| assert!(s.drop_secret("a1b2c3d4", &secret('a'))),
            &|s| assert_eq!(s.keep_gateways(|_| false), 1),
            &|s| assert!(forget(&path, "a1b2c3d4").unwrap() && s.sync()),
            &|s| drop(s.register(phone("a1b2c3d4", 'c')).unwrap()),
            &|s| drop(s.register(Device { owner: "tailscale:777".into(), ..phone("a1b2c3d4", 'b') }).unwrap()),
        ];
        for (n, end) in ends.iter().enumerate() {
            let own = if n < 3 { 'a' } else { 'b' };
            s.register(phone("a1b2c3d4", own)).unwrap();
            assert!(s.allow("a1b2c3d4", grant()).unwrap() && allowed(&s));
            // The app sends the same registration with each connection.
            s.register(phone("a1b2c3d4", own)).unwrap();
            s.set_paused("a1b2c3d4", true).unwrap();
            assert!(allowed(&s) && !s.get("a1b2c3d4").unwrap().allows("choices"), "{n}");
            end(&mut s);
            assert!(!allowed(&s), "{n}");
            s.register(phone("a1b2c3d4", 'd')).unwrap();
            assert!(!allowed(&s), "{n}: nor does it come back");
        }
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn what_a_phone_was_allowed_is_taken_back_once_that_is_on_disk() {
        let path = temp_store("grant-unsaved");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        s.register(phone("ffff0000", 'b')).unwrap();
        s.allow("a1b2c3d4", grant()).unwrap();
        // Nothing can be written while a folder has the name of the temporary file.
        let shut = path.with_extension("json.tmp");
        std::fs::create_dir_all(shut.join("in the way")).unwrap();
        for _ in 0..2 {
            assert!(s.allow("a1b2c3d4", None).is_err() && s.remove("a1b2c3d4").is_err());
            assert!(forget(&path, "a1b2c3d4").is_err());
            assert!(s.get("a1b2c3d4").unwrap().allows("answers"), "it is as the answers say");
        }
        std::fs::remove_dir_all(&shut).unwrap();
        s.allow("a1b2c3d4", None).unwrap();
        assert!(!DeviceStore::open(path.clone()).get("a1b2c3d4").unwrap().allows("answers"));
        // A file that can't be read has no phone in it, and so none that is allowed.
        s.allow("a1b2c3d4", grant()).unwrap();
        std::fs::write(&path, "[{").unwrap();
        let mut s = DeviceStore::open(path.clone());
        assert!(!s.allow("a1b2c3d4", None).unwrap());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        assert!(!DeviceStore::open(path.clone()).get("a1b2c3d4").unwrap().allows("answers"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn beacons_before_and_after_grants_read_each_others_file() {
        /// A registration as a Beacon before them has it.
        #[derive(Deserialize)]
        struct Before {
            device_id: String,
            push_secret: String,
        }
        let path = temp_store("grant-versions");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        assert!(on_disk(&path)[0].get("grant").is_none(), "one that was allowed nothing is as it was");
        s.allow("a1b2c3d4", grant()).unwrap();
        let read: Vec<Before> = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!((read[0].device_id.as_str(), &read[0].push_secret), ("a1b2c3d4", &secret('a')));
        assert_eq!(on_disk(&path)[0]["grant"], json!({"key": "k", "allows": ["answers"]}));
        // What that one writes has no such field.
        let mut entry = on_disk(&path)[0].clone();
        entry.as_object_mut().unwrap().remove("grant");
        std::fs::write(&path, json!([entry]).to_string()).unwrap();
        let s = DeviceStore::open(path.clone());
        assert!(s.devices.len() == 1 && !s.devices[0].allows("answers"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_file_without_the_paused_field_reads_as_not_paused() {
        let path = temp_store("nopause");
        let mut entry = serde_json::to_value(dev()).unwrap();
        entry.as_object_mut().unwrap().remove("paused");
        std::fs::write(&path, json!([entry]).to_string()).unwrap();
        let s = DeviceStore::open(path.clone());
        assert_eq!(s.devices, vec![Device { change: 1, ..dev_at(&entry) }]);
        assert!(!s.devices[0].paused);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    /// `dev()` with the times of a stored entry.
    fn dev_at(entry: &Value) -> Device {
        let mut d = dev();
        d.registered_at = entry["registered_at"].as_str().unwrap().into();
        d.updated_at = entry["updated_at"].as_str().unwrap().into();
        d
    }

    #[test]
    fn legacy_entries_are_dropped_on_load() {
        let path = temp_store("legacy");
        let mut bad_gateway = serde_json::to_value(phone("0000aaaa", 'x')).unwrap();
        bad_gateway["gateway"] = json!("http://push.example.com");
        let good = dev();
        // Written before registrations had an owner: nobody could be allowed to replace it.
        let mut no_owner = serde_json::to_value(phone("0000bbbb", 'y')).unwrap();
        no_owner.as_object_mut().unwrap().remove("owner");
        let mut bad_id = serde_json::to_value(phone("0000cccc", 'z')).unwrap();
        bad_id["device_id"] = json!("NOT-HEX1");
        let file = json!([legacy("ffa348c7"), serde_json::to_value(&good).unwrap(), bad_gateway, no_owner, bad_id, "junk"]);
        std::fs::write(&path, file.to_string()).unwrap();
        let mut s = DeviceStore::open(path.clone());
        assert_eq!(s.devices, vec![Device { change: 1, ..good }]);
        // The file is rewritten without them, and stays readable.
        let rewritten = on_disk(&path);
        assert_eq!(rewritten.len(), 1);
        assert!(rewritten[0].get("token").is_none());
        // A phone that was registered with the old helper is not new to this computer.
        assert!(!s.first_sight("ffa348c7"));
        assert!(!DeviceStore::open(path.clone()).first_sight("ffa348c7"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_dry_run_leaves_an_old_file_alone() {
        let path = temp_store("legacydry");
        let file = json!([legacy("ffa348c7")]).to_string();
        std::fs::write(&path, &file).unwrap();
        assert!(DeviceStore::open_dry_run(path.clone()).devices.is_empty());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), file);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn first_sight_once_per_device_id() {
        let path = temp_store("once");
        let mut s = DeviceStore::open(path.clone());
        assert!(s.first_sight("a1b2c3d4"));
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        // Again, and with a new secret.
        assert!(!s.first_sight("a1b2c3d4"));
        s.register(phone("a1b2c3d4", 'c')).unwrap();
        assert!(!s.first_sight("a1b2c3d4"));
        assert!(s.first_sight("ffff0000"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn ids_in_an_existing_devices_file_are_seen() {
        let path = temp_store("upgrade");
        std::fs::write(&path, serde_json::to_vec(&vec![phone("a1b2c3d4", 'a'), phone("ffff0000", 'c')]).unwrap()).unwrap();
        let mut s = DeviceStore::open(path.clone());
        assert!(!s.first_sight("a1b2c3d4"));
        assert!(!s.first_sight("ffff0000"));
        // Still seen once the phone is gone from devices.json, in this run and the next.
        assert!(s.remove("a1b2c3d4").unwrap());
        assert!(!s.first_sight("a1b2c3d4"));
        assert!(!DeviceStore::open(path.clone()).first_sight("a1b2c3d4"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn unregister_then_register_is_not_new() {
        let path = temp_store("unregister");
        let mut s = DeviceStore::open(path.clone());
        assert!(s.first_sight("a1b2c3d4"));
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        assert!(s.remove("a1b2c3d4").unwrap());
        assert!(!s.first_sight("a1b2c3d4"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn seen_devices_survive_a_reload() {
        let path = temp_store("reload");
        let mut s = DeviceStore::open(path.clone());
        assert!(s.first_sight("a1b2c3d4"));
        // Never registered and nothing in devices.json: only seen_devices.json remembers it.
        let mut again = DeviceStore::open(path.clone());
        assert!(again.devices.is_empty());
        assert!(!again.first_sight("a1b2c3d4"));
        assert!(again.first_sight("ffff0000"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_dry_run_does_not_use_up_first_sight() {
        let path = temp_store("dry");
        std::fs::write(&path, serde_json::to_vec(&vec![phone("0000aaaa", 'e')]).unwrap()).unwrap();
        let mut dry = DeviceStore::open_dry_run(path.clone());
        assert!(dry.first_sight("a1b2c3d4"));
        dry.register(phone("a1b2c3d4", 'a')).unwrap();
        // Once per device in the run, and nothing on disk.
        assert!(!dry.first_sight("a1b2c3d4"));
        assert!(!dry.first_sight("0000aaaa"));
        assert!(!path.with_file_name(SEEN_FILE).exists());
        assert!(dry.remove("a1b2c3d4").unwrap());
        assert!(DeviceStore::open(path.clone()).first_sight("a1b2c3d4"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    fn seen_file(path: &Path) -> Vec<String> {
        serde_json::from_slice(&std::fs::read(path.with_file_name(SEEN_FILE)).unwrap()).unwrap()
    }

    #[test]
    fn seen_order_survives_a_reload() {
        let path = temp_store("order");
        let mut s = DeviceStore::open(path.clone());
        for id in ["ffff0000", "A1B2C3D4", "0000aaaa", "not an id"] {
            s.first_sight(id);
        }
        assert_eq!(seen_file(&path), ["ffff0000", "a1b2c3d4", "0000aaaa"]);
        let mut again = DeviceStore::open(path.clone());
        assert!(again.first_sight("77770000"));
        assert_eq!(seen_file(&path), ["ffff0000", "a1b2c3d4", "0000aaaa", "77770000"]);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_full_seen_file_drops_its_oldest_id_but_not_a_registered_one() {
        use crate::notice::SEEN_LIMIT;
        let path = temp_store("cap");
        let ids: Vec<String> = (0..SEEN_LIMIT).map(|n| format!("{n:08x}")).collect();
        std::fs::write(path.with_file_name(SEEN_FILE), serde_json::to_vec(&ids).unwrap()).unwrap();
        let mut s = DeviceStore::open(path.clone());
        // The oldest id is a registered phone: the next oldest goes instead.
        s.register(phone(&ids[0], 'a')).unwrap();
        assert!(s.first_sight("ffff0000"));
        let on_disk = seen_file(&path);
        assert_eq!(on_disk.len(), SEEN_LIMIT);
        assert_eq!(on_disk[..2], [ids[0].clone(), ids[2].clone()]);
        assert_eq!(on_disk[SEEN_LIMIT - 1], "ffff0000");
        // In the next run too: the registered phone is not new, the dropped id is.
        let mut again = DeviceStore::open(path.clone());
        assert!(!again.first_sight(&ids[0]));
        assert!(again.first_sight(&ids[1]));
        assert_eq!(seen_file(&path).len(), SEEN_LIMIT);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn unreadable_seen_file_falls_back_to_devices() {
        let path = temp_store("corrupt");
        std::fs::write(&path, serde_json::to_vec(&vec![phone("a1b2c3d4", 'a')]).unwrap()).unwrap();
        std::fs::write(path.with_file_name(SEEN_FILE), "not json").unwrap();
        let mut s = DeviceStore::open(path.clone());
        assert!(!s.first_sight("a1b2c3d4"));
        assert!(s.first_sight("ffff0000"));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_stored_gateway_must_be_an_address_the_helper_can_send_to() {
        for good in ["https://push.example.workers.dev", "http://127.0.0.1:8787", "http://localhost:8787"] {
            assert!(gateway_usable(good), "{good}");
        }
        for bad in ["", "push.example.com", "http://push.example.com", "http://127.0.0.1.example.com", "ftp://127.0.0.1", "https://user:pw@push.example.com", "file:///etc/passwd"] {
            assert!(!gateway_usable(bad), "{bad}");
        }
    }

    #[test]
    fn a_gateway_that_left_the_allowlist_takes_its_registrations_with_it() {
        let path = temp_store("allow");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        s.register(Device::new("ffff0000", "https://old.example.com", &secret('b'), "sandbox", OWNER)).unwrap();
        assert_eq!(s.keep_gateways(|g| g == GATEWAY), 1);
        assert_eq!(s.keep_gateways(|g| g == GATEWAY), 0);
        let left: Vec<String> = DeviceStore::open(path.clone()).devices.into_iter().map(|d| d.device_id).collect();
        assert_eq!(left, ["a1b2c3d4"]);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_second_401_counts_only_a_minute_after_the_first() {
        let mut s = Strikes::default();
        let (a, b) = (secret_hash(&secret('a')), secret_hash(&secret('b')));
        assert!(!s.refused(&a, 1000.0), "the first is a warning");
        assert!(!s.refused(&a, 1001.0), "a burst is still the first");
        assert!(!s.refused(&a, 1059.9));
        // Another secret has its own count.
        assert!(!s.refused(&b, 1060.0));
        assert!(s.refused(&a, 1060.0), "a minute later: gone");
        // After that, or after a push the gateway took, the count starts over.
        assert!(!s.refused(&a, 2000.0));
        s.clear(&a);
        assert!(!s.refused(&a, 2100.0));
        assert!(s.refused(&b, 1120.0));
    }

    #[cfg(unix)]
    #[test]
    fn a_refused_secret_is_remembered_by_hash_only() {
        let path = temp_store("dropped");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        s.register(phone("ffff0000", 'b')).unwrap();
        assert!(!s.is_dropped(&secret('a')));
        assert!(s.drop_secret("a1b2c3d4", &secret('a')));
        assert!(s.is_dropped(&secret('a')) && !s.is_dropped(&secret('b')));
        assert!(s.get("a1b2c3d4").is_none() && s.get("ffff0000").is_some());
        // The phone registered a new secret meanwhile: the old one is remembered, the new
        // registration stays.
        assert!(!s.drop_secret("ffff0000", &secret('z')));
        assert!(s.is_dropped(&secret('z')) && s.get("ffff0000").is_some());

        // On disk: hashes, never a secret, readable by the owner only. It survives a restart.
        use std::os::unix::fs::PermissionsExt;
        let file = path.with_file_name(DROPPED_FILE);
        let text = std::fs::read_to_string(&file).unwrap();
        let hashes: Vec<String> = serde_json::from_str(&text).unwrap();
        assert_eq!(hashes, [secret_hash(&secret('a')), secret_hash(&secret('z'))]);
        assert!(!text.contains(&secret('a')[..12]));
        assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
        let again = DeviceStore::open(path.clone());
        assert!(again.is_dropped(&secret('a')) && again.is_dropped(&secret('z')) && !again.is_dropped(&secret('b')));
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn the_dropped_list_is_bounded() {
        let path = temp_store("droppedcap");
        let mut s = DeviceStore::open(path.clone());
        let nth = |n: usize| format!("{n:043}");
        for n in 0..DROPPED_LIMIT + 3 {
            s.drop_secret("a1b2c3d4", &nth(n));
        }
        let hashes: Vec<String> = serde_json::from_slice(&std::fs::read(path.with_file_name(DROPPED_FILE)).unwrap()).unwrap();
        assert_eq!(hashes.len(), DROPPED_LIMIT);
        // The oldest three went; the newest is last.
        assert!(!s.is_dropped(&nth(2)) && s.is_dropped(&nth(3)));
        assert_eq!(hashes[DROPPED_LIMIT - 1], secret_hash(&nth(DROPPED_LIMIT + 2)));
        // Anything in the file that is not a hash is ignored when it is read.
        std::fs::write(path.with_file_name(DROPPED_FILE), json!([secret('q'), hashes[0], 7]).to_string()).unwrap();
        assert!(!DeviceStore::open(path.clone()).is_dropped(&nth(3)), "a file with a wrong entry type is not trusted");
        std::fs::write(path.with_file_name(DROPPED_FILE), json!([secret('q'), hashes[0]]).to_string()).unwrap();
        let again = DeviceStore::open(path.clone());
        assert!(again.is_dropped(&nth(3)) && again.dropped.len() == 1);
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_phone_forgotten_from_the_command_line_is_gone_from_the_running_helper() {
        let path = temp_store("forget");
        let mut running = DeviceStore::open(path.clone());
        running.register(phone("a1b2c3d4", 'a')).unwrap();
        running.register(phone("ffff0000", 'b')).unwrap();
        // `rex-duo-helper forget` is another process with its own view of the file.
        assert_eq!(forget(&path, "a1b2c3d4"), Ok(true));
        assert_eq!(forget(&path, "a1b2c3d4"), Ok(false));
        assert!(forget(&path, "A1B2C3D4").is_err() && forget(&path, "nope").is_err());
        assert_eq!(running.devices.len(), 2, "not yet read again");
        running.sync();
        assert!(running.get("a1b2c3d4").is_none() && running.get("ffff0000").is_some());
        // The helper's next write keeps it gone.
        running.register(phone("0000aaaa", 'c')).unwrap();
        let left: Vec<String> = DeviceStore::open(path.clone()).devices.into_iter().map(|d| d.device_id).collect();
        assert_eq!(left, ["ffff0000", "0000aaaa"]);
        // Nothing changed on disk: nothing is read again.
        running.devices.clear();
        running.sync();
        assert!(running.devices.is_empty());
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    /// Two processes change the file, each with a view of it from before the other's change.
    #[test]
    fn a_change_keeps_what_another_process_changed() {
        let path = temp_store("two-writers");
        let mut running = DeviceStore::open(path.clone());
        let ways: [&dyn Fn(&mut DeviceStore); 6] = [
            &|s| drop(s.register(phone("ffff0000", 'b')).unwrap()),
            &|s| assert!(s.set_paused("ffff0000", true).unwrap()),
            &|s| assert!(s.allow("ffff0000", grant()).unwrap()),
            &|s| assert!(s.remove("ffff0000").unwrap()),
            &|s| assert!(s.drop_secret("ffff0000", &secret('b'))),
            &|s| assert_eq!(s.keep_gateways(|g| g == GATEWAY), 1),
        ];
        for (n, change) in ways.iter().enumerate() {
            running.register(phone("a1b2c3d4", 'a')).unwrap();
            running.register(Device { gateway: if n == 5 { "https://old.example.com" } else { GATEWAY }.into(), ..phone("ffff0000", if n > 4 { 'c' } else { 'b' }) }).unwrap();
            running.allow("a1b2c3d4", grant()).unwrap();
            running.sync();
            assert!(forget(&path, "a1b2c3d4").unwrap());
            change(&mut running);
            assert!(running.get("a1b2c3d4").is_none(), "{n}");
            assert!(on_disk(&path).iter().all(|d| d["device_id"] != "a1b2c3d4"), "{n}");
            assert!(running.sync() && !running.sync(), "{n}: its shares end too");
        }
        // It was forgotten itself: it is not allowed anything.
        running.register(phone("a1b2c3d4", 'a')).unwrap();
        assert!(forget(&path, "a1b2c3d4").unwrap());
        assert!(!running.allow("a1b2c3d4", grant()).unwrap());
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_change_waits_for_another_process_but_not_for_ever() {
        let path = temp_store("lock");
        let mut s = DeviceStore::open(path.clone());
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        let held = lock(&path).unwrap();
        let forgets = std::thread::spawn({
            let path = path.clone();
            move || forget(&path, "a1b2c3d4")
        });
        std::thread::sleep(Duration::from_millis(200));
        assert!(!forgets.is_finished() && on_disk(&path).len() == 1);
        drop(held);
        assert_eq!(forgets.join().unwrap(), Ok(true));
        // One that hangs with the lock.
        let held = lock(&path).unwrap();
        assert!(s.register(phone("ffff0000", 'b')).is_err() && forget(&path, "ffff0000").is_err());
        drop(held);
        s.register(phone("ffff0000", 'b')).unwrap();
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_lock_file_that_was_left_behind_holds_up_nobody() {
        let path = temp_store("lock-left");
        let left = path.with_file_name(LOCK_FILE);
        let works = |what: &str| {
            // An entry that can't be used has the start write the file.
            std::fs::write(&path, json!([legacy("ffa348c7")]).to_string()).unwrap();
            let mut s = DeviceStore::open(path.clone());
            assert!(on_disk(&path).is_empty(), "{what}");
            s.register(phone("a1b2c3d4", 'a')).unwrap();
            assert_eq!(forget(&path, "a1b2c3d4"), Ok(true), "{what}");
        };
        std::fs::write(&left, "what a crash left").unwrap();
        works("a file");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&left, std::fs::Permissions::from_mode(0o400)).unwrap();
            works("one that can't be opened");
        }
        // The whole folder went while Beacon ran.
        let mut s = DeviceStore::open(path.clone());
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
        assert_eq!(forget(&path, "a1b2c3d4"), Ok(false));
        assert!(!path.parent().unwrap().exists(), "forget makes none");
        s.register(phone("a1b2c3d4", 'a')).unwrap();
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_registration_that_is_read_again_has_a_number_it_never_had() {
        let path = temp_store("numbers");
        DeviceStore::open(path.clone()).register(phone("a1b2c3d4", 'a')).unwrap();
        let mut s = DeviceStore::open(path.clone());
        let mut had = vec![s.get("a1b2c3d4").unwrap().change];
        let mut is_new = |s: &DeviceStore, what: &str| {
            let now = s.get("a1b2c3d4").unwrap().change;
            assert!(had.iter().all(|n| *n < now), "{what}: {now} after {had:?}");
            had.push(now);
        };
        s.allow("a1b2c3d4", None).unwrap();
        is_new(&s, "taken back");
        s.register(phone("ffff0000", 'b')).unwrap();
        assert!(forget(&path, "ffff0000").unwrap() && s.sync());
        is_new(&s, "another phone was forgotten");
        let shut = path.with_extension("json.tmp");
        std::fs::create_dir_all(shut.join("in the way")).unwrap();
        assert!(s.register(phone("ffff0000", 'b')).is_err());
        is_new(&s, "another phone could not be saved");
        std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn secret_and_id_validation() {
        assert!(Device::is_valid_secret(&secret('a')));
        assert!(Device::is_valid_secret("abcDEF012-_abcDEF012-_"));
        assert!(!Device::is_valid_secret("short"));
        assert!(!Device::is_valid_secret(&format!("{} x", secret('a'))));
        assert!(!Device::is_valid_secret(&format!("{}\r\nX: y", secret('a'))));
        assert!(!Device::is_valid_secret(&"a".repeat(129)));
        assert!(is_device_id("a1b2c3d4"));
        for bad in ["a1-b2", "A1B2C3D4", "a1b2c3d", "a1b2c3d4e", "a1b2c3dg", ""] {
            assert!(!is_device_id(bad), "{bad}");
        }
    }

    #[test]
    fn debug_output_leaves_the_secret_out() {
        let text = format!("{:?}", dev());
        assert!(text.contains("a1b2c3d4") && text.contains("paused: false") && !text.contains(&secret('s')), "{text}");
    }
}
