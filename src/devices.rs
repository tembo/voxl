//! Paired devices: each has its own key, so one can be removed without changing voxl's
//! password. `voxl devices` lists them and `voxl devices remove` removes one.
//!
//! They're kept in `voxl-devices.json` in voxl's config directory (`tls::tls_dir`), which
//! holds only the SHA-256 of each key. Several voxl processes share the file: a change is
//! made under a lock, from what the file says then, and replaces the file in one step, so
//! no process can undo another's change and a reader sees the old file or the new one. A
//! file voxl can't make sense of counts as an error, never as "no devices": it lets no
//! device in and nothing overwrites it.

use crate::tls::{sha256, write_private};
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Starts every device key; 64 lowercase hex digits (256 random bits) follow.
const KEY_PREFIX: &str = "voxl_";
const VERSION: u32 = 1;
const MAX_NAME: usize = 64;
const MAX_FILE: u64 = 1 << 20;
/// How stale a device's last-used time may get before it's written again.
const LAST_USED_EVERY: u64 = 300;
const LOCK_TIMEOUT: Duration = Duration::from_secs(5);

/// The SHA-256 of a device key.
pub type KeyHash = [u8; 32];

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Device {
    /// 8 lowercase hex digits, unique in the file.
    pub id: String,
    pub name: String,
    sha256: String,
    /// Unix times, in seconds.
    pub created: u64,
    pub last_used: Option<u64>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Contents {
    version: u32,
    devices: Vec<Device>,
}

/// The hash to look a presented key up by, or `None` if it isn't shaped like one.
pub fn key_hash(key: &str) -> Option<KeyHash> {
    let digits = key.strip_prefix(KEY_PREFIX)?;
    is_hex(digits, 64).then(|| sha256(key.as_bytes()))
}

/// A new device key.
pub fn new_key() -> Result<String, String> {
    Ok(KEY_PREFIX.to_string() + &hex(&random::<32>()?))
}

fn is_hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// The device whose key has this hash. Looks at every device and every byte, so the time
/// it takes says nothing about how close a guess was.
pub fn find<'a>(devices: &'a [Device], hash: &KeyHash) -> Option<&'a Device> {
    let want = hex(hash);
    let mut found = None;
    for d in devices {
        if crate::login::same(&d.sha256, &want) {
            found = Some(d);
        }
    }
    found
}

pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

impl Device {
    /// Whether the last-used time is old enough to write again.
    pub fn stale(&self, now: u64) -> bool {
        self.last_used
            .is_none_or(|t| now >= t.saturating_add(LAST_USED_EVERY))
    }
}

/// A name another machine gave, fit to store and print: one line without control
/// characters (which start terminal escape sequences) or invisible ones that reorder or
/// hide text, and at most `MAX_NAME` characters.
pub fn clean_name(name: &str) -> String {
    let invisible = |c: char| {
        matches!(c,
            '\u{ad}' | '\u{34f}' | '\u{61c}' | '\u{115f}' | '\u{1160}' | '\u{17b4}'
            | '\u{17b5}' | '\u{180b}'..='\u{180f}' | '\u{200b}'..='\u{200f}'
            | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{3164}'
            | '\u{fe00}'..='\u{fe0f}' | '\u{feff}' | '\u{ffa0}'
            | '\u{fff0}'..='\u{fffb}' | '\u{e0000}'..='\u{e0fff}')
    };
    let visible: String = name
        .chars()
        .filter(|&c| c.is_whitespace() || !(c.is_control() || invisible(c)))
        .collect();
    let line = visible.split_whitespace().collect::<Vec<_>>().join(" ");
    let short: String = line.chars().take(MAX_NAME).collect();
    match short.trim_end() {
        "" => "Unnamed device".into(),
        s => s.into(),
    }
}

/// The devices file in one config directory.
#[derive(Clone)]
pub struct Store {
    dir: PathBuf,
    #[cfg(test)]
    hook: Option<tests::Hook>,
}

/// Why the devices couldn't be read or changed.
#[derive(Debug)]
pub enum Error {
    /// Other processes kept the lock for too long. Nothing was changed.
    Locked(PathBuf),
    Other(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Locked(path) => write!(f, "{} stays locked", path.display()),
            Error::Other(why) => f.write_str(why),
        }
    }
}

impl From<String> for Error {
    fn from(why: String) -> Self {
        Error::Other(why)
    }
}

impl From<Error> for String {
    fn from(e: Error) -> Self {
        e.to_string()
    }
}

