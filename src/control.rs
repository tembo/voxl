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
//! `{"ok": true, ...}` or `{"error": "..."}`. Pairing (`{"cmd": "pair"}`) keeps the
//! connection: voxl sends a line per event, the command a line per code typed, and pairing
//! ends when either hangs up. A typed code is the most secret thing that crosses the
//! channel; device keys and the password never do.

use crate::pair::{Event, Pairing};
use crate::sessions::Devices;
pub use os::Client;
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
pub async fn start(
    config: &Path,
    devices: Arc<Devices>,
    pairing: Arc<Pairing>,
) -> io::Result<Entry> {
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
                    tokio::spawn(serve(conn, devices.clone(), pairing.clone()));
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
async fn serve(
    mut conn: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    devices: Arc<Devices>,
    pairing: Arc<Pairing>,
) {
    let Ok(Ok(line)) = tokio::time::timeout(TIMEOUT, read_line(&mut conn)).await else {
        return;
    };
    let request: Value = serde_json::from_slice(&line).unwrap_or_default();
    if request["cmd"] == "pair" {
        return pair(conn, pairing).await;
    }
    let _ = tokio::time::timeout(TIMEOUT, async {
        let answer = answer(&request, devices, &pairing).await;
        if send(&mut conn, &answer).await.is_ok() {
            // Until the client has it and hangs up: closing a pipe can discard what's unread.
            let _ = conn.read(&mut [0]).await;
        }
    })
    .await;
}

/// Commands with one answer; one this voxl doesn't know gets an error back.
async fn answer(request: &Value, devices: Arc<Devices>, pairing: &Pairing) -> Value {
    match request["cmd"].as_str() {
        Some("status") => pairing.status(),
        Some("reload") => match tokio::task::spawn_blocking(move || devices.reload()).await {
            Ok(()) => json!({ "ok": true }),
            Err(_) => json!({ "error": "reloading failed" }),
        },
        _ => json!({ "error": "unknown command" }),
    }
}

/// Keeps pairing open until it ends or the command hangs up.
async fn pair(
    mut conn: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    pairing: Arc<Pairing>,
) {
    let (open, mut events) = match pairing.open() {
        Ok(o) => o,
        Err(e) => {
            if send(&mut conn, &json!({ "error": e })).await.is_ok() {
                let _ = tokio::time::timeout(TIMEOUT, conn.read(&mut [0])).await;
            }
            return;
        }
    };
    let this = pairing.clone();
    let result = tokio::task::spawn_blocking(move || this.announce()).await;
    let (announced, problem) = match result {
        Ok(Ok(a)) => (a, None),
        Ok(Err(e)) => (None, Some(e)),
        Err(e) => (None, Some(e.to_string())),
    };
    let (read, mut write) = tokio::io::split(conn);
    let (typed_tx, mut typed) = tokio::sync::mpsc::channel(1);
    // Ends when the command hangs up, or once nothing listens any more.
    tokio::spawn(async move {
        let mut lines = BufReader::new(read.take(4 * MAX_LINE)).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            if typed_tx.send(line).await.is_err() {
                return;
            }
        }
    });
    if send(&mut write, &pairing.opened(problem)).await.is_err() {
        return;
    }
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    loop {
        let event = tokio::select! {
            event = events.recv() => event,
            line = typed.recv() => {
                // Hung up: dropping `open` ends pairing, unless the key is taking effect.
                let Some(line) = line else { return };
                let v: Value = serde_json::from_str(&line).unwrap_or_default();
                let number = v["request"].as_u64().and_then(|n| u32::try_from(n).ok());
                match (number, v["code"].as_str()) {
                    (Some(n), Some(code)) => open.typed(n, code),
                    (Some(n), None) => open.refuse(n),
                    // Ctrl-C. The command waits to hear how it ended.
                    _ => open.close("cancelled"),
                }
                continue;
            }
            _ = tick.tick() => {
                open.tick();
                continue;
            }
        };
        let Some(event) = event else { return };
        let last = matches!(
            event,
            Event::Paired { .. } | Event::Closed { .. } | Event::Unconfirmed { .. }
        );
        let line = match event {
            Event::Request { number, name } => {
                json!({ "event": "request", "request": number, "name": name })
            }
            Event::Gone { why } => json!({ "event": "gone", "why": why }),
            Event::Wrong { left } => json!({ "event": "wrong", "left": left }),
            Event::Paired { id, name } => json!({ "event": "paired", "id": id, "name": name }),
            Event::Closed { why } => json!({ "event": "closed", "why": why }),
            Event::Unconfirmed { why } => json!({ "event": "unconfirmed", "why": why }),
        };
        if last {
            // No reason to stay announced while the command reads it and hangs up.
            drop(announced);
            if send(&mut write, &line).await.is_ok() {
                let _ =
                    tokio::time::timeout(TIMEOUT, async { while typed.recv().await.is_some() {} })
                        .await;
            }
            return;
        }
        if send(&mut write, &line).await.is_err() {
            return;
        }
    }
}

