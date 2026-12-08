//! The desktop a Linux voxl streams: an X11 display ($DISPLAY, else --display), usually
//! an Xvfb sandbox. Capture (capture_x11.rs), input (input_x11.rs), cursor and clipboard
//! (desktop_x11.rs) and resizing (screen_x11.rs) dispatch on it.

/// The selected backend, shared by everything that touches the desktop.
#[derive(Clone)]
pub enum Backend {
    X11 { display: Option<String> },
}

impl Backend {
    /// The X11 display to connect to (None: the default).
    pub fn x11_display(&self) -> Option<&str> {
        match self {
            Backend::X11 { display } => display.as_deref(),
        }
    }
}
