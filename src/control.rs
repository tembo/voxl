//! How a command reaches the voxl processes running on this machine as the same user: a
//! Unix socket each, or a named pipe on Windows. Never TCP.
//!
//! Every running voxl has an entry in `control/`, a directory only its user can open
//! beside the files it's about, so commands find exactly the instances that share those
//! files. On Unix the entry is the socket; on Windows it's an empty file naming the pipe.
//! An entry nobody answers behind is a crashed voxl's and gets removed. A voxl too old to
//! have an entry has no device keys either.
//!
//! A client sends one line of JSON, `{"cmd": "reload"}`, and gets one line back:
//! `{"ok": true}` or `{"error": "..."}`. Requests are only a nudge to look at the files
//! again, so nothing secret crosses the channel.

use crate::sessions::Devices;
use serde_json::{json, Value};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

const MAX_LINE: u64 = 4096;
const TIMEOUT: Duration = Duration::from_secs(5);

/// This process's entry, removed when dropped.
pub struct Entry(PathBuf);

impl Drop for Entry {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// Opens this process's channel in the config directory `config` and answers on it.
pub async fn start(config: &Path, devices: Arc<Devices>) -> io::Result<Entry> {
    let dir = config.join("control");
    os::make_dir(&dir)?;
    // Tidies up after instances that crashed.
    for entry in entries(&dir) {
        let _ = connect(&entry).await;
    }
    // Random too, as process IDs get reused. Short: a socket's path has to fit in 104 bytes.
    let nonce = u32::from_le_bytes(crate::devices::random().map_err(io::Error::other)?);
    let name = format!("{}-{nonce:08x}", std::process::id());
    let (mut listener, entry) = os::listen(&dir, &name)?;
    tokio::spawn(async move {
        loop {
            match listener.accept().await {
                Ok(conn) => {
                    let devices = devices.clone();
                    tokio::spawn(tokio::time::timeout(TIMEOUT, serve(conn, devices)));
                }
                Err(e) => {
                    log::warn!("control channel: {e}");
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }
        }
    });
    Ok(entry)
}

/// Answers one request.
async fn serve(mut conn: impl AsyncRead + AsyncWrite + Unpin, devices: Arc<Devices>) {
    let Ok(line) = read_line(&mut conn).await else {
        return;
    };
    let answer = answer(&line, devices).await.to_string() + "\n";
    if conn.write_all(answer.as_bytes()).await.is_ok() && conn.flush().await.is_ok() {
        // Until the client has it and hangs up: closing a pipe can discard what's unread.
        let _ = conn.read(&mut [0]).await;
    }
}

/// New commands (pairing) go here; one this voxl doesn't know gets an error back.
async fn answer(line: &[u8], devices: Arc<Devices>) -> Value {
    let request: Value = serde_json::from_slice(line).unwrap_or_default();
    match request["cmd"].as_str() {
        Some("reload") => match tokio::task::spawn_blocking(move || devices.reload()).await {
            Ok(()) => json!({ "ok": true }),
            Err(_) => json!({ "error": "reloading failed" }),
        },
        _ => json!({ "error": "unknown command" }),
    }
}

async fn read_line(conn: &mut (impl AsyncRead + Unpin)) -> io::Result<Vec<u8>> {
    let mut line = Vec::new();
    BufReader::new(conn.take(MAX_LINE))
        .read_until(b'\n', &mut line)
        .await?;
    if line.pop() != Some(b'\n') {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    Ok(line)
}

/// The entries of running instances, and of ones that crashed.
fn entries(dir: &Path) -> Vec<PathBuf> {
    let Ok(list) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    list.filter_map(|e| Some(e.ok()?.path()))
        .filter(|p| p.extension().is_some_and(|x| x == os::EXTENSION))
        .collect()
}

/// Connects to an instance; `None` if there is none any more, and its entry is removed.
async fn connect(entry: &Path) -> io::Result<Option<os::Client>> {
    match os::connect(entry).await {
        Ok(conn) => Ok(Some(conn)),
        Err(e) if os::is_gone(&e) => {
            let _ = std::fs::remove_file(entry);
            Ok(None)
        }
        Err(e) => Err(e),
    }
}

/// Sends every running instance `request`: each one's answer, or why it gave none.
async fn ask_all(config: &Path, request: &Value) -> Vec<io::Result<Value>> {
    let dir = config.join("control");
    // Nothing has run yet, or another user could have put something there.
    match os::check_dir(&dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Vec::new(),
        Err(e) => return vec![Err(e)],
        Ok(()) => {}
    }
    let mut answers = Vec::new();
    for entry in entries(&dir) {
        let ask = async {
            let Some(mut conn) = connect(&entry).await? else {
                return Ok(None);
            };
            conn.write_all(format!("{request}\n").as_bytes()).await?;
            conn.flush().await?;
            let line = read_line(&mut conn).await?;
            Ok(Some(serde_json::from_slice(&line)?))
        };
        match tokio::time::timeout(TIMEOUT, ask).await {
            Ok(Ok(None)) => {}
            Ok(Ok(Some(v))) => answers.push(Ok(v)),
            Ok(Err(e)) => answers.push(Err(e)),
            Err(_) => answers.push(Err(io::ErrorKind::TimedOut.into())),
        }
    }
    answers
}

/// Has every running instance read the paired devices again and cut off removed ones.
/// Returns what went wrong, once per instance that didn't.
pub fn reload_all(config: &Path) -> Vec<String> {
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => return vec![e.to_string()],
    };
    rt.block_on(ask_all(config, &json!({ "cmd": "reload" })))
        .into_iter()
        .filter_map(|answer| match answer {
            Ok(v) if v["ok"] == true => None,
            Ok(_) => Some("it refused".into()),
            Err(e) => Some(e.to_string()),
        })
        .collect()
}

#[cfg(unix)]
mod os {
    use super::Entry;
    use std::io;
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
    use std::path::Path;
    use tokio::net::{UnixListener, UnixStream};

    pub const EXTENSION: &str = "sock";
    pub type Client = UnixStream;

    fn me() -> u32 {
        nix::unistd::geteuid().as_raw()
    }

    pub fn make_dir(dir: &Path) -> io::Result<()> {
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
        // Looser than voxl makes it: fine to fix if it's ours, and check_dir says if not.
        let m = std::fs::symlink_metadata(dir)?;
        if m.is_dir() && m.uid() == me() && m.mode() & 0o077 != 0 {
            std::fs::set_permissions(dir, PermissionsExt::from_mode(0o700))?;
        }
        check_dir(dir)
    }

    /// Only this user can open the directory, so only this user can reach the sockets.
    pub fn check_dir(dir: &Path) -> io::Result<()> {
        let m = std::fs::symlink_metadata(dir)?;
        if m.is_dir() && m.uid() == me() && m.mode() & 0o077 == 0 {
            return Ok(());
        }
        Err(io::Error::other(format!(
            "{} isn't a directory only this user can open",
            dir.display()
        )))
    }

    /// The other end has to be the same user too, whatever the directory allows.
    fn same_user(conn: UnixStream) -> io::Result<UnixStream> {
        if conn.peer_cred()?.uid() == me() {
            Ok(conn)
        } else {
            Err(io::Error::other("refused another user"))
        }
    }

    pub struct Listener(UnixListener);

    impl Listener {
        pub async fn accept(&mut self) -> io::Result<UnixStream> {
            same_user(self.0.accept().await?.0)
        }
    }

    pub fn listen(dir: &Path, name: &str) -> io::Result<(Listener, Entry)> {
        // Under another name until it's listening, or it would look like a crashed one's.
        let new = Entry(dir.join(format!("{name}.new")));
        let listener = UnixListener::bind(&new.0)?;
        let entry = Entry(dir.join(format!("{name}.{EXTENSION}")));
        std::fs::rename(&new.0, &entry.0)?;
        Ok((Listener(listener), entry))
    }

    pub async fn connect(entry: &Path) -> io::Result<UnixStream> {
        same_user(UnixStream::connect(entry).await?)
    }

    pub fn is_gone(e: &io::Error) -> bool {
        matches!(
            e.kind(),
            io::ErrorKind::ConnectionRefused | io::ErrorKind::NotFound
        )
    }
}

#[cfg(windows)]
mod os {
    use super::Entry;
    use std::ffi::c_void;
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::path::Path;
    use std::time::Duration;
    use tokio::net::windows::named_pipe::{
        ClientOptions, NamedPipeClient, NamedPipeServer, ServerOptions,
    };
    use windows::Win32::Foundation::{LocalFree, HANDLE, HLOCAL};
    use windows::Win32::Security::Authorization::{
        ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
        GetSecurityInfo, SDDL_REVISION_1, SE_KERNEL_OBJECT,
    };
    use windows::Win32::Security::{
        GetTokenInformation, TokenUser, OWNER_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID,
        SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER,
    };
    use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    use windows_core::{HSTRING, PWSTR};

    pub const EXTENSION: &str = "pipe";
    pub type Client = NamedPipeClient;

    const ERROR_PIPE_BUSY: i32 = 231;

    /// The entries only name pipes; the pipes themselves say who may connect. The
    /// directory inherits %LOCALAPPDATA%'s permissions.
    pub fn make_dir(dir: &Path) -> io::Result<()> {
        std::fs::create_dir_all(dir)
    }

    pub fn check_dir(dir: &Path) -> io::Result<()> {
        std::fs::metadata(dir).map(drop)
    }

    /// Memory a security function allocated.
    struct Local(*mut c_void);

    impl Drop for Local {
        fn drop(&mut self) {
            unsafe { LocalFree(Some(HLOCAL(self.0))) };
        }
    }

    fn sid_string(sid: PSID) -> io::Result<String> {
        let mut s = PWSTR::null();
        unsafe { ConvertSidToStringSidW(sid, &mut s) }?;
        let _free = Local(s.0.cast());
        unsafe { s.to_string() }.map_err(io::Error::other)
    }

    /// The SID of the user this process runs as.
    fn me() -> io::Result<String> {
        let mut token = HANDLE::default();
        unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }?;
        let _close = unsafe { OwnedHandle::from_raw_handle(token.0) };
        let mut len = 0;
        // Fails, and says how much room it needs.
        let _ = unsafe { GetTokenInformation(token, TokenUser, None, 0, &mut len) };
        // u64s, so the structure is aligned.
        let mut buf = vec![0u64; (len as usize).div_ceil(8).max(8)];
        let size = (buf.len() * 8) as u32;
        unsafe {
            GetTokenInformation(
                token,
                TokenUser,
                Some(buf.as_mut_ptr().cast()),
                size,
                &mut len,
            )
        }?;
        // Points into `buf`, which outlives it.
        let user = unsafe { &*buf.as_ptr().cast::<TOKEN_USER>() };
        sid_string(user.User.Sid)
    }

    /// The SID that owns a pipe. Only that user, or an administrator, can have made it.
    fn owner(pipe: &NamedPipeClient) -> io::Result<String> {
        let mut sid = PSID::default();
        let mut descriptor = PSECURITY_DESCRIPTOR::default();
        unsafe {
            GetSecurityInfo(
                HANDLE(pipe.as_raw_handle()),
                SE_KERNEL_OBJECT,
                OWNER_SECURITY_INFORMATION,
                Some(&mut sid),
                None,
                None,
                None,
                Some(&mut descriptor),
            )
        }
        .ok()?;
        // `sid` points into it.
        let _free = Local(descriptor.0);
        sid_string(sid)
    }

    /// One pipe instance, owned by this user and open to nobody else, or to other machines.
    fn create(name: &str, first: bool) -> io::Result<NamedPipeServer> {
        let me = me()?;
        let sddl = HSTRING::from(format!("O:{me}D:P(A;;GA;;;{me})"));
        let mut descriptor = PSECURITY_DESCRIPTOR::default();
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                &sddl,
                SDDL_REVISION_1,
                &mut descriptor,
                None,
            )
        }?;
        let _free = Local(descriptor.0);
        let mut attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: descriptor.0,
            bInheritHandle: false.into(),
        };
        let attributes: *mut SECURITY_ATTRIBUTES = &mut attributes;
        unsafe {
            ServerOptions::new()
                // Fails if someone else already has a pipe with this name.
                .first_pipe_instance(first)
                .reject_remote_clients(true)
                .create_with_security_attributes_raw(name, attributes.cast())
        }
    }

    fn pipe_name(name: &str) -> String {
        format!(r"\\.\pipe\voxl-{name}")
    }

    pub struct Listener {
        name: String,
        next: NamedPipeServer,
    }

    impl Listener {
        pub async fn accept(&mut self) -> io::Result<NamedPipeServer> {
            let connected = self.next.connect().await;
            // Before handing this one over, so there's always one to connect to.
            let next = create(&self.name, false)?;
            let conn = std::mem::replace(&mut self.next, next);
            connected.map(|()| conn)
        }
    }

    pub fn listen(dir: &Path, name: &str) -> io::Result<(Listener, Entry)> {
        let pipe = pipe_name(name);
        let next = create(&pipe, true)?;
        let entry = Entry(dir.join(format!("{name}.{EXTENSION}")));
        std::fs::write(&entry.0, "")?;
        Ok((Listener { name: pipe, next }, entry))
    }

    pub async fn connect(entry: &Path) -> io::Result<NamedPipeClient> {
        let name = entry.file_stem().unwrap_or_default().to_string_lossy();
        let mut tries = 0;
        let pipe = loop {
            match ClientOptions::new().open(pipe_name(&name)) {
                // Someone else is being connected.
                Err(e) if e.raw_os_error() == Some(ERROR_PIPE_BUSY) && tries < 50 => {
                    tries += 1;
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                result => break result?,
            }
        };
        // Another user could have taken a crashed voxl's pipe name.
        if owner(&pipe)? != me()? {
            return Err(io::Error::other("the pipe belongs to another user"));
        }
        Ok(pipe)
    }

    pub fn is_gone(e: &io::Error) -> bool {
        e.kind() == io::ErrorKind::NotFound
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::devices::tests::Temp;

    /// `reload_all` as the command runs it, outside this test's runtime.
    async fn reload(store: &Temp) -> Vec<String> {
        let dir = store.dir().to_path_buf();
        tokio::task::spawn_blocking(move || reload_all(&dir))
            .await
            .unwrap()
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn removing_reaches_every_running_instance() {
        let store = Temp::new();
        // Nothing has ever run here.
        assert!(reload(&store).await.is_empty());
        let (device, key) = store.add("Mac").unwrap();
        let mut running = Vec::new();
        for _ in 0..3 {
            let devices = Devices::new(store.0.clone());
            let entry = start(store.dir(), devices.clone()).await.unwrap();
            let session = devices.admit(&key).await.unwrap();
            running.push((entry, session));
        }
        store.remove(&device.id).unwrap();
        assert!(reload(&store).await.is_empty());
        for (_entry, session) in &running {
            tokio::time::timeout(Duration::from_secs(5), session.revoked())
                .await
                .expect("still signed in");
        }
        let dir = store.dir().join("control");
        assert_eq!(entries(&dir).len(), 3);
        running.clear();
        assert!(entries(&dir).is_empty(), "left behind after shutting down");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_crashed_instance_is_cleaned_up() {
        let store = Temp::new();
        let devices = Devices::new(store.0.clone());
        let _running = start(store.dir(), devices.clone()).await.unwrap();
        let dir = store.dir().join("control");
        let crash = || {
            let stale = dir.join(format!("1-01234567.{}", os::EXTENSION));
            // Dropped without removing it, as when a process dies.
            #[cfg(unix)]
            drop(std::os::unix::net::UnixListener::bind(&stale).unwrap());
            #[cfg(windows)]
            std::fs::write(&stale, "").unwrap();
            stale
        };
        let stale = crash();
        assert!(reload(&store).await.is_empty());
        assert!(!stale.exists());
        assert_eq!(entries(&dir).len(), 1);
        let stale = crash();
        let _another = start(store.dir(), devices).await.unwrap();
        assert!(!stale.exists());
        assert_eq!(entries(&dir).len(), 2);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn unknown_and_malformed_requests_get_an_error() {
        let store = Temp::new();
        let _running = start(store.dir(), Devices::new(store.0.clone()))
            .await
            .unwrap();
        let answers = ask_all(store.dir(), &json!({ "cmd": "from the future" })).await;
        assert!(answers[0].as_ref().unwrap()["error"].is_string());
        // Longer than voxl reads: hung up on, and it still answers the next one.
        let long = json!({ "cmd": "x".repeat(2 * MAX_LINE as usize) });
        assert!(ask_all(store.dir(), &long).await[0].is_err());
        assert!(reload(&store).await.is_empty());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_directory_is_private_or_unused() {
        use std::os::unix::fs::PermissionsExt;
        let store = Temp::new();
        let dir = store.dir().join("control");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::set_permissions(&dir, PermissionsExt::from_mode(0o777)).unwrap();
        assert!(!reload(&store).await.is_empty());
        let devices = Devices::new(store.0.clone());
        let _entry = start(store.dir(), devices.clone()).await.unwrap();
        let mode = std::fs::metadata(&dir).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o700);

        // Someone else's directory behind a symlink isn't used, or changed.
        let other = Temp::new();
        std::fs::create_dir_all(other.dir()).unwrap();
        std::os::unix::fs::symlink(&dir, other.dir().join("control")).unwrap();
        assert!(start(other.dir(), devices).await.is_err());
        assert!(!reload(&other).await.is_empty());
    }

    #[cfg(windows)]
    #[tokio::test]
    async fn only_one_process_can_have_a_pipe_name() {
        let store = Temp::new();
        std::fs::create_dir_all(store.dir()).unwrap();
        let name = format!(
            "test-{:016x}",
            u64::from_le_bytes(crate::devices::random().unwrap())
        );
        let _first = os::listen(store.dir(), &name).unwrap();
        assert!(os::listen(store.dir(), &name).is_err());
    }
}