async fn send(conn: &mut (impl AsyncWrite + Unpin), line: &Value) -> io::Result<()> {
    let write = async {
        conn.write_all(format!("{line}\n").as_bytes()).await?;
        conn.flush().await
    };
    // A command that was suspended (Ctrl-Z) stops reading.
    tokio::time::timeout(TIMEOUT, write).await?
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

/// Sends the instance behind `entry` a request. Returns its answer and the connection, or
/// `None` if it isn't running any more.
pub async fn ask(entry: &Path, request: &Value) -> io::Result<Option<(Value, os::Client)>> {
    let ask = async {
        let Some(mut conn) = connect(entry).await? else {
            return Ok(None);
        };
        send(&mut conn, request).await?;
        let line = read_line(&mut conn).await?;
        Ok(Some((serde_json::from_slice(&line)?, conn)))
    };
    tokio::time::timeout(TIMEOUT, ask).await?
}

/// Sends every running instance `request`: each one's entry, and its answer or why it
/// gave none.
pub async fn ask_all(
    config: &Path,
    request: &Value,
) -> io::Result<Vec<(PathBuf, io::Result<Value>)>> {
    let dir = config.join("control");
    // Nothing has run yet, or another user could have put something there.
    match os::check_dir(&dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        result => result?,
    }
    let mut answers = Vec::new();
    for entry in entries(&dir) {
        match ask(&entry, request).await {
            Ok(None) => {}
            Ok(Some((v, _))) => answers.push((entry, Ok(v))),
            Err(e) => answers.push((entry, Err(e))),
        }
    }
    Ok(answers)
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
    let answers = match rt.block_on(ask_all(config, &json!({ "cmd": "reload" }))) {
        Ok(a) => a,
        Err(e) => return vec![e.to_string()],
    };
    answers
        .into_iter()
        .filter_map(|(_, answer)| match answer {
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
    pub fn me() -> io::Result<String> {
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
        with_security(&format!("O:{me}D:P(A;;GA;;;{me})"), |attributes| unsafe {
            ServerOptions::new()
                // Fails if someone else already has a pipe with this name.
                .first_pipe_instance(first)
                .reject_remote_clients(true)
                .create_with_security_attributes_raw(name, attributes)
        })
    }

    /// Runs `f` with the SECURITY_ATTRIBUTES that `sddl` describes, valid until it returns.
    pub fn with_security<T>(
        sddl: &str,
        f: impl FnOnce(*mut c_void) -> io::Result<T>,
    ) -> io::Result<T> {
        let mut descriptor = PSECURITY_DESCRIPTOR::default();
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                &HSTRING::from(sddl),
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
        f(attributes.cast())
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
    use crate::pair::tests::pairing;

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
            let entry = start(store.dir(), devices.clone(), pairing(&store))
                .await
                .unwrap();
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
        let _running = start(store.dir(), devices.clone(), pairing(&store))
            .await
            .unwrap();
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
        let _another = start(store.dir(), devices, pairing(&store)).await.unwrap();
        assert!(!stale.exists());
        assert_eq!(entries(&dir).len(), 2);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn unknown_and_malformed_requests_get_an_error() {
        let store = Temp::new();
        let _running = start(store.dir(), Devices::new(store.0.clone()), pairing(&store))
            .await
            .unwrap();
        let answers = ask_all(store.dir(), &json!({ "cmd": "from the future" }))
            .await
            .unwrap();
        assert!(answers[0].1.as_ref().unwrap()["error"].is_string());
        // Longer than voxl reads: hung up on, and it still answers the next one.
        let long = json!({ "cmd": "x".repeat(2 * MAX_LINE as usize) });
        assert!(ask_all(store.dir(), &long).await.unwrap()[0].1.is_err());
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
        let _entry = start(store.dir(), devices.clone(), pairing(&store))
            .await
            .unwrap();
        let mode = std::fs::metadata(&dir).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o700);

        // Someone else's directory behind a symlink isn't used, or changed.
        let other = Temp::new();
        std::fs::create_dir_all(other.dir()).unwrap();
        std::os::unix::fs::symlink(&dir, other.dir().join("control")).unwrap();
        assert!(start(other.dir(), devices, pairing(&other)).await.is_err());
        assert!(!reload(&other).await.is_empty());
    }

    /// The command side of `pair` over the real channel.
    #[tokio::test(flavor = "multi_thread")]
    async fn pairing_is_open_while_the_command_is_connected() {
        let store = Temp::new();
        let pairing = pairing(&store);
        let devices = Devices::new(store.0.clone());
        let _running = start(store.dir(), devices, pairing.clone()).await.unwrap();
        let entry = entries(&store.dir().join("control")).remove(0);
        let request = json!({ "cmd": "pair" });
        let (opened, conn) = ask(&entry, &request).await.unwrap().unwrap();
        assert_eq!(opened["ok"], true);
        let (refused, _) = ask(&entry, &request).await.unwrap().unwrap();
        assert!(refused["error"].is_string());
        drop(conn);
        let reopened = async {
            loop {
                let (v, conn) = ask(&entry, &request).await.unwrap().unwrap();
                if v["ok"] == true {
                    return conn;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        let mut conn = tokio::time::timeout(Duration::from_secs(5), reopened)
            .await
            .expect("still open after the command hung up");
        let command = async move { read_line(&mut conn).await.unwrap() };
        let (last, ()) = tokio::join!(command, pairing.shut_down());
        let last: Value = serde_json::from_slice(&last).unwrap();
        assert_eq!(last["event"], "closed");
    }

    /// What the next test runs as another user; does nothing on its own. Prints what came
    /// of connecting to the socket in the environment, or listens on it.
    #[cfg(unix)]
    #[test]
    fn other_user_worker() {
        use std::io::{Read, Write};
        use std::os::unix::net::{UnixListener, UnixStream};
        if let Some(path) = std::env::var_os("VOXL_TEST_OTHER_CONNECT") {
            let result = UnixStream::connect(path).and_then(|mut s| {
                // Refused at once, so on macOS these can already fail.
                let _ = s.set_read_timeout(Some(Duration::from_secs(10)));
                let _ = s.write_all(b"{\"cmd\": \"status\"}\n");
                let mut answer = String::new();
                match s.read_to_string(&mut answer) {
                    Err(e) if e.kind() == io::ErrorKind::ConnectionReset => Ok(answer),
                    r => r.map(|_| answer),
                }
            });
            match result {
                Ok(answer) => println!("[connected, got {} bytes]", answer.len()),
                Err(e) => println!("[{:?}]", e.kind()),
            }
        }
        if let Some(path) = std::env::var_os("VOXL_TEST_OTHER_LISTEN") {
            use std::os::unix::fs::PermissionsExt;
            let listener = UnixListener::bind(&path).unwrap();
            std::fs::set_permissions(&path, PermissionsExt::from_mode(0o666)).unwrap();
            println!("[listening]");
            let (mut conn, _) = listener.accept().unwrap();
            let mut got = String::new();
            let _ = conn.read_to_string(&mut got);
            println!("[was sent {} bytes]", got.len());
        }
    }

    /// Needs sudo without a password, to be another user: CI runs it on Linux and macOS.
    #[cfg(unix)]
    #[tokio::test(flavor = "multi_thread")]
    #[ignore = "needs sudo"]
    async fn another_user_is_refused() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::{Command, Stdio};
        let chmod = |path: &Path, mode| {
            std::fs::set_permissions(path, PermissionsExt::from_mode(mode)).unwrap()
        };
        // Where the other user can get at the test program and, below, the socket.
        let shared = PathBuf::from("/tmp").join(format!("voxl-other-{}", std::process::id()));
        std::fs::create_dir(&shared).unwrap();
        chmod(&shared, 0o1777);
        let exe = shared.join("test");
        std::fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();
        chmod(&exe, 0o755);
        let as_other = |var: &str, path: &Path| {
            let mut c = Command::new("sudo");
            c.args(["-n", "-u", "nobody", "env"])
                .arg(format!("{var}={}", path.display()))
                .arg(&exe)
                .args([
                    "--exact",
                    "control::tests::other_user_worker",
                    "--nocapture",
                ])
                .current_dir("/")
                .stdout(Stdio::piped());
            c
        };
        let connect_as_other = |path: &Path| {
            let out = as_other("VOXL_TEST_OTHER_CONNECT", path).output().unwrap();
            String::from_utf8(out.stdout).unwrap()
        };

        let config = shared.join("config");
        let store = Temp::new();
        let devices = Devices::new(store.0.clone());
        let _running = start(&config, devices, pairing(&store)).await.unwrap();
        chmod(&config, 0o755);
        let dir = config.join("control");
        let entry = entries(&dir).remove(0);
        let status = json!({ "cmd": "status" });
        assert!(ask(&entry, &status).await.unwrap().is_some());
        // The directory keeps them out.
        let out = connect_as_other(&entry);
        assert!(out.contains("[PermissionDenied]"), "{out}");
        // And if it didn't, the socket hangs up on them without an answer.
        chmod(&dir, 0o755);
        chmod(&entry, 0o777);
        let out = connect_as_other(&entry);
        assert!(out.contains("[connected, got 0 bytes]"), "{out}");
        assert!(ask(&entry, &status).await.unwrap().is_some());

        // The other way round: a command sends nothing to another user's socket.
        let theirs = shared.join("theirs.sock");
        let mut listening = as_other("VOXL_TEST_OTHER_LISTEN", &theirs).spawn().unwrap();
        let mut out = io::BufReader::new(listening.stdout.take().unwrap());
        let mut said = String::new();
        while !said.contains("[listening]") {
            assert_ne!(
                io::BufRead::read_line(&mut out, &mut said).unwrap(),
                0,
                "{said}"
            );
        }
        let e = ask(&theirs, &status)
            .await
            .expect_err("trusted another user");
        assert!(!os::is_gone(&e), "{e}");
        io::Read::read_to_string(&mut out, &mut said).unwrap();
        assert!(said.contains("[was sent 0 bytes]"), "{said}");
        listening.wait().unwrap();
        // The socket is the other user's; the sticky directory only lets them or its owner
        // remove it, and this process owns the directory.
        std::fs::remove_dir_all(&shared).unwrap();
    }

    /// What the next test runs as another user; does nothing on its own. Its exit code says
    /// what came of it.
    #[cfg(windows)]
    #[test]
    fn other_user_worker() {
        const ERROR_ACCESS_DENIED: i32 = 5;
        let Ok(not_me) = std::env::var("VOXL_TEST_OTHER_THAN") else {
            return;
        };
        assert_ne!(os::me().unwrap(), not_me, "not another user");
        let refused = if let Ok(pipe) = std::env::var("VOXL_TEST_OTHER_CONNECT") {
            // To talk to it, and only to listen in.
            [true, false].into_iter().all(|write| {
                let opened = std::fs::File::options().read(true).write(write).open(&pipe);
                opened.is_err_and(|e| e.raw_os_error() == Some(ERROR_ACCESS_DENIED))
            })
        } else {
            let pipe = std::env::var("VOXL_TEST_OTHER_LISTEN").unwrap();
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async {
                // Open to everyone.
                let mut server = os::with_security("D:P(A;;GA;;;WD)", |attributes| unsafe {
                    tokio::net::windows::named_pipe::ServerOptions::new()
                        .first_pipe_instance(true)
                        .create_with_security_attributes_raw(&pipe, attributes)
                })
                .unwrap();
                let _ = server.connect().await;
                matches!(server.read(&mut [0; 16]).await, Ok(0) | Err(_))
            })
        };
        std::process::exit(if refused { REFUSED } else { NOT_REFUSED });
    }

    #[cfg(windows)]
    const REFUSED: i32 = 20;
    #[cfg(windows)]
    const NOT_REFUSED: i32 = 21;

    /// Runs `other_user_worker` in a process of another user, with this in its environment.
    #[cfg(windows)]
    struct OtherUser(std::os::windows::io::OwnedHandle);

    #[cfg(windows)]
    impl OtherUser {
        fn run(exe: &Path, var: &str, value: &str) -> Self {
            use std::os::windows::io::{FromRawHandle, OwnedHandle};
            use windows::Win32::System::Threading::{
                CreateProcessWithLogonW, CREATE_NO_WINDOW, CREATE_PROCESS_LOGON_FLAGS,
                CREATE_UNICODE_ENVIRONMENT, PROCESS_INFORMATION, STARTUPINFOW,
            };
            use windows_core::{HSTRING, PWSTR};
            let get = |name| std::env::var(name).unwrap();
            let environment: Vec<u16> = format!(
                "SystemRoot={}\0VOXL_TEST_OTHER_THAN={}\0{var}={value}\0\0",
                get("SystemRoot"),
                os::me().unwrap()
            )
            .encode_utf16()
            .collect();
            let command = "test --exact control::tests::other_user_worker --nocapture\0";
            let mut command: Vec<u16> = command.encode_utf16().collect();
            let startup = STARTUPINFOW {
                cb: size_of::<STARTUPINFOW>() as u32,
                ..Default::default()
            };
            let mut process = PROCESS_INFORMATION::default();
            unsafe {
                CreateProcessWithLogonW(
                    &HSTRING::from(get("VOXL_TEST_OTHER_USER")),
                    &HSTRING::from("."),
                    &HSTRING::from(get("VOXL_TEST_OTHER_PASSWORD")),
                    // Without a profile, which takes long to make.
                    CREATE_PROCESS_LOGON_FLAGS(0),
                    &HSTRING::from(exe),
                    Some(PWSTR(command.as_mut_ptr())),
                    CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                    Some(environment.as_ptr().cast()),
                    &HSTRING::from(exe.parent().unwrap()),
                    &startup,
                    &mut process,
                )
            }
            .unwrap();
            let _thread = unsafe { OwnedHandle::from_raw_handle(process.hThread.0) };
            OtherUser(unsafe { OwnedHandle::from_raw_handle(process.hProcess.0) })
        }

        /// Without blocking the runtime, which has yet to close this side's pipe handles.
        async fn exit_code(&self) -> i32 {
            use std::os::windows::io::AsRawHandle;
            use windows::Win32::Foundation::{HANDLE, WAIT_OBJECT_0};
            use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject};
            let end = std::time::Instant::now() + Duration::from_secs(30);
            let process = || HANDLE(self.0.as_raw_handle());
            while unsafe { WaitForSingleObject(process(), 0) } != WAIT_OBJECT_0 {
                assert!(std::time::Instant::now() < end, "still running");
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let mut code = 0;
            unsafe { GetExitCodeProcess(process(), &mut code) }.unwrap();
            code as i32
        }
    }

    /// Needs another user's name and password: CI makes one on Windows.
    #[cfg(windows)]
    #[tokio::test]
    #[ignore = "needs another user"]
    async fn another_user_is_refused() {
        // Where the other user can run the test program from.
        let shared = PathBuf::from(std::env::var_os("PUBLIC").unwrap())
            .join(format!("voxl-other-{}", std::process::id()));
        std::fs::create_dir(&shared).unwrap();
        let exe = shared.join("test.exe");
        std::fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();

        let store = Temp::new();
        let devices = Devices::new(store.0.clone());
        let _running = start(store.dir(), devices, pairing(&store)).await.unwrap();
        let entry = entries(&store.dir().join("control")).remove(0);
        let name = entry.file_stem().unwrap().to_str().unwrap();
        let status = json!({ "cmd": "status" });
        assert!(ask(&entry, &status).await.unwrap().is_some());
        let pipe = format!(r"\\.\pipe\voxl-{name}");
        let other = OtherUser::run(&exe, "VOXL_TEST_OTHER_CONNECT", &pipe);
        assert_eq!(other.exit_code().await, REFUSED);
        assert!(ask(&entry, &status).await.unwrap().is_some());

        // The other way round: a command sends nothing to another user's pipe, even one
        // that's open to everyone.
        let pipe = format!(r"\\.\pipe\voxl-other-{name}");
        let other = OtherUser::run(&exe, "VOXL_TEST_OTHER_LISTEN", &pipe);
        let theirs = store.dir().join(format!("other-{name}.pipe"));
        let end = std::time::Instant::now() + Duration::from_secs(30);
        let e = loop {
            match ask(&theirs, &status).await {
                // Not there yet.
                Ok(None) => assert!(std::time::Instant::now() < end, "no pipe"),
                Ok(Some(_)) => panic!("trusted another user's pipe"),
                Err(e) => break e,
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        assert!(e.to_string().contains("belongs to another user"), "{e}");
        assert_eq!(other.exit_code().await, REFUSED);
        // A process that has just ended can keep its program locked for a moment.
        for _ in 0..50 {
            if std::fs::remove_dir_all(&shared).is_ok() {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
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