/// Held while changing the file; released when dropped, or by the system if voxl dies.
struct Lock {
    #[cfg(unix)]
    _file: nix::fcntl::Flock<File>,
    #[cfg(windows)]
    _file: File,
}

impl Store {
    /// The store in voxl's config directory.
    pub fn open() -> Result<Self, String> {
        let dir = crate::tls::tls_dir();
        // A relative one would mean another file in every working directory.
        if !dir.is_absolute() {
            return Err(format!(
                "voxl's config directory ({}) isn't an absolute path",
                dir.display()
            ));
        }
        Ok(Store {
            dir,
            #[cfg(test)]
            hook: None,
        })
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    fn path(&self) -> PathBuf {
        self.dir.join("voxl-devices.json")
    }

    fn lock_path(&self) -> PathBuf {
        self.dir.join("voxl-devices.lock")
    }

    /// The paired devices; none if there's no file.
    pub fn load(&self) -> Result<Vec<Device>, Error> {
        let lock = self.lock_path();
        let end = Instant::now() + LOCK_TIMEOUT;
        loop {
            let devices = self.load_locked()?;
            // Windows can show no file for a moment while it's replaced, which mustn't pass
            // for no devices: there, that only counts if nobody is changing the file.
            if cfg!(not(windows)) || !devices.is_empty() {
                return Ok(devices);
            }
            let known = lock.try_exists();
            if !known.map_err(|e| format!("{}: {e}", lock.display()))? {
                return Ok(devices);
            }
            match self.try_lock()? {
                Some(_lock) => return Ok(self.load_locked()?),
                None if Instant::now() < end => std::thread::sleep(Duration::from_millis(5)),
                None => return Err(Error::Locked(lock)),
            }
        }
    }

    /// [`Self::load`], for when this process holds the lock.
    fn load_locked(&self) -> Result<Vec<Device>, String> {
        let path = self.path();
        self.read(&path).map_err(|e| {
            format!(
                "can't use the paired devices in {}: {e}. No device key works until that's \
                 fixed; deleting the file removes every paired device",
                path.display()
            )
        })
    }

    fn read(&self, path: &Path) -> Result<Vec<Device>, String> {
        let file = match retry_shared(|| open_read(path)) {
            Ok(f) => f,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e.to_string()),
        };
        check_owner(&self.dir, &file)?;
        let mut text = Vec::new();
        file.take(MAX_FILE + 1)
            .read_to_end(&mut text)
            .map_err(|e| e.to_string())?;
        if text.len() as u64 > MAX_FILE {
            return Err("it's too big".into());
        }
        // Only where it went wrong: serde's message can quote the file.
        let contents: Contents = serde_json::from_slice(&text)
            .map_err(|e| format!("it's damaged at line {}, column {}", e.line(), e.column()))?;
        if contents.version != VERSION {
            return Err(format!(
                "it has version {}, not {VERSION}",
                contents.version
            ));
        }
        let devices = contents.devices;
        for (i, d) in devices.iter().enumerate() {
            let twice = devices[..i]
                .iter()
                .any(|o| o.id == d.id || o.sha256 == d.sha256);
            if twice || !is_hex(&d.id, 8) || !is_hex(&d.sha256, 64) {
                return Err(format!("its device number {} is damaged", i + 1));
            }
        }
        Ok(devices)
    }

    /// Applies `change` to the devices as they are now, and stores the result if it
    /// returns `Some`. An error, from the file or from `change`, leaves the file alone.
    fn update<T>(
        &self,
        lock: Lock,
        change: impl FnOnce(&mut Vec<Device>) -> Result<Option<T>, String>,
    ) -> Result<Option<T>, String> {
        self.update_if(lock, change, || true)
    }

    /// Like [`Self::update`], but once everything is ready asks `commit` whether to go
    /// through with it. Up to then nothing has changed, whatever goes wrong; an error after
    /// `commit` said yes can also mean that it has.
    fn update_if<T>(
        &self,
        _lock: Lock,
        change: impl FnOnce(&mut Vec<Device>) -> Result<Option<T>, String>,
        commit: impl FnOnce() -> bool,
    ) -> Result<Option<T>, String> {
        let mut devices = self.load_locked()?;
        let Some(result) = change(&mut devices)? else {
            return Ok(None);
        };
        let contents = Contents {
            version: VERSION,
            devices,
        };
        let text = serde_json::to_vec_pretty(&contents).map_err(|e| e.to_string())?;
        let replaced = self
            .replace(&text, commit)
            .map_err(|e| format!("writing {}: {e}", self.path().display()))?;
        Ok(replaced.then_some(result))
    }

