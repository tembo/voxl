//! The experimental portal backend (cargo feature `portal`, --backend portal): a Linux
//! desktop running a Wayland session, through the XDG desktop portal.
//!
//! One ScreenCast session, opened once at startup (`Session::open`): the user grants it
//! once (a dialog, unless the restore token from an earlier grant is accepted). Viewers
//! watch the desktop; their input goes nowhere.
//!
//! 1. org.freedesktop.portal.ScreenCast: CreateSession, SelectSources (a monitor;
//!    persist_mode 2 with the restore token kept from the last run; cursor_mode
//!    METADATA so clients draw the cursor as they do on X11, EMBEDDED with
//!    --show-cursor), Start. Start may answer with a new token (the portal
//!    spec lets a portal make each one single-use; KDE hands back the same one), which
//!    is saved over the old one (session.rs).
//! 2. ScreenCast.OpenPipeWireRemote: a PipeWire fd and the stream's node id. A thread
//!    runs the PipeWire loop, negotiates BGRx/BGRA over shared memory (what convert.rs
//!    reads), copies each buffer out and pushes it to `Session::frames` with the
//!    buffer's damage rectangles, and publishes the cursor bitmaps (pipewire.rs).
//!
//! When the session ends (the user revokes it, the portal closes it, the stream fails)
//! voxl logs why and exits, as it does when an X server goes away.
//!
//! To try voxl without touching the desktop, run it in a nested compositor
//! (`kwin_wayland --virtual` with its own D-Bus, PipeWire and portal).

pub mod capture;
mod pipewire;
pub mod select;
mod session;

use crate::hub::Hub;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

/// Settings for the portal session.
pub struct Config {
    /// --framerate: the stream is asked not to deliver frames faster than this.
    pub fps: u32,
    /// --show-cursor (default: on with --read-only, as on macOS): the compositor draws
    /// the cursor into the video instead of sending its shape for clients to draw.
    pub embed_cursor: bool,
    /// Where the restore token is kept: $XDG_STATE_HOME/voxl/portal-restore-token.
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
            token_path: token_path(
                std::env::var_os("XDG_STATE_HOME").map(PathBuf::from),
                std::env::var_os("HOME").map(PathBuf::from),
            ),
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

/// The ScreenCast stream as the portal described it.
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

/// The portal session: the stream capture reads.
pub struct Session {
    /// Frames from the ScreenCast stream, for capture.rs.
    pub(crate) frames: Arc<capture::FrameQueue>,
}

impl Session {
    /// Opens the ScreenCast session (see the module docs), waiting for the user to answer
    /// the consent dialog if one shows, and starts the stream.
    pub fn open(cfg: Config, hub: Arc<Hub>) -> Result<Arc<Self>, String> {
        // The restore token lets anyone who has it skip the consent dialog: never let the
        // Files panel (which serves $HOME by default) read, list or write where it is kept.
        if let Some(dir) = cfg.token_path.as_deref().and_then(|p| p.parent()) {
            crate::files::hide(dir.to_path_buf());
        }
        let frames = Arc::new(capture::FrameQueue::new()?);
        let opened = session::open(&cfg)?;
        pipewire::spawn(
            opened.pipewire,
            opened.stream.node_id,
            &cfg,
            frames.clone(),
            hub,
        )?;
        Ok(Arc::new(Session { frames }))
    }

    /// A session fed by the test itself through `frames`, with no stream thread.
    #[cfg(test)]
    pub(crate) fn for_test() -> Arc<Self> {
        Arc::new(Session {
            frames: Arc::new(capture::FrameQueue::new().unwrap()),
        })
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
