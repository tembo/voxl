//! The portal handshake (see mod.rs) on a thread of its own: ashpd is async, and the
//! session has to stay open, and be watched, for as long as voxl runs.
//!
//! With --read-only the session is a plain ScreenCast one: the dialog asks to share the
//! screen only, not for control of the keyboard and pointer, and its grant has a
//! restore token of its own (`Config::token_path` names a different file).

use super::{Config, StreamInfo};
use ashpd::desktop::remote_desktop::{
    ConnectToEISOptions, DeviceType, RemoteDesktop, SelectDevicesOptions, StartOptions,
};
use ashpd::desktop::screencast::{
    CursorMode, OpenPipeWireRemoteOptions, Screencast, SelectSourcesOptions, SourceType,
    StartCastOptions, Stream,
};
use ashpd::desktop::{CreateSessionOptions, PersistMode};
use futures_util::StreamExt;
use std::os::fd::OwnedFd;
use std::path::Path;
use std::time::Duration;

/// How long to wait for the user to answer the consent dialog.
const CONSENT_TIMEOUT: Duration = Duration::from_secs(300);

pub struct Opened {
    pub stream: StreamInfo,
    pub pipewire: OwnedFd,
    pub eis: Option<OwnedFd>,
    /// Ends the session at shutdown.
    pub close: Closer,
}

/// Asks the session thread to close the portal session (`Session::close`).
pub struct Closer(Option<tokio::sync::oneshot::Sender<std::sync::mpsc::SyncSender<()>>>);

impl Closer {
    /// Closes the session; true once the portal has answered, false after `timeout`.
    pub fn close(mut self, timeout: Duration) -> bool {
        let Some(tx) = self.0.take() else {
            return false;
        };
        let (done_tx, done_rx) = std::sync::mpsc::sync_channel(1);
        tx.send(done_tx).is_ok() && done_rx.recv_timeout(timeout).is_ok()
    }
}

/// Opens the session and keeps it open on a thread that exits voxl when the portal
/// closes it.
pub fn open(cfg: &Config) -> Result<Opened, String> {
    let (tx, rx) = std::sync::mpsc::channel::<Result<Opened, String>>();
    let token_path = cfg.token_path.clone();
    let embed_cursor = cfg.embed_cursor;
    let screencast_only = cfg.read_only;
    let sources = Sources {
        virtual_output: cfg.virtual_output,
        // Picking a monitor means nothing for a virtual output (mod.rs says so).
        monitor: cfg.monitor.clone().filter(|_| !cfg.virtual_output),
    };
    std::thread::Builder::new()
        .name("portal".into())
        .spawn(move || {
            let rt = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(e) => {
                    let _ = tx.send(Err(format!("portal: runtime: {e}")));
                    return;
                }
            };
            rt.block_on(run(token_path, embed_cursor, screencast_only, sources, tx));
        })
        .map_err(|e| e.to_string())?;
    rx.recv()
        .map_err(|_| "portal: the session thread ended".to_string())?
}

/// Waits until the portal closes the session; returns why, for the log.
async fn closed<T>(session: &ashpd::desktop::Session<T>) -> String
where
    T: ashpd::desktop::SessionPortal,
{
    match session.receive_closed().await {
        Ok(mut closed) => {
            closed.next().await;
            "the session was closed (revoked by the user or ended by the portal)".into()
        }
        Err(e) => format!("can't watch the session ({e})"),
    }
}

/// The open session and the proxy it was made with, kept for as long as voxl runs (the
/// proxy is only held, never read).
enum Held {
    Remote {
        session: ashpd::desktop::Session<RemoteDesktop>,
        _proxy: RemoteDesktop,
    },
    Cast {
        session: ashpd::desktop::Session<Screencast>,
        _proxy: Screencast,
    },
}