    /// Replaces the file. Only under the lock, which also makes the temporary file's name
    /// safe to reuse. Returns whether `commit` agreed.
    fn replace(&self, text: &[u8], commit: impl FnOnce() -> bool) -> std::io::Result<bool> {
        let tmp = self.dir.join("voxl-devices.tmp");
        match std::fs::remove_file(&tmp) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(e),
            _ => {}
        }
        #[cfg(test)]
        self.reach(tests::Step::Writing)?;
        write_private(&tmp, text)?;
        if !commit() {
            let _ = std::fs::remove_file(&tmp);
            return Ok(false);
        }
        #[cfg(test)]
        self.reach(tests::Step::Replacing)?;
        // tests/pair.py has no slow disk. Not in release builds.
        #[cfg(debug_assertions)]
        if let Some(ms) = std::env::var("VOXL_TEST_REPLACE_MS")
            .ok()
            .and_then(|ms| ms.parse().ok())
        {
            std::thread::sleep(Duration::from_millis(ms));
        }
        retry_shared(|| std::fs::rename(&tmp, self.path()))?;
        #[cfg(test)]
        self.reach(tests::Step::Syncing)?;
        // The new name has to last too, or a power cut could bring a removed device back.
        #[cfg(unix)]
        File::open(&self.dir)?.sync_all()?;
        Ok(true)
    }

    /// The lock, or `None` while another process has it.
    fn try_lock(&self) -> Result<Option<Lock>, String> {
        let path = self.lock_path();
        try_lock(&path).map_err(|e| format!("locking {}: {e}", path.display()))
    }

    /// The lock, waiting for it if need be.
    fn lock(&self) -> Result<Lock, Error> {
        let end = Instant::now() + LOCK_TIMEOUT;
        loop {
            match self.try_lock()? {
                Some(lock) => return Ok(lock),
                None if Instant::now() < end => std::thread::sleep(Duration::from_millis(10)),
                None => return Err(Error::Locked(self.lock_path())),
            }
        }
    }

    /// Removes the device with this ID, else the only one with this name.
    pub fn remove(&self, which: &str) -> Result<Device, Error> {
        // Without devices there may be no directory to lock in.
        if self.load()?.is_empty() {
            return Err("there are no paired devices".to_string().into());
        }
        let removed = self.update(self.lock()?, |devices| {
            let i = pick(devices, which)?;
            Ok(Some(devices.remove(i)))
        })?;
        Ok(removed.expect("pick found one"))
    }

    /// Notes that these devices were used, in one write, except where that's been noted
    /// lately or the device is gone. That can wait and a removal can't, so this never waits
    /// for the lock: it returns false, having done nothing, if another process has it.
    pub fn touch(&self, ids: &[&str]) -> Result<bool, String> {
        let Some(lock) = self.try_lock()? else {
            return Ok(false);
        };
        let now = now();
        self.update(lock, |devices| {
            let mut noted = None;
            for d in devices.iter_mut() {
                if d.stale(now) && ids.contains(&d.id.as_str()) {
                    d.last_used = Some(now);
                    noted = Some(());
                }
            }
            Ok(noted)
        })?;
        Ok(true)
    }

    /// Adds a device with this key ([`new_key`]), which isn't kept anywhere. Returns `None`
    /// without adding it if `commit` says no; see [`Self::update_if`].
    pub fn add(
        &self,
        name: &str,
        key: &str,
        commit: impl FnOnce() -> bool,
    ) -> Result<Option<Device>, Error> {
        const MAX_DEVICES: usize = 256;
        make_private_dir(&self.dir).map_err(|e| format!("{}: {e}", self.dir.display()))?;
        let hash = key_hash(key).ok_or("that isn't a device key".to_string())?;
        let add = |devices: &mut Vec<Device>| {
            if devices.len() >= MAX_DEVICES {
                return Err("too many paired devices".into());
            }
            let id = loop {
                let id = hex(&random::<4>()?);
                if devices.iter().all(|d| d.id != id) {
                    break id;
                }
            };
            let device = Device {
                id,
                name: clean_name(name),
                sha256: hex(&hash),
                created: now(),
                last_used: None,
            };
            devices.push(device.clone());
            Ok(Some(device))
        };
        Ok(self.update_if(self.lock()?, add, commit)?)
    }
}

