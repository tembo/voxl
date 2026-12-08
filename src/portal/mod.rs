//! The experimental portal backend (cargo feature `portal`, --backend portal): a Linux
//! desktop running a Wayland session, through the XDG desktop portal.
//!
//! One RemoteDesktop session, opened once at startup (`Session::open`) and shared by
//! everything below, because the user grants it once (a dialog, unless the restore token
//! from an earlier grant is accepted). With --read-only it is a ScreenCast session
//! instead: no input devices, no EIS, and a restore token of its own (session.rs).
//!
//! 1. org.freedesktop.portal.RemoteDesktop: CreateSession, SelectDevices (keyboard +
//!    pointer, persist_mode 2 with the restore token kept from the last run), then
//!    ScreenCast.SelectSources on the same session (the whole workspace; cursor_mode
//!    METADATA so clients draw the cursor as they do on X11, EMBEDDED with
//!    --show-cursor), Start. Start may answer with a new token (the portal
//!    spec lets a portal make each one single-use; KDE hands back the same one), which
//!    is saved over the old one (session.rs).
//! 2. ScreenCast.OpenPipeWireRemote: a PipeWire fd and the stream's node id. A thread
//!    runs the PipeWire loop, negotiates BGRx/BGRA over shared memory (what convert.rs
//!    reads), copies each buffer out and pushes it to `Session::frames` with the
//!    buffer's damage rectangles, and publishes the cursor bitmaps (pipewire.rs). One
//!    channel (`Control`) pauses and resumes it.
//! 3. RemoteDesktop.ConnectToEIS: a libei socket for input (input.rs, eis.rs). Once a
//!    session is connected to EIS, the portal's Notify* methods return errors (portal
//!    spec), so all input goes through EIS.
//! 4. Clipboard: clipboard.rs.
//! 5. Desktop audio and the microphone: audio.rs and mic.rs, through the PulseAudio
//!    protocol (pulse.rs).
//!
//! When the session ends (the user revokes it, the portal closes it, the stream fails)
//! voxl logs why and exits, as it does when an X server goes away.
//!
//! To try voxl without touching the desktop, run it in a nested compositor
//! (`kwin_wayland --virtual` with its own D-Bus, PipeWire and portal).

#[cfg(feature = "pulseaudio")]
pub mod audio;
pub mod capture;
pub mod clipboard;
mod eis;
pub mod input;
#[cfg(feature = "pulseaudio")]
pub mod mic;
mod pipewire;
#[cfg(feature = "pulseaudio")]
mod pulse;
pub mod select;
mod session;
mod xkb;

use crate::hub::Hub;
use parking_lot::Mutex;
use std::collections::HashMap;
use std::os::fd::OwnedFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Settings for the portal session.
pub struct Config {
    /// --framerate: the stream is asked not to deliver frames faster than this.
    pub fps: u32,
    /// --show-cursor (default: on with --read-only, as on macOS): the compositor draws
    /// the cursor into the video instead of sending its shape for clients to draw.
    pub embed_cursor: bool,
    /// --read-only: a ScreenCast-only session (the dialog asks to share the screen, not
    /// for input control), with a token file of its own since it is a different grant.
    pub read_only: bool,
    /// Where the restore token is kept: $XDG_STATE_HOME/voxl/portal-restore-token, or
    /// portal-screencast-restore-token for --read-only.
    pub token_path: Option<PathBuf>,
}

impl Config {
    pub fn from_args(a: &HashMap<String, String>) -> Self {
        let read_only = crate::truthy(a.get("read-only"), false);
        Config {
            fps: a
                .get("framerate")
                .and_then(|v| v.parse::<f64>().ok())
                .filter(|v| *v >= 1.0)
                .unwrap_or(60.0)
                .round() as u32,
            embed_cursor: crate::truthy(a.get("show-cursor"), read_only),
            read_only,
            token_path: token_path(
                std::env::var_os("XDG_STATE_HOME").map(PathBuf::from),
                std::env::var_os("HOME").map(PathBuf::from),
            )
            .map(|p| {
                if read_only {
                    p.with_file_name("portal-screencast-restore-token")
                } else {
                    p
                }
            }),
        }
    }
}