async fn run(
    token_path: Option<std::path::PathBuf>,
    embed_cursor: bool,
    screencast_only: bool,
    sources: Sources,
    tx: std::sync::mpsc::Sender<Result<Opened, String>>,
) {
    // A start may use up the saved token (the portal spec allows single-use tokens) and
    // save a new one: another voxl starting from the same file waits until this one is
    // done with it.
    let lock = match token_path.as_deref() {
        Some(p) => lock_token(p).await,
        None => None,
    };
    let started = if screencast_only {
        start_screencast(token_path.as_deref(), embed_cursor).await
    } else {
        start(token_path.as_deref(), embed_cursor, &sources).await
    };
    drop(lock);
    let (close_tx, close_rx) = tokio::sync::oneshot::channel();
    let held = match started {
        Ok((held, mut opened)) => {
            opened.close = Closer(Some(close_tx));
            let _ = tx.send(Ok(opened));
            held
        }
        Err(e) => {
            let _ = tx.send(Err(e));
            return;
        }
    };
    let watch = async {
        match &held {
            Held::Remote { session, .. } => closed(session).await,
            Held::Cast { session, .. } => closed(session).await,
        }
    };
    tokio::select! {
        // Closed: the user revoked the grant (KDE's "stop" in the system tray) or the
        // portal ended the session.
        why = watch => {
            log::error!("portal: {why}; exiting");
            // Give the log a moment, then exit as voxl does when an X server goes away.
            tokio::time::sleep(Duration::from_millis(100)).await;
            std::process::exit(1);
        }
        // voxl is shutting down (`Session::close`).
        Ok(done) = close_rx => {
            let r = match &held {
                Held::Remote { session, .. } => session.close().await,
                Held::Cast { session, .. } => session.close().await,
            };
            match r {
                Ok(()) => log::info!("portal: session closed"),
                Err(e) => log::warn!("portal: closing the session: {e}"),
            }
            let _ = done.send(());
            // The process exits shortly; keep the proxies until it does.
            std::future::pending::<()>().await;
        }
    }
}

type Started = (Held, Opened);

/// The cursor mode to ask for: METADATA (clients draw the cursor), EMBEDDED with
/// --show-cursor, or what the portal has instead.
async fn cursor_mode(screencast: &Screencast, embed_cursor: bool) -> CursorMode {
    let mut cursor_mode = if embed_cursor {
        CursorMode::EMBEDDED
    } else {
        CursorMode::METADATA
    };
    if let Ok(modes) = screencast.available_cursor_modes().await {
        if !modes.contains(cursor_mode) {
            let fallback = if modes.contains(CursorMode::EMBEDDED) {
                CursorMode::EMBEDDED
            } else {
                CursorMode::HIDDEN
            };
            log::warn!("portal: cursor mode {cursor_mode:?} unavailable (have {modes:?}); using {fallback:?}");
            cursor_mode = fallback;
        }
    }
    cursor_mode
}

/// Waits for Start's answer, which comes once the user answers the consent dialog (at
/// once with a restore token the portal accepts). None: nobody answered in time.
async fn consent<T>(
    started: impl std::future::Future<Output = Result<T, ashpd::Error>>,
    what: &str,
) -> Option<Result<T, String>> {
    tokio::pin!(started);
    let mut waited = false;
    let deadline = tokio::time::Instant::now() + CONSENT_TIMEOUT;
    loop {
        tokio::select! {
            r = &mut started => return Some(r.map_err(|e| format!("portal: Start: {e}"))),
            _ = tokio::time::sleep(Duration::from_secs(3)), if !waited => {
                waited = true;
                log::warn!("portal: waiting for the user to approve {what} on the desktop (a dialog is showing; up to {} s)", CONSENT_TIMEOUT.as_secs());
            }
            _ = tokio::time::sleep_until(deadline) => return None,
        }
    }
}

fn starting(token: &Option<String>) {
    log::info!(
        "portal: starting the session ({})",
        if token.is_some() {
            "with the restore token from the last run"
        } else {
            "no restore token yet: approve the dialog on the desktop"
        }
    );
}