/// Which device `which` means. An ID always wins, so a device can't shield itself or put
/// another at risk by taking an ID as its name.
fn pick(devices: &[Device], which: &str) -> Result<usize, String> {
    if let Some(i) = devices.iter().position(|d| d.id == which) {
        return Ok(i);
    }
    let name = clean_name(which);
    let named: Vec<usize> = (0..devices.len())
        .filter(|&i| clean_name(&devices[i].name) == name)
        .collect();
    match named[..] {
        [i] => Ok(i),
        [] => Err(format!("no paired device has the name or ID {name:?}")),
        _ => {
            let same: Vec<Device> = named.iter().map(|&i| devices[i].clone()).collect();
            Err(format!(
                "{} devices are named {name:?}; give the ID of the one to remove:\n{}",
                same.len(),
                table(&same).trim_end()
            ))
        }
    }
}

pub(crate) fn random<const N: usize>() -> Result<[u8; N], String> {
    let mut bytes = [0u8; N];
    getrandom::fill(&mut bytes).map_err(|e| format!("random: {e}"))?;
    Ok(bytes)
}

fn open_read(path: &Path) -> std::io::Result<File> {
    let mut options = File::options();
    options.read(true);
    // Not through a symlink, and without waiting for a FIFO's writer.
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(
        &mut options,
        libc::O_NOFOLLOW | libc::O_NONBLOCK,
    );
    options.open(path)
}

/// Refuses a file that another user could have written, or can read.
#[cfg(unix)]
fn check_owner(dir: &Path, file: &File) -> Result<(), String> {
    use std::os::unix::fs::MetadataExt;
    let me = nix::unistd::geteuid().as_raw();
    let f = file.metadata().map_err(|e| e.to_string())?;
    if !f.is_file() {
        return Err("it isn't a file".into());
    }
    if f.uid() != me {
        return Err("it belongs to another user".into());
    }
    if f.mode() & 0o077 != 0 {
        return Err("other users have access to it (chmod 600 it if that's a mistake)".into());
    }
    let d = std::fs::metadata(dir).map_err(|e| e.to_string())?;
    if (d.uid() != me && d.uid() != 0) || d.mode() & 0o022 != 0 {
        return Err(
            "other users can write to its directory (chmod go-w it if that's a mistake)".into(),
        );
    }
    Ok(())
}

/// On Windows the file inherits the directory's permissions: %LOCALAPPDATA% is the user's.
#[cfg(windows)]
fn check_owner(_dir: &Path, file: &File) -> Result<(), String> {
    match file.metadata() {
        Ok(m) if m.is_file() => Ok(()),
        Ok(_) => Err("it isn't a file".into()),
        Err(e) => Err(e.to_string()),
    }
}

/// Makes `dir` if it's missing, and makes sure no other user can write to it.
pub(crate) fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
        let mode = std::fs::metadata(dir)?.permissions().mode();
        if mode & 0o022 != 0 {
            std::fs::set_permissions(dir, PermissionsExt::from_mode(mode & 0o7755))?;
        }
        Ok(())
    }
    #[cfg(windows)]
    std::fs::create_dir_all(dir)
}

/// The lock, or `None` while another process has it.
#[cfg(unix)]
fn try_lock(path: &Path) -> std::io::Result<Option<Lock>> {
    use nix::fcntl::{Flock, FlockArg};
    use std::os::unix::fs::OpenOptionsExt;
    let file = File::options()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    match Flock::lock(file, FlockArg::LockExclusiveNonblock) {
        Ok(f) => Ok(Some(Lock { _file: f })),
        Err((_, nix::errno::Errno::EWOULDBLOCK | nix::errno::Errno::EINTR)) => Ok(None),
        Err((_, e)) => Err(e.into()),
    }
}

/// On Windows, having the file open without sharing it is the lock.
#[cfg(windows)]
fn try_lock(path: &Path) -> std::io::Result<Option<Lock>> {
    use std::os::windows::fs::OpenOptionsExt;
    let opened = File::options()
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .open(path);
    match opened {
        Ok(f) => Ok(Some(Lock { _file: f })),
        Err(e) if in_use(&e) => Ok(None),
        Err(e) => Err(e),
    }
}

/// Another process has the file open in a way that's in the way (ERROR_SHARING_VIOLATION).
#[cfg(windows)]
fn in_use(e: &std::io::Error) -> bool {
    e.raw_os_error() == Some(32)
}

