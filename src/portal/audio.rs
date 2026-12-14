//! Desktop audio on the portal backend, without --audio-device-name: a voxl sandbox's
//! `output.monitor` if the desktop has one, else the default output's monitor.
//!
//! The sound server resolves `@DEFAULT_MONITOR@` once, when the stream connects
//! (pipewire-pulse pins the stream to that sink), so audio.rs reconnects when
//! `DefaultOutput::changed` says the default output is another one.

use super::pulse::Pulse;
use std::sync::atomic::{AtomicBool, Ordering};

/// The monitor of a voxl sandbox's "output" sink.
const SANDBOX_MONITOR: &str = "output.monitor";

/// The source to capture from now, and for the default output's monitor, what to watch.
pub fn source() -> (String, Option<DefaultOutput>) {
    static ANNOUNCED: AtomicBool = AtomicBool::new(false);
    // Can't ask (no server yet?): try the sandbox name.
    let Ok(mut ctl) = Pulse::connect() else {
        return (SANDBOX_MONITOR.into(), None);
    };
    if ctl.source_exists(SANDBOX_MONITOR).unwrap_or(true) {
        return (SANDBOX_MONITOR.into(), None);
    }
    let server = ctl.server().ok();
    if !ANNOUNCED.swap(true, Ordering::Relaxed) {
        log::info!(
            "audio: no {SANDBOX_MONITOR} here, so streaming the default output ({})",
            server.as_ref().map_or("?", |s| s.default_sink.as_str())
        );
    }
    let watch = server.map(|s| DefaultOutput {
        ctl: Some(ctl),
        sink: s.default_sink,
    });
    ("@DEFAULT_MONITOR@".into(), watch)
}

/// The default output a `@DEFAULT_MONITOR@` stream was connected to.
pub struct DefaultOutput {
    /// None once the sound server couldn't answer: then nothing is watched.
    ctl: Option<Pulse>,
    sink: String,
}

impl DefaultOutput {
    /// Whether the default output is now another one (logged).
    pub fn changed(&mut self) -> bool {
        let Some(ctl) = &mut self.ctl else {
            return false;
        };
        match ctl.server() {
            Ok(now) if now.default_sink != self.sink => {
                log::info!("audio: default output is now {}", now.default_sink);
                true
            }
            Ok(_) => false,
            Err(_) => {
                self.ctl = None;
                false
            }
        }
    }
}