/// Saves the restore token Start answered with over the old one (KDE answers with the
/// same token; the spec lets a portal hand out a new one each time).
fn keep_token(granted: Option<&str>, token_path: Option<&Path>) {
    match (granted, token_path) {
        (Some(t), Some(p)) => match save_token(p, t) {
            Ok(()) => log::info!("portal: restore token saved to {}", p.display()),
            Err(e) => log::warn!(
                "portal: can't save the restore token to {}: {e}; the next start will ask again",
                p.display()
            ),
        },
        (None, _) => log::warn!("portal: no restore token granted; the next start will ask again"),
        _ => {}
    }
}

/// What the RemoteDesktop session asks the ScreenCast portal for.
///
/// KDE (xdg-desktop-portal-kde 6.8) shows no screen chooser for a RemoteDesktop
/// session, only "Remote Control Requested" (Allow/Deny), and decides from SelectSources:
/// types exactly VIRTUAL: a new 1920x1080 virtual output (resized by screen.rs); else
/// with `multiple` (or one monitor): one stream per monitor, each with its position and
/// mapping_id (the connector name, e.g. "DP-1"); else one stream of the whole workspace
/// (no position, no mapping_id).
struct Sources {
    virtual_output: bool,
    /// --display: pick this monitor from per-monitor streams.
    monitor: Option<String>,
}

impl Sources {
    /// SelectSources' types and `multiple`. A portal without VIRTUAL gets MONITOR, and
    /// screen.rs then reports dynamic resolution unavailable.
    async fn select(&self, screencast: &Screencast) -> (SourceType, bool) {
        if self.virtual_output {
            match screencast.available_source_types().await {
                Ok(t) if t.contains(SourceType::VIRTUAL) => return (SourceType::VIRTUAL, false),
                Ok(t) => log::warn!("portal: this desktop's portal can't add a virtual screen (it offers {t:?}); streaming the monitors instead"),
                Err(e) => log::warn!("portal: can't ask which sources the portal offers ({e}); streaming the monitors instead"),
            }
        }
        (SourceType::MONITOR, self.monitor.is_some())
    }
}

/// The granted stream to use (logged): with `monitor`, the one whose mapping_id is
/// that name, or the nth from the left (0 first); else the first.
fn pick_stream(granted: &[Stream], monitor: Option<&str>) -> Result<StreamInfo, String> {
    let streams = granted
        .iter()
        .map(|s| StreamInfo {
            node_id: s.pipe_wire_node_id(),
            position: s.position(),
            size: s.size(),
            mapping_id: s.mapping_id().map(str::to_string),
            virtual_output: s.source_type() == Some(SourceType::VIRTUAL),
        })
        .collect::<Vec<_>>();
    let stream = select_stream(&streams, monitor)?;
    log::info!(
        "portal: streaming node {}{}{}{}",
        stream.node_id,
        stream
            .size
            .map(|(w, h)| format!(", {w}x{h}"))
            .unwrap_or_default(),
        stream
            .position
            .map(|(x, y)| format!(" at {x},{y}"))
            .unwrap_or_else(|| {
                if stream.virtual_output {
                    " (a virtual output)".into()
                } else {
                    " (whole workspace)".into()
                }
            }),
        stream
            .mapping_id
            .as_deref()
            .map(|m| format!(", monitor {m}"))
            .unwrap_or_default(),
    );
    Ok(stream)
}

/// See `pick_stream`.
fn select_stream(streams: &[StreamInfo], monitor: Option<&str>) -> Result<StreamInfo, String> {
    let Some(want) = monitor else {
        if streams.len() > 1 {
            log::warn!(
                "portal: {} streams granted; streaming the first",
                streams.len()
            );
        }
        return streams.first().cloned().ok_or_else(|| {
            "portal: the session has no screen cast stream (no screen was shared)".into()
        });
    };
    let mut by_position = streams.iter().collect::<Vec<_>>();
    by_position.sort_by_key(|s| s.position.unwrap_or((i32::MAX, i32::MAX)));
    let found = by_position
        .iter()
        .find(|s| {
            s.mapping_id
                .as_deref()
                .is_some_and(|m| m.eq_ignore_ascii_case(want))
        })
        .or_else(|| want.parse::<usize>().ok().and_then(|i| by_position.get(i)));
    found.map(|s| (*s).clone()).ok_or_else(|| {
        let names = by_position
            .iter()
            .enumerate()
            .map(|(i, s)| format!("{i}: {}", s.mapping_id.as_deref().unwrap_or("?")))
            .collect::<Vec<_>>();
        format!(
            "portal: --display {want}: no such monitor (have {})",
            names.join(", ")
        )
    })
}