/// Runs `f`, again for a moment on Windows if the file is busy: replacing a file fails
/// while something (a virus scanner) has it open, and opening it fails while it's replaced.
fn retry_shared<T>(mut f: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    #[cfg(windows)]
    for _ in 0..50 {
        match f() {
            Err(e) if in_use(&e) || e.kind() == ErrorKind::PermissionDenied => {
                std::thread::sleep(Duration::from_millis(10))
            }
            result => return result,
        }
    }
    f()
}

/// `2026-12-30 14:05 UTC`
fn time(unix: u64) -> String {
    // Kept to four-digit years, whatever the file says.
    let (y, m, d, h, min, _) = crate::files::utc(unix.min(253_402_300_799) as i64);
    format!("{y:04}-{m:02}-{d:02} {h:02}:{min:02} UTC")
}

fn table(devices: &[Device]) -> String {
    let rows: Vec<[String; 4]> =
        std::iter::once(["NAME", "ID", "CREATED", "LAST USED"].map(Into::into))
            .chain(devices.iter().map(|d| {
                [
                    clean_name(&d.name),
                    d.id.clone(),
                    time(d.created),
                    d.last_used.map_or("never".into(), time),
                ]
            }))
            .collect();
    let width = |c: usize| rows.iter().map(|r| r[c].chars().count()).max().unwrap_or(0);
    let (name, created) = (width(0), width(2));
    rows.iter()
        .map(|[n, id, c, used]| format!("{n:name$}  {id:8}  {c:created$}  {used}\n"))
        .collect()
}

