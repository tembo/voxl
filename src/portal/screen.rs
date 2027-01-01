//! Dynamic resolution (--enable-resize) on the portal backend: the portal backend of
//! screen.rs.
//!
//! The portal can't change a monitor's mode, and voxl doesn't touch the user's monitors.
//! Instead, with --enable-resize, session.rs asks the ScreenCast portal for a *virtual*
//! source (SourceType VIRTUAL): on KDE that is a new virtual output, an extra screen
//! to the right of the user's monitors, created when the session starts (the "Remote
//! Control Requested" dialog, or the restore token, covers it) and removed when the
//! session ends or voxl dies. Viewers see and drive that screen, not the user's.
//!
//! Resizing it needs no portal call: KWin (6.x, OutputScreenCastSource::followsStreamSize)
//! offers a virtual output's stream at any size from 200x200 to 10000x10000 and resizes
//! the output to whatever size its consumer negotiates. So `resize` re-offers the
//! PipeWire format with only the new size (`super::Control::Size`); the stream
//! renegotiates (at once if it runs, at the next resume if it is paused), the output and
//! its libei region take the new size, and frames of the new size arrive (measured in a
//! nested KWin 6.8.3: the Format within 1 ms, the first frame within ~30 ms).
//! Its scale is --resize-scale (mod.rs, outputscale.rs): the stream stays in pixels and
//! input.rs maps them to the output's logical size, which libei reports after each
//! resize.
//!
//! A monitor stream can't follow: KWin offers only the monitor's own size, and asking for
//! another fails the stream ("no more input formats"). So `open` fails unless the session
//! streams a virtual output, and voxl logs "dynamic resolution unavailable".

use super::Session;
use crate::screen::fit;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Largest virtual output a viewer may ask for. KWin allows 10000x10000; this bounds the
/// encoder's work, as Xvfb's start size does on X11.
const MAX: (u32, u32) = (3840, 2160);

/// How long a size asked for counts as on its way: the same size isn't asked for again
/// meanwhile. After that, if the stream still has another size (the renegotiation
/// failed, or the compositor ignored it), asking again sends it again.
const IN_FLIGHT: Duration = Duration::from_secs(2);

pub struct Screen {
    session: Arc<Session>,
    max: (u32, u32),
    /// The size last asked for, and when.
    asked: Option<((u32, u32), Instant)>,
}

impl Screen {
    pub fn open(session: &Arc<Session>) -> Result<Self, String> {
        if !session.resizable() {
            return Err("the portal session streams a monitor, which can't be resized (a virtual output can: --enable-resize asks for one)".into());
        }
        Ok(Screen {
            session: session.clone(),
            max: MAX,
            asked: None,
        })
    }

    pub fn max(&self) -> (u32, u32) {
        self.max
    }

    pub fn resize(&mut self, w: u32, h: u32) -> Result<(), String> {
        let want = fit(w, h, self.max);
        // Done only once the stream has negotiated that size, not once it was asked for.
        if self.session.stream_size() == Some(want) {
            self.asked = None;
            return Ok(());
        }
        if self
            .asked
            .is_some_and(|(s, at)| s == want && at.elapsed() < IN_FLIGHT)
        {
            return Ok(());
        }
        // A frame of the old size may be waiting; the next capturer should start from
        // the new size instead of building once more for the old one.
        self.session.frames.drop_pending();
        if !self.session.request_size(want.0, want.1) {
            self.asked = None;
            return Err("the stream can't be resized".into());
        }
        log::info!("virtual screen: resizing to {}x{}", want.0, want.1);
        self.asked = Some((want, Instant::now()));
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::{capture::FrameQueue, Control, StreamInfo, StreamStatus};
    use super::*;
    use parking_lot::Mutex;

    type Sent = Arc<Mutex<Vec<(u32, u32)>>>;

    fn session(ok: bool) -> (Arc<Session>, Sent) {
        let sent = Arc::new(Mutex::new(Vec::new()));
        let log = sent.clone();
        let s = Session {
            hub: crate::hub::Hub::new(),
            frames: Arc::new(FrameQueue::new().unwrap()),
            stream: StreamInfo::default(),
            eis: Mutex::new(None),
            control: Box::new(move |c| {
                if let Control::Size(w, h) = c {
                    log.lock().push((w, h));
                }
                ok
            }),
            resizable: true,
            status: Arc::new(StreamStatus::new()),
            close: Mutex::new(None),
        };
        (Arc::new(s), sent)
    }

    #[test]
    fn a_size_counts_once_the_stream_has_it() {
        let (s, sent) = session(true);
        let mut scr = Screen::open(&s).unwrap();
        scr.resize(1280, 720).unwrap();
        // Asked for and on its way: not asked again.
        scr.resize(1280, 720).unwrap();
        assert_eq!(*sent.lock(), vec![(1280, 720)]);
        // The renegotiation failed (the stream kept its size): asking again sends again.
        scr.asked = scr.asked.map(|(w, _)| (w, Instant::now() - IN_FLIGHT));
        scr.resize(1280, 720).unwrap();
        assert_eq!(sent.lock().len(), 2);
        // Once the stream has the size, there is nothing to do.
        s.status.negotiated(1280, 720);
        scr.asked = None;
        scr.resize(1280, 720).unwrap();
        assert_eq!(sent.lock().len(), 2);
        // Another size is sent at once.
        scr.resize(1920, 1080).unwrap();
        assert_eq!(sent.lock().last(), Some(&(1920, 1080)));
        // The stream thread is gone: an error, and nothing recorded as asked.
        let (s, _) = session(false);
        let mut scr = Screen::open(&s).unwrap();
        assert!(scr.resize(1280, 720).is_err());
        assert!(scr.asked.is_none());
    }
}