/// --read-only: a ScreenCast session (screen sharing, no input).
async fn start_screencast(
    token_path: Option<&Path>,
    embed_cursor: bool,
) -> Result<Started, String> {
    let token = token_path.and_then(load_token);
    let screencast = Screencast::new()
        .await
        .map_err(|e| format!("portal: ScreenCast unavailable: {e}"))?;
    let cursor_mode = cursor_mode(&screencast, embed_cursor).await;
    let session = screencast
        .create_session(CreateSessionOptions::default())
        .await
        .map_err(|e| format!("portal: CreateSession: {e}"))?;
    // For a ScreenCast session the restore token goes with SelectSources.
    screencast
        .select_sources(
            &session,
            SelectSourcesOptions::default()
                .set_cursor_mode(cursor_mode)
                .set_sources(SourceType::MONITOR)
                .set_multiple(false)
                .set_persist_mode(PersistMode::ExplicitlyRevoked)
                .set_restore_token(token.as_deref()),
        )
        .await
        .map_err(|e| format!("portal: SelectSources: {e}"))?
        .response()
        .map_err(|e| format!("portal: SelectSources: {e}"))?;
    starting(&token);
    let started = screencast.start(&session, None, StartCastOptions::default());
    let Some(request) = consent(started, "screen sharing").await else {
        let _ = session.close().await;
        return Err("portal: nobody approved the screen sharing dialog in time".into());
    };
    let resp = request?
        .response()
        .map_err(|e| format!("portal: screen sharing was not granted ({e})"))?;
    keep_token(resp.restore_token(), token_path);
    let stream = match pick_stream(resp.streams(), None) {
        Ok(s) => s,
        Err(e) => {
            let _ = session.close().await;
            return Err(e);
        }
    };
    let pipewire = screencast
        .open_pipe_wire_remote(&session, OpenPipeWireRemoteOptions::default())
        .await
        .map_err(|e| format!("portal: OpenPipeWireRemote: {e}"))?;
    Ok((
        Held::Cast {
            session,
            _proxy: screencast,
        },
        Opened {
            stream,
            pipewire,
            eis: None,
            close: Closer(None),
        },
    ))
}