/// `voxl devices [remove <name or ID>]`. Works on the file, so voxl needn't be running;
/// any that are get told, to cut a removed device off.
pub fn command(args: &[String]) -> Result<(), String> {
    match args {
        [] => {
            let store = Store::open()?;
            let devices = store.load()?;
            if devices.is_empty() {
                println!("No paired devices (in {}).", store.dir.display());
            } else {
                print!("{}", table(&devices));
            }
            Ok(())
        }
        [verb, which] if verb == "remove" => {
            let store = Store::open()?;
            let device = store.remove(which)?;
            println!("Removed {} ({}).", clean_name(&device.name), device.id);
            for e in crate::control::reload_all(&store.dir) {
                eprintln!(
                    "voxl: a running voxl couldn't be told ({e}). It refuses this device's new \
                     requests already, and closes its open connections within a few seconds."
                );
            }
            Ok(())
        }
        _ => Err(
            "usage: voxl devices, or voxl devices remove <name or ID> (quote a name with spaces)"
                .into(),
        ),
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// What changing the file is about to do.
    #[derive(Clone, Copy, PartialEq)]
    pub(crate) enum Step {
        /// Write the new file.
        Writing,
        /// Put it in place, having been told to go through with it.
        Replacing,
        /// Make that last. The new file is in place.
        Syncing,
    }

    /// Runs before each step: can fail it, delay it or panic, as a broken disk or a bug would.
    pub(crate) type Hook = std::sync::Arc<dyn Fn(Step) -> std::io::Result<()> + Send + Sync>;

    impl Store {
        pub(super) fn reach(&self, step: Step) -> std::io::Result<()> {
            self.hook.as_ref().map_or(Ok(()), |hook| hook(step))
        }

        pub(crate) fn hooked(
            &self,
            hook: impl Fn(Step) -> std::io::Result<()> + Send + Sync + 'static,
        ) -> Store {
            Store {
                hook: Some(std::sync::Arc::new(hook)),
                ..self.clone()
            }
        }
    }

    /// A store in a directory of its own, removed at the end of the test.
    pub(crate) struct Temp(pub Store);

    impl Temp {
        pub(crate) fn new() -> Self {
            let dir = format!("voxl-{}", hex(&random::<4>().unwrap()));
            Temp(Store {
                dir: std::env::temp_dir().join(dir),
                hook: None,
            })
        }

        /// Keeps the file from being changed until dropped.
        pub(crate) fn locked(&self) -> impl Drop {
            struct Held(#[allow(dead_code)] Lock);
            impl Drop for Held {
                fn drop(&mut self) {}
            }
            Held(self.0.lock().unwrap())
        }

        /// Adds a device with a new key, and returns both.
        pub(crate) fn add(&self, name: &str) -> Result<(Device, String), Error> {
            add(&self.0, name)
        }

        /// Holds the lock, as a process changing the file does.
        pub(crate) fn hold(&self) -> impl Sized {
            self.lock().unwrap()
        }
    }

    impl std::ops::Deref for Temp {
        type Target = Store;
        fn deref(&self) -> &Store {
            &self.0
        }
    }

    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0.dir);
        }
    }

    fn add(store: &Store, name: &str) -> Result<(Device, String), Error> {
        let key = new_key()?;
        Ok((store.add(name, &key, || true)?.expect("added"), key))
    }

    fn ids(store: &Store) -> Vec<String> {
        store.load().unwrap().into_iter().map(|d| d.id).collect()
    }

    #[test]
    fn a_key_finds_its_device_and_is_not_stored() {
        let store = Temp::new();
        assert!(store.load().unwrap().is_empty());
        let (mac, key) = store.add("Mac").unwrap();
        let (_, other) = store.add("Other").unwrap();
        assert_ne!(key, other);
        let devices = store.load().unwrap();
        let hash = key_hash(&key).unwrap();
        assert_eq!(find(&devices, &hash).unwrap().id, mac.id);
        let mut wrong = hash;
        wrong[31] ^= 1;
        assert!(find(&devices, &wrong).is_none());

        let text = std::fs::read_to_string(store.path()).unwrap();
        assert!(!text.contains(key.strip_prefix(KEY_PREFIX).unwrap()));
        // What's in the file isn't a key itself.
        assert!(key_hash(&devices[0].sha256).is_none());
        assert!(key_hash(&format!("{KEY_PREFIX}{}", devices[0].sha256))
            .is_none_or(|h| find(&devices, &h).is_none()));
        for bad in ["", KEY_PREFIX, &key[1..], &key[..68], &key.to_uppercase()] {
            assert!(key_hash(bad).is_none());
        }
    }

    #[test]
    fn removing_takes_an_id_or_an_unambiguous_name() {
        let store = Temp::new();
        assert!(store.remove("Mac").is_err());
        assert!(!store.dir.exists(), "looking made a directory");
        let (a, _) = store.add("Mac").unwrap();
        let (b, _) = store.add("Mac").unwrap();
        let (c, _) = store.add("Work PC").unwrap();
        // Named after another device's ID.
        let (d, _) = store.add(&a.id).unwrap();

        let e = store.remove("Mac").err().unwrap().to_string();
        assert!(e.contains(&a.id) && e.contains(&b.id) && !e.contains(&c.id));
        assert!(store.remove("Nobody").is_err());
        assert_eq!(store.load().unwrap().len(), 4);

        assert_eq!(store.remove(&a.id).unwrap().id, a.id);
        assert_eq!(store.remove("Mac").unwrap().id, b.id);
        assert_eq!(store.remove("Work PC").unwrap().id, c.id);
        assert_eq!(ids(&store), [d.id]);
    }

    #[test]
    fn last_used_is_written_now_and_then_and_revives_nothing() {
        let store = Temp::new();
        let (a, _) = store.add("a").unwrap();
        let (b, _) = store.add("b").unwrap();
        store.touch(&[&a.id]).unwrap();
        let used = store.load().unwrap()[0].last_used.unwrap();
        assert!(!store.load().unwrap()[0].stale(used + LAST_USED_EVERY - 1));
        assert!(store.load().unwrap()[0].stale(used + LAST_USED_EVERY));
        let before = std::fs::metadata(store.path()).unwrap().modified().unwrap();
        std::thread::sleep(Duration::from_millis(20));
        store.touch(&[&a.id]).unwrap();
        let after = std::fs::metadata(store.path()).unwrap().modified().unwrap();
        assert_eq!(before, after, "written again at once");

        store.remove(&b.id).unwrap();
        store.touch(&[&b.id]).unwrap();
        assert_eq!(ids(&store), [a.id]);
    }

    #[test]
    fn a_damaged_file_is_refused_and_left_alone() {
        let store = Temp::new();
        let (a, _) = store.add("a").unwrap();
        let good = std::fs::read_to_string(store.path()).unwrap();
        let hash = &a.sha256;
        let twice = good.replace("\"devices\": [", &{
            let one = &good[good.find('[').unwrap() + 1..good.rfind(']').unwrap()];
            format!("\"devices\": [{one},")
        });
        for bad in [
            String::new(),
            "{}".into(),
            "[]".into(),
            good[..good.len() / 2].into(),
            good.replace("\"version\": 1", "\"version\": 2"),
            good.replace(hash, &hash[1..]),
            good.replace(hash, ""),
            // serde would quote this one in its message.
            good.replace("\"last_used\": null", &format!("\"last_used\": \"{hash}\"")),
            twice,
            " ".repeat(MAX_FILE as usize + 1),
        ] {
            assert_ne!(bad, good);
            // In place, so the permissions stay.
            std::fs::write(store.path(), &bad).unwrap();
            let e = store.load().err().expect("a damaged file was accepted");
            let e = e.to_string();
            assert!(!e.contains(hash.as_str()), "a hash in the error");
            assert!(store.add("b").is_err());
            assert!(store.remove(&a.id).is_err());
            assert!(store.touch(&[&a.id]).is_err());
            assert_eq!(std::fs::read_to_string(store.path()).unwrap(), bad);
        }
        std::fs::write(store.path(), &good).unwrap();
        assert_eq!(ids(&store), [a.id]);
        // Something that isn't a file at all.
        std::fs::remove_file(store.path()).unwrap();
        std::fs::create_dir(store.path()).unwrap();
        assert!(store.load().is_err());
    }

    #[cfg(unix)]
    #[test]
    fn only_the_owner_gets_at_the_file() {
        use std::os::unix::fs::PermissionsExt;
        let store = Temp::new();
        // Made earlier with a loose umask, as for the TLS certificate.
        std::fs::create_dir(&store.dir).unwrap();
        let chmod = |path: &Path, mode| {
            std::fs::set_permissions(path, PermissionsExt::from_mode(mode)).unwrap()
        };
        let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
        chmod(&store.dir, 0o775);
        store.add("a").unwrap();
        assert_eq!(mode(&store.dir), 0o755);
        assert_eq!(mode(&store.path()), 0o600);
        assert_eq!(mode(&store.dir.join("voxl-devices.lock")), 0o600);

        chmod(&store.path(), 0o640);
        assert!(store.load().is_err());
        chmod(&store.path(), 0o600);
        chmod(&store.dir, 0o777);
        assert!(store.load().is_err());
        chmod(&store.dir, 0o700);
        assert_eq!(store.load().unwrap().len(), 1);

        let elsewhere = store.dir.join("elsewhere");
        std::fs::rename(store.path(), &elsewhere).unwrap();
        std::os::unix::fs::symlink(&elsewhere, store.path()).unwrap();
        assert!(store.load().is_err());
    }

    #[cfg(windows)]
    #[test]
    fn a_file_missing_while_it_is_replaced_is_waited_for() {
        let store = Temp::new();
        let (d, _) = store.add("a").unwrap();
        let (changing, away) = (store.hold(), store.dir.join("away"));
        std::fs::rename(store.path(), &away).unwrap();
        std::thread::scope(|s| {
            let reader = s.spawn(|| ids(&store));
            std::thread::sleep(Duration::from_millis(100));
            std::fs::rename(&away, store.path()).unwrap();
            drop(changing);
            assert_eq!(reader.join().unwrap(), [d.id.as_str()]);
        });
        // Missing for good.
        std::fs::remove_file(store.path()).unwrap();
        assert!(ids(&store).is_empty());
    }

    #[test]
    fn a_lock_held_too_long_is_told_apart_from_one_that_fails() {
        let store = Temp::new();
        let (d, _) = store.add("a").unwrap();
        let held = store.hold();
        assert!(matches!(store.remove(&d.id), Err(Error::Locked(_))));
        drop(held);
        // Can't be opened as a file, whoever has it.
        std::fs::remove_file(store.lock_path()).unwrap();
        std::fs::create_dir(store.lock_path()).unwrap();
        let start = Instant::now();
        assert!(matches!(store.remove(&d.id), Err(Error::Other(_))));
        assert!(store.touch(&[&d.id]).is_err());
        // Without the file, Windows asks the lock whether there really is none.
        #[cfg(windows)]
        {
            std::fs::remove_file(store.path()).unwrap();
            assert!(matches!(store.load(), Err(Error::Other(_))));
        }
        assert!(start.elapsed() < LOCK_TIMEOUT / 2, "waited for it");
    }

    #[test]
    fn noting_the_last_use_never_waits_for_the_lock() {
        let store = Temp::new();
        let (a, _) = store.add("a").unwrap();
        let (b, _) = store.add("b").unwrap();
        let held = store.hold();
        let start = Instant::now();
        assert!(!store.touch(&[&a.id]).unwrap());
        assert!(start.elapsed() < LOCK_TIMEOUT / 2, "waited for it");
        drop(held);
        assert!(store.touch(&[&a.id, &b.id, &b.id]).unwrap());
        let devices = store.load().unwrap();
        assert!(devices.iter().all(|d| d.last_used.is_some()));
    }

    /// Makes a change, again if it couldn't get the lock in time: the workers below each take
    /// it back the moment they let go, so on a slow disk one can miss out for seconds. That
    /// error means nothing was changed; any other fails the test.
    fn patiently<T>(change: impl Fn() -> Result<T, Error>) -> T {
        let end = Instant::now() + Duration::from_secs(60);
        loop {
            match change() {
                Err(Error::Locked(_)) if Instant::now() < end => {}
                result => return result.unwrap(),
            }
        }
    }

    /// One of the processes of the next test; does nothing on its own.
    #[test]
    fn concurrent_worker() {
        let Some(dir) = std::env::var_os("VOXL_TEST_DEVICES_WORKER") else {
            return;
        };
        let store = Store {
            dir: dir.into(),
            hook: None,
        };
        let me = std::process::id();
        // Until it gets the lock, or this would hardly ever do anything.
        let touch = |id: &str| {
            patiently(|| match store.touch(&[id])? {
                true => Ok(()),
                false => Err(Error::Locked(store.lock_path())),
            })
        };
        for i in 0..10 {
            let (d, _) = patiently(|| add(&store, &format!("{me} {i}")));
            touch(&d.id);
            if i % 2 == 0 {
                patiently(|| store.remove(&d.id));
                // As a server that read the file before the removal would.
                touch(&d.id);
            }
        }
    }

    #[test]
    fn processes_changing_the_file_together_lose_and_revive_nothing() {
        let store = Temp::new();
        let (first, _) = store.add("first").unwrap();
        let mut workers: Vec<_> = (0..6)
            .map(|_| {
                std::process::Command::new(std::env::current_exe().unwrap())
                    // Uncaptured, a worker's error goes to stderr, which is this test's.
                    .args([
                        "--exact",
                        "devices::tests::concurrent_worker",
                        "--nocapture",
                    ])
                    .env("VOXL_TEST_DEVICES_WORKER", &store.dir)
                    .stdout(std::process::Stdio::null())
                    .spawn()
                    .unwrap()
            })
            .collect();
        let mut want = vec!["first".to_string()];
        for w in &workers {
            want.extend((1..10).step_by(2).map(|i| format!("{} {i}", w.id())));
        }
        // A reader never sees a half-written file or one without the first device.
        while workers.iter_mut().any(|w| w.try_wait().unwrap().is_none()) {
            assert!(ids(&store).contains(&first.id));
        }
        for mut w in workers {
            assert!(w.wait().unwrap().success());
        }
        let mut names: Vec<_> = store.load().unwrap().into_iter().map(|d| d.name).collect();
        names.sort();
        want.sort();
        assert_eq!(names, want);
    }

    #[test]
    fn names_are_one_short_harmless_line() {
        assert_eq!(clean_name("  Jane's   Mac\n"), "Jane's Mac");
        assert_eq!(clean_name("Büro 💻 机"), "Büro 💻 机");
        let nasty = "\x1b]0;x\x07a\x1b[2J\r\nb\u{9b}31m\u{202e}c\u{200b}\u{2028}d\u{7f}\u{0}";
        let clean = clean_name(nasty);
        assert_eq!(clean, "]0;xa[2J b31mc d");
        assert_eq!(clean_name("\x1b\u{200b} \n"), clean_name(""));
        assert!(!clean_name("").is_empty());
        assert_eq!(clean_name(&"é".repeat(500)).chars().count(), MAX_NAME);
        // Cleaned when printed too, in case the file was edited.
        let store = Temp::new();
        let (mut d, _) = store.add(nasty).unwrap();
        assert_eq!(d.name, clean);
        d.name = nasty.into();
        assert!(!table(&[d]).contains(|c: char| c.is_control() && c != '\n'));
    }

    /// How tests/device_keys.py gets a key without going through pairing.
    /// Pairs a device in the config directory and writes its ID and key to a file.
    #[test]
    #[ignore = "a helper for tests/device_keys.py"]
    fn make_key_for_e2e() {
        let out = std::env::var_os("VOXL_TEST_KEY_FILE").unwrap();
        let name = std::env::var("VOXL_TEST_DEVICE_NAME").unwrap();
        let (device, key) = add(&Store::open().unwrap(), &name).unwrap();
        write_private(Path::new(&out), format!("{} {key}", device.id).as_bytes()).unwrap();
    }
}
