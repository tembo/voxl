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
//!    ScreenCast.SelectSources on the same session (the whole workspace; one stream per
//!    monitor with --display, to pick one; a virtual output with --enable-resize, see
//!    screen.rs; cursor_mode METADATA so clients draw the cursor as they do on X11,
//!    EMBEDDED with --show-cursor), Start. Start may answer with a new token (the portal
//!    spec lets a portal make each one single-use; KDE hands back the same one), which
//!    is saved over the old one (session.rs).
//! 2. ScreenCast.OpenPipeWireRemote: a PipeWire fd and the stream's node id. A thread
//!    runs the PipeWire loop, negotiates BGRx/BGRA over shared memory (what convert.rs
//!    reads), copies each buffer out and pushes it to `Session::frames` with the
//!    buffer's damage rectangles, and publishes the cursor bitmaps (pipewire.rs). One
//!    channel (`Control`) pauses, resumes and resizes it.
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
mod outputscale;
mod pipewire;
#[cfg(feature = "pulseaudio")]
mod pulse;
pub mod screen;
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
    /// --enable-resize (and not --read-only): stream a virtual output that follows the
    /// viewer's window (screen.rs) instead of the user's monitors.
    pub virtual_output: bool,
    /// --resize-scale: the virtual output's scale (desktop pixels per logical pixel), so
    /// apps on it are drawn as big as in the viewer's window.
    pub virtual_scale: f64,
    /// Which monitor to stream (`monitor_flag`); None streams the whole workspace.
    pub monitor: Option<String>,
}

/// The monitor to stream, from --display: a connector name ("DP-1", any case) or an
/// index counting from the left (0 first), which session.rs `select_stream` resolves;
/// None (no --display, or empty) streams the whole workspace. (--display also makes
/// `auto` pick X11, select.rs.)
fn monitor_flag(a: &HashMap<String, String>) -> Option<String> {
    a.get("display")
        .map(|d| d.trim())
        .filter(|d| !d.is_empty())
        .map(str::to_string)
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
            virtual_output: crate::truthy(a.get("enable-resize"), false) && !read_only,
            // As lib.rs reads it for the viewers' `resize.scale`, so the two agree.
            virtual_scale: crate::range_max(a.get("resize-scale"), 1.5),
            monitor: monitor_flag(a),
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
    /// A virtual output (source_type VIRTUAL): its size follows the stream (screen.rs).
    pub virtual_output: bool,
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
    /// The one way to steer the stream thread (pipewire.rs): pause, resume, and ask for
    /// a size. False if the stream thread is gone.
    control: Box<dyn Fn(Control) -> bool + Send + Sync>,
    /// The stream is a virtual output, whose size follows the stream (screen.rs).
    resizable: bool,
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

/// What the rest of voxl asks of the stream thread (pipewire.rs), in order, on one
/// channel: a size asked for while the stream is paused applies when it resumes.
pub(crate) enum Control {
    /// pw_stream_set_active: pause (false) or resume (true).
    Active(bool),
    /// Ask the producer for frames of exactly this size. On KDE a virtual output (a
    /// ScreenCast source of type VIRTUAL) follows the size its consumer negotiates
    /// (KWin's OutputScreenCastSource::followsStreamSize), so this resizes it; a monitor
    /// stream offers only its own size and would fail ("no more input formats"), so
    /// only a resizable session sends it (`Session::request_size`). While the stream is
    /// paused the renegotiation waits for the next resume.
    Size(u32, u32),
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
        if cfg.virtual_output {
            log::warn!(
                "--enable-resize: voxl is adding a virtual screen to the right of your \
                 monitors for viewers to use (it has no panel, and your mouse can move onto \
                 it); it goes away when voxl exits"
            );
        }
        if cfg.monitor.is_some() && (cfg.virtual_output || cfg.read_only) {
            log::warn!(
                "--display picks a monitor only for remote control without --enable-resize; ignored"
            );
        }
        let opened = session::open(&cfg)?;
        let resizable = opened.stream.virtual_output;
        if resizable {
            set_virtual_scale(&opened.stream, cfg.virtual_scale);
        }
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
            resizable,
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
            resizable: false,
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

    /// Whether the streamed source can be resized (a virtual output).
    pub(crate) fn resizable(&self) -> bool {
        self.resizable
    }

    /// Asks for frames of `w`x`h`; the virtual output takes that size when the stream
    /// renegotiates (at once, or at the next resume if it is paused). False if the
    /// request couldn't be sent.
    pub(crate) fn request_size(&self, w: u32, h: u32) -> bool {
        self.resizable && (self.control)(Control::Size(w, h))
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

/// Gives the virtual output the --resize-scale (KDE output management, outputscale.rs),
/// so apps on it are drawn at that scale: the stream stays in pixels, the output's logical
/// size (and its libei region) becomes pixels / scale, and input.rs maps between them.
fn set_virtual_scale(stream: &StreamInfo, scale: f64) {
    let Some(name) = stream.mapping_id.as_deref() else {
        log::info!(
            "virtual screen: the portal didn't name it; its scale stays as the compositor set it"
        );
        return;
    };
    match outputscale::set_scale(name, scale) {
        Ok(()) => log::info!("virtual screen {name}: scale {scale} (--resize-scale)"),
        Err(e) => log::info!("virtual screen {name}: scale left as is ({e})"),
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