async fn start(
    token_path: Option<&Path>,
    embed_cursor: bool,
    sources: &Sources,
) -> Result<Started, String> {
    let token = token_path.and_then(load_token);
    let remote = RemoteDesktop::new()
        .await
        .map_err(|e| format!("portal: RemoteDesktop unavailable: {e}"))?;
    let screencast = Screencast::new()
        .await
        .map_err(|e| format!("portal: ScreenCast unavailable: {e}"))?;
    if remote.version() < 2 {
        return Err(format!(
            "portal: RemoteDesktop version {} has no ConnectToEIS (needs 2)",
            remote.version()
        ));
    }
    let cursor_mode = cursor_mode(&screencast, embed_cursor).await;
    let (types, multiple) = sources.select(&screencast).await;
    let session = remote
        .create_session(CreateSessionOptions::default())
        .await
        .map_err(|e| format!("portal: CreateSession: {e}"))?;
    // For a RemoteDesktop session the restore token goes with SelectDevices.
    remote
        .select_devices(
            &session,
            SelectDevicesOptions::default()
                .set_devices(DeviceType::KEYBOARD | DeviceType::POINTER)
                .set_persist_mode(PersistMode::ExplicitlyRevoked)
                .set_restore_token(token.as_deref()),
        )
        .await
        .map_err(|e| format!("portal: SelectDevices: {e}"))?
        .response()
        .map_err(|e| format!("portal: SelectDevices: {e}"))?;
    screencast
        .select_sources(
            &session,
            SelectSourcesOptions::default()
                .set_cursor_mode(cursor_mode)
                .set_sources(types)
                .set_multiple(multiple),
        )
        .await
        .map_err(|e| format!("portal: SelectSources: {e}"))?
        .response()
        .map_err(|e| format!("portal: SelectSources: {e}"))?;
    starting(&token);
    let started = remote.start(&session, None, StartOptions::default());
    let Some(request) = consent(started, "remote control").await else {
        let _ = session.close().await;
        return Err("portal: nobody approved the remote desktop dialog in time".into());
    };
    let resp = request?
        .response()
        .map_err(|e| format!("portal: remote desktop was not granted ({e})"))?;
    keep_token(resp.restore_token(), token_path);
    let devices = resp.devices();
    let stream = match pick_stream(resp.streams(), sources.monitor.as_deref()) {
        Ok(s) => s,
        Err(e) => {
            let _ = session.close().await;
            return Err(e);
        }
    };
    log::info!("portal: input devices granted: {devices:?}");
    let pipewire = screencast
        .open_pipe_wire_remote(&session, OpenPipeWireRemoteOptions::default())
        .await
        .map_err(|e| format!("portal: OpenPipeWireRemote: {e}"))?;
    let eis = if devices.is_empty() {
        log::warn!("portal: no input devices granted; viewers can watch but not control");
        None
    } else {
        match remote
            .connect_to_eis(&session, ConnectToEISOptions::default())
            .await
        {
            Ok(fd) => Some(fd),
            Err(e) => {
                log::error!("portal: ConnectToEIS: {e}; viewers can watch but not control");
                None
            }
        }
    };
    Ok((
        Held::Remote {
            session,
            _proxy: remote,
        },
        Opened {
            stream,
            pipewire,
            eis,
            close: Closer(None),
        },
    ))
}

fn load_token(path: &Path) -> Option<String> {
    std::fs::read_to_string(path)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// The token's directory, created private (0700). One that already exists must be a
/// real directory of this user's (not a symlink); its permissions are tightened to 0700.
fn token_dir(dir: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let md = std::fs::symlink_metadata(dir)?;
    if !md.is_dir() || md.uid() != unsafe { libc::geteuid() } {
        return Err(std::io::Error::other(format!(
            "{} is not a directory of this user's",
            dir.display()
        )));
    }
    if md.mode() & 0o077 != 0 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Writes the token readable by this user only (it lets a later run skip the dialog):
/// to a new file of its own (O_EXCL, so it is never an existing file or a symlink, and
/// two voxls saving at once don't share one), renamed over the old token.
fn save_token(path: &Path, token: &str) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    use std::sync::atomic::{AtomicU32, Ordering};
    static N: AtomicU32 = AtomicU32::new(0);
    let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(std::io::Error::other("not a file path"));
    };
    token_dir(dir)?;
    let tmp = dir.join(format!(
        ".{}.{}-{}.tmp",
        name.to_string_lossy(),
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    let write = || -> std::io::Result<()> {
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp)?;
        writeln!(f, "{token}")?;
        f.sync_all()?;
        // rename replaces a symlink at `path` itself, never what it points to.
        std::fs::rename(&tmp, path)
    };
    write().inspect_err(|_| {
        let _ = std::fs::remove_file(&tmp);
    })
}

/// Held while a start reads, uses up and replaces the token (`run`).
struct TokenLock {
    _file: std::fs::File,
}

/// Takes `path`.lock (flock); None if it can't be made or locked.
fn try_lock_token(path: &Path) -> std::io::Result<Option<TokenLock>> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;
    let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(std::io::Error::other("not a file path"));
    };
    token_dir(dir)?;
    let f = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(dir.join(format!("{}.lock", name.to_string_lossy())))?;
    if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return Ok(Some(TokenLock { _file: f }));
    }
    let e = std::io::Error::last_os_error();
    if e.kind() == std::io::ErrorKind::WouldBlock {
        Ok(None)
    } else {
        Err(e)
    }
}