/// $XDG_STATE_HOME/voxl/portal-restore-token, else ~/.local/state/voxl/... (an
/// XDG_STATE_HOME that isn't absolute is ignored, as the XDG spec says).
fn token_path(state_home: Option<PathBuf>, home: Option<PathBuf>) -> Option<PathBuf> {
    let base = state_home
        .filter(|p| p.is_absolute())
        .or_else(|| home.map(|h| h.join(".local/state")))?;
    Some(base.join("voxl").join("portal-restore-token"))
}

/// The ScreenCast stream as the portal described it: what input.rs needs to map capture
/// pixels to the compositor's coordinates.
#[derive(Clone, Debug, Default)]
pub struct StreamInfo {
    pub node_id: u32,
    /// Top-left in the compositor's logical space (a monitor stream); None for KDE's
    /// "full workspace" stream, which covers every monitor.
    pub position: Option<(i32, i32)>,
    /// Logical size.
    pub size: Option<(i32, i32)>,
    /// Matches the mapping_id of the libei region for the same monitor.
    pub mapping_id: Option<String>,
}

/// The portal session: the stream and the connections capture and input use.
pub struct Session {
    /// Read by capture.rs (`/wait` staleness) and input.rs; the stream thread and the
    /// clipboard are handed the hub directly.
    pub(crate) hub: Arc<Hub>,
    /// Frames from the ScreenCast stream, for capture.rs.
    pub(crate) frames: Arc<capture::FrameQueue>,
    pub(crate) stream: StreamInfo,
    /// The libei socket from ConnectToEIS, until input.rs takes it.
    pub(crate) eis: Mutex<Option<OwnedFd>>,
    /// The one way to steer the stream thread (pipewire.rs): pause and resume. False if
    /// the stream thread is gone.
    control: Box<dyn Fn(Control) -> bool + Send + Sync>,
    /// What the stream thread reports back.
    status: Arc<StreamStatus>,
    /// Closes the portal session (at shutdown, input.rs).
    close: Mutex<Option<session::Closer>>,
}

/// What the stream thread (pipewire.rs) reports back: what is true of the stream, as
/// opposed to what was last asked of it. A request is only taken as done once the
/// stream thread has carried it out; one that fails is undone here, so the next need
/// asks again (after `RETRY_AFTER`, so a failing compositor isn't asked in a loop).
#[derive(Default)]
pub(crate) struct StreamStatus {
    /// Asked to run (it starts running) and not known to have failed to.
    active: AtomicBool,
    /// After a failure, nothing is asked again before this.
    retry_at: Mutex<Option<Instant>>,
    /// The frame size of the format the stream last negotiated.
    size: Mutex<Option<(u32, u32)>>,
}

const RETRY_AFTER: Duration = Duration::from_secs(2);

impl StreamStatus {
    pub(crate) fn new() -> Self {
        StreamStatus {
            active: AtomicBool::new(true),
            ..Default::default()
        }
    }

    /// The stream thread: `set_active(on)` failed, so the stream is still `!on`.
    pub(crate) fn active_failed(&self, on: bool) {
        self.active.store(!on, Ordering::Relaxed);
        *self.retry_at.lock() = Some(Instant::now() + RETRY_AFTER);
    }

    /// The stream thread: a format was negotiated.
    pub(crate) fn negotiated(&self, w: u32, h: u32) {
        *self.size.lock() = Some((w, h));
    }

    fn backing_off(&self) -> bool {
        let mut r = self.retry_at.lock();
        match *r {
            Some(t) if Instant::now() < t => true,
            Some(_) => {
                *r = None;
                false
            }
            None => false,
        }
    }
}

/// What the rest of voxl asks of the stream thread (pipewire.rs).
pub(crate) enum Control {
    /// pw_stream_set_active: pause (false) or resume (true).
    Active(bool),
}

