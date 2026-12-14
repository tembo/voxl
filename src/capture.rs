//! Linux screen capture, from the desktop backend (backend.rs): an X11 display
//! (capture_x11.rs: XDamage + MIT-SHM, or Xvfb's framebuffer in place), or in a build
//! with the experimental portal backend, a PipeWire stream (portal/capture.rs).
//!
//! video.rs drives a `Capturer` the same way on every platform (mac/capture.rs and
//! win/capture.rs have the same methods): it waits on `fd()`, calls `pump()` to take in
//! damage, `take_damage()`/`take_mb_map()` for what changed, `grab()` to bring that
//! band of the frame up to date, `convert()` to turn rows into I420, and `snapshot()`
//! for /screenshot. `needs_rebuild()` ends the capture loop when the desktop changes
//! size; the pipeline is then rebuilt with a new `Capturer` (`new` is called again).

use crate::backend::Backend;
use std::ops::{Deref, DerefMut};
use std::os::fd::BorrowedFd;
use std::time::Instant;

pub static DAMAGE_EVENTS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Rows [y0, y1) of the screen.
#[derive(Clone, Copy, Debug)]
pub struct Band {
    pub y0: u32,
    pub y1: u32,
}

/// What every backend keeps for the video thread, which reads and writes these fields
/// directly (as it does on macOS and Windows).
pub struct CaptureState {
    pub width: u32,
    pub height: u32,
    /// Damage arrived since the last `take_damage` (or a full grab is wanted).
    pub damaged: bool,
    /// When the first damage since the last take arrived.
    pub damaged_at: Option<Instant>,
    /// Areas (x0, y0, x1, y1) changed since the video thread last took them, for `/wait`.
    pub changes: Vec<(u32, u32, u32, u32)>,
}

impl CaptureState {
    pub fn new(width: u32, height: u32) -> Self {
        CaptureState {
            width,
            height,
            damaged: true,
            damaged_at: None,
            changes: Vec::new(),
        }
    }
}

pub enum Capturer {
    X11(Box<crate::capture_x11::Capturer>),
    #[cfg(feature = "portal")]
    Portal(Box<crate::portal::capture::Capturer>),
}

macro_rules! delegate {
    ($self:ident, $method:ident $(, $arg:expr)*) => {
        match $self {
            Capturer::X11(c) => c.$method($($arg),*),
            #[cfg(feature = "portal")]
            Capturer::Portal(c) => c.$method($($arg),*),
        }
    };
}

impl Deref for Capturer {
    type Target = CaptureState;
    fn deref(&self) -> &CaptureState {
        match self {
            Capturer::X11(c) => &c.state,
            #[cfg(feature = "portal")]
            Capturer::Portal(c) => &c.state,
        }
    }
}

impl DerefMut for Capturer {
    fn deref_mut(&mut self) -> &mut CaptureState {
        match self {
            Capturer::X11(c) => &mut c.state,
            #[cfg(feature = "portal")]
            Capturer::Portal(c) => &mut c.state,
        }
    }
}

impl Capturer {
    pub fn new(backend: &Backend) -> Result<Self, String> {
        match backend {
            Backend::X11 { display } => crate::capture_x11::Capturer::new(display.as_deref())
                .map(|c| Self::X11(Box::new(c))),
            #[cfg(feature = "portal")]
            Backend::Portal(session) => {
                crate::portal::capture::Capturer::new(session).map(|c| Self::Portal(Box::new(c)))
            }
        }
    }

    /// Readable when `pump` has something to take in.
    pub fn fd(&self) -> BorrowedFd<'_> {
        delegate!(self, fd)
    }

    /// Takes in what the backend reported (damage, resizes) without blocking.
    pub fn pump(&mut self) -> Result<(), String> {
        delegate!(self, pump)
    }

    /// Takes the accumulated damage as a band of rows (aligned to even rows).
    pub fn take_damage(&mut self) -> Result<Option<Band>, String> {
        delegate!(self, take_damage)
    }

    /// Takes the dirty-macroblock map accumulated with the current damage.
    pub fn take_mb_map(&mut self) -> Vec<u8> {
        delegate!(self, take_mb_map)
    }

    pub fn full(&self) -> Band {
        Band {
            y0: 0,
            y1: self.height,
        }
    }

    /// Brings `band` of the frame `convert` reads up to date.
    pub fn grab(&mut self, band: Band) -> Result<(), String> {
        delegate!(self, grab, band)
    }

    /// Converts rows [y0, y1) of the current frame into `dst`.
    pub fn convert(&self, dst: &mut crate::convert::I420, y0: usize, y1: usize, threads: usize) {
        delegate!(self, convert, dst, y0, y1, threads)
    }

    /// The whole current frame as packed BGRX (`width * 4` bytes per row), with the
    /// damage for exactly these pixels taken into `changes`.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, String> {
        delegate!(self, snapshot)
    }

    /// The current frame as BGRX pixels and their stride (debug marker probe).
    pub fn bgrx(&self) -> Option<(&[u8], usize)> {
        delegate!(self, bgrx)
    }

    /// Whether anything needs frames (a viewer, a recording, a screenshot, a `/wait`); the
    /// portal pauses its stream while nothing has for a while. X11 has nothing to pause.
    #[cfg(feature = "portal")]
    pub fn set_wanted(&mut self, wanted: bool) {
        if let Capturer::Portal(c) = self {
            c.set_wanted(wanted);
        }
    }

    /// Whether the frame `snapshot` and `convert` read is the desktop as it is. The
    /// portal's is not from the moment its stream pauses until the first frame after it
    /// resumes; X11's always is.
    #[cfg(feature = "portal")]
    pub fn current(&self) -> bool {
        match self {
            Capturer::X11(_) => true,
            Capturer::Portal(c) => c.current(),
        }
    }

    /// The portal's stream was just resumed and its first frame is due: a new viewer's
    /// keyframe should wait for it (bounded; see portal/capture.rs).
    #[cfg(feature = "portal")]
    pub fn catching_up(&self) -> bool {
        match self {
            Capturer::X11(_) => false,
            Capturer::Portal(c) => c.catching_up(),
        }
    }

    /// The desktop changed size: end the capture loop so the pipeline is rebuilt.
    pub fn needs_rebuild(&self) -> bool {
        delegate!(self, needs_rebuild)
    }

    /// After a capture error: whether it came from a resize racing the capture.
    pub fn geometry_changed(&self) -> bool {
        delegate!(self, geometry_changed)
    }
}