/// Waits (up to as long as a consent dialog can take) for another voxl using the same
/// token file to finish starting.
async fn lock_token(path: &Path) -> Option<TokenLock> {
    let deadline = tokio::time::Instant::now() + CONSENT_TIMEOUT + Duration::from_secs(30);
    let mut told = false;
    loop {
        match try_lock_token(path) {
            Ok(Some(l)) => return Some(l),
            Ok(None) if tokio::time::Instant::now() < deadline => {
                if !told {
                    told = true;
                    log::warn!("portal: another voxl is starting a session with the restore token in {}; waiting for it", path.display());
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
            Ok(None) => {
                log::warn!("portal: the other voxl is still starting; going ahead");
                return None;
            }
            Err(e) => {
                log::warn!("portal: can't lock {}: {e}", path.display());
                return None;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn monitor(name: &str, x: i32) -> StreamInfo {
        StreamInfo {
            node_id: x as u32,
            position: Some((x, 0)),
            size: Some((1920, 1080)),
            mapping_id: Some(name.into()),
            virtual_output: false,
        }
    }

    #[test]
    fn display_picks_a_monitor_by_name_or_from_the_left() {
        // KDE lists screens in its own order, not left to right.
        let s = [monitor("DP-1", 1920), monitor("HDMI-A-1", 0)];
        assert_eq!(select_stream(&s, Some("dp-1")).unwrap().node_id, 1920);
        assert_eq!(select_stream(&s, Some("0")).unwrap().node_id, 0);
        assert_eq!(select_stream(&s, Some("1")).unwrap().node_id, 1920);
        assert_eq!(select_stream(&s, None).unwrap().node_id, 1920);
        let e = select_stream(&s, Some("2")).unwrap_err();
        assert!(e.contains("0: HDMI-A-1, 1: DP-1"), "{e}");
    }

    fn scratch(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "voxl-token-{tag}-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn token_replaces_a_symlink_and_tightens_the_directory() {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        let base = scratch("symlink");
        let dir = base.join("voxl");
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o755)
            .create(&dir)
            .unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        let outside = base.join("outside");
        std::fs::write(&outside, "keep").unwrap();
        let p = dir.join("portal-restore-token");
        std::os::unix::fs::symlink(&outside, &p).unwrap();
        save_token(&p, "tok").unwrap();
        // The link was replaced, not followed.
        assert_eq!(std::fs::read_to_string(&outside).unwrap(), "keep");
        let md = std::fs::symlink_metadata(&p).unwrap();
        assert!(md.file_type().is_file());
        assert_eq!(md.permissions().mode() & 0o777, 0o600);
        let dmode = std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(dmode, 0o700);
        // A directory that is a symlink is refused.
        let real = base.join("real");
        std::fs::create_dir(&real).unwrap();
        let linked = base.join("linked");
        std::os::unix::fs::symlink(&real, &linked).unwrap();
        assert!(save_token(&linked.join("portal-restore-token"), "x").is_err());
        assert!(std::fs::read_dir(&real).unwrap().next().is_none());
        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn concurrent_token_writers_leave_one_whole_token() {
        let base = scratch("concurrent");
        let p = base.join("voxl/portal-restore-token");
        let threads: Vec<_> = (0..8)
            .map(|t| {
                let p = p.clone();
                std::thread::spawn(move || {
                    for i in 0..50 {
                        save_token(&p, &format!("token-{t}-{i}-{}", "x".repeat(200))).unwrap();
                    }
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        let got = load_token(&p).unwrap();
        assert!(
            got.starts_with("token-") && got.ends_with(&"x".repeat(200)),
            "{got}"
        );
        // No temporary files left behind.
        let names: Vec<_> = std::fs::read_dir(p.parent().unwrap())
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(
            names,
            vec![std::ffi::OsString::from("portal-restore-token")]
        );
        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn a_second_start_waits_for_the_token_lock() {
        let base = scratch("lock");
        let p = base.join("voxl/portal-restore-token");
        let first = try_lock_token(&p).unwrap();
        assert!(first.is_some());
        assert!(try_lock_token(&p).unwrap().is_none());
        drop(first);
        assert!(try_lock_token(&p).unwrap().is_some());
        std::fs::remove_dir_all(&base).unwrap();
    }
}
