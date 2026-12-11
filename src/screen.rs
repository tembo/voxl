//! Dynamic resolution (--enable-resize): the desktop takes the size of the viewer's
//! window instead of being scaled down into it, through the backend (backend.rs): RandR
//! on an X11 display (screen_x11.rs), or in a build with the experimental portal backend,
//! a virtual output (portal/screen.rs).
//!
//! The video thread (video.rs) applies a client's request between pipelines: it ends
//! the capture, calls `resize`, and builds a new capturer at the new size.

use crate::backend::Backend;

/// Smallest desktop a client may ask for.
pub const MIN: (u32, u32) = (640, 480);

/// A size the screen can take: within [MIN, max], width a multiple of 8 and height
/// even (4:2:0 video), rounding down. Where the screen's maximum is below MIN (an
/// Xvfb started at 800x450), that side stays at the maximum.
pub fn fit(w: u32, h: u32, max: (u32, u32)) -> (u32, u32) {
    // clamp panics when min > max, and with panic = "abort" any viewer's resize
    // request would take the whole server down.
    (
        w.clamp(MIN.0.min(max.0), max.0) & !7,
        h.clamp(MIN.1.min(max.1), max.1) & !1,
    )
}

pub enum Screen {
    X11(Box<crate::screen_x11::Screen>),
    #[cfg(feature = "portal")]
    Portal(crate::portal::screen::Screen),
}

impl Screen {
    pub fn open(backend: &Backend) -> Result<Self, String> {
        match backend {
            Backend::X11 { display } => crate::screen_x11::Screen::open(display.as_deref())
                .map(|s| Screen::X11(Box::new(s))),
            #[cfg(feature = "portal")]
            Backend::Portal(session) => {
                crate::portal::screen::Screen::open(session).map(Screen::Portal)
            }
        }
    }

    /// Largest size a client may ask for.
    pub fn max(&self) -> (u32, u32) {
        match self {
            Screen::X11(s) => s.max(),
            #[cfg(feature = "portal")]
            Screen::Portal(s) => s.max(),
        }
    }

    /// Resizes the desktop to `fit(w, h, max)`; Ok without change if it is that size.
    pub fn resize(&mut self, w: u32, h: u32) -> Result<(), String> {
        match self {
            Screen::X11(s) => s.resize(w, h),
            #[cfg(feature = "portal")]
            Screen::Portal(s) => s.resize(w, h),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fit_stays_within_min_and_max() {
        let max = (2560, 1600);
        assert_eq!(fit(1921, 1081, max), (1920, 1080));
        assert_eq!(fit(100, 100, max), MIN);
        assert_eq!(fit(9999, 9999, max), max);
    }

    #[test]
    fn fit_handles_a_screen_smaller_than_min() {
        assert_eq!(fit(1920, 1080, (800, 450)), (800, 450));
        assert_eq!(fit(100, 100, (800, 450)), (640, 450));
        assert_eq!(fit(1920, 1080, (600, 400)), (600, 400));
    }
}