impl Session {
    /// Opens the RemoteDesktop + ScreenCast session (see the module docs), waiting for
    /// the user to answer the consent dialog if one shows, and starts the stream.
    pub fn open(cfg: Config, hub: Arc<Hub>) -> Result<Arc<Self>, String> {
        // The restore token lets anyone who has it skip the consent dialog: never let the
        // Files panel (which serves $HOME by default) read, list or write where it is kept.
        if let Some(dir) = cfg.token_path.as_deref().and_then(|p| p.parent()) {
            crate::files::hide(dir.to_path_buf());
        }
        let frames = Arc::new(capture::FrameQueue::new()?);
        let opened = session::open(&cfg)?;
        let status = Arc::new(StreamStatus::new());
        let tx = pipewire::spawn(
            opened.pipewire,
            opened.stream.node_id,
            &cfg,
            frames.clone(),
            hub.clone(),
            status.clone(),
        )?;
        Ok(Arc::new(Session {
            hub,
            frames,
            stream: opened.stream,
            eis: Mutex::new(opened.eis),
            control: Box::new(move |c| tx.send(c).is_ok()),
            status,
            close: Mutex::new(Some(opened.close)),
        }))
    }

    /// A session fed by the test itself through `frames`, with no stream thread.
    #[cfg(test)]
    pub(crate) fn for_test(hub: Arc<Hub>) -> Arc<Self> {
        Arc::new(Session {
            hub,
            frames: Arc::new(capture::FrameQueue::new().unwrap()),
            stream: StreamInfo::default(),
            eis: Mutex::new(None),
            // Pause and resume "succeed"; nothing is streaming.
            control: Box::new(|_| true),
            status: Arc::new(StreamStatus::new()),
            close: Mutex::new(None),
        })
    }

    /// Resumes the stream if it was paused; true if a resume was asked for (the next
    /// frame then says `resumed`).
    pub(crate) fn resume(&self) -> bool {
        if self.status.active.load(Ordering::Relaxed) || self.status.backing_off() {
            return false;
        }
        log::info!("portal: resuming the screen cast stream");
        self.status.active.store(true, Ordering::Relaxed);
        if (self.control)(Control::Active(true)) {
            return true;
        }
        log::warn!("portal: can't resume the screen cast stream: its thread is gone");
        self.status.active_failed(true);
        false
    }

    /// The frame size the stream last negotiated, if it has.
    pub(crate) fn stream_size(&self) -> Option<(u32, u32)> {
        *self.status.size.lock()
    }

    /// Pauses the stream: the compositor stops rendering frames for it. True if a pause
    /// was asked for.
    pub(crate) fn pause(&self) -> bool {
        if !self.status.active.load(Ordering::Relaxed) || self.status.backing_off() {
            return false;
        }
        log::info!("portal: nothing needs frames; pausing the screen cast stream");
        self.status.active.store(false, Ordering::Relaxed);
        if (self.control)(Control::Active(false)) {
            return true;
        }
        self.status.active_failed(false);
        false
    }

    /// Ends the portal session (shutdown): the stream ending is then expected, not an
    /// error. Waits up to `timeout` for the portal to confirm; true if it did.
    pub(crate) fn close(&self, timeout: Duration) -> bool {
        let Some(close) = self.close.lock().take() else {
            return false;
        };
        self.frames.closing();
        close.close(timeout)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_lives_under_xdg_state_home() {
        let p = |s: Option<&str>, h: Option<&str>| {
            token_path(s.map(PathBuf::from), h.map(PathBuf::from))
                .map(|p| p.to_string_lossy().into_owned())
        };
        assert_eq!(
            p(Some("/s"), Some("/h")).as_deref(),
            Some("/s/voxl/portal-restore-token")
        );
        assert_eq!(
            p(None, Some("/h")).as_deref(),
            Some("/h/.local/state/voxl/portal-restore-token")
        );
        assert_eq!(
            p(Some("rel"), Some("/h")).as_deref(),
            Some("/h/.local/state/voxl/portal-restore-token")
        );
        assert_eq!(p(None, None), None);
    }
}
