//! The desktop a Linux voxl streams: an X11 display ($DISPLAY, else --display), usually
//! an Xvfb sandbox. Capture (capture_x11.rs), input (input_x11.rs), cursor and clipboard
//! (desktop_x11.rs) and resizing (screen_x11.rs) dispatch on it, as rounded corners
//! (corners.rs) and dropping files into apps (xdnd.rs) check it.
//!
//! A build with the experimental `portal` cargo feature can stream a Wayland session
//! through the XDG desktop portal instead (portal/, --backend; see portal/select.rs). On
//! that backend rounded corners and dropping files into apps, which need X11, are off.

use std::collections::HashMap;
use std::sync::Arc;

/// The selected backend, shared by everything that touches the desktop.
#[derive(Clone)]
pub enum Backend {
    X11 {
        display: Option<String>,
    },
    /// One portal session for capture, input and clipboard (the user grants it once).
    #[cfg(feature = "portal")]
    Portal(Arc<crate::portal::Session>),
}

impl Backend {
    /// The X11 display `display`, unless this build has the portal backend and the flags
    /// and the environment pick it.
    pub fn open(
        a: &HashMap<String, String>,
        display: Option<String>,
        hub: Arc<crate::hub::Hub>,
    ) -> Result<Self, String> {
        #[cfg(feature = "portal")]
        if crate::portal::select::wanted(a, display.clone())? {
            log::info!("desktop backend: portal (experimental)");
            let session = crate::portal::Session::open(crate::portal::Config::from_args(a), hub)?;
            return Ok(Backend::Portal(session));
        }
        #[cfg(not(feature = "portal"))]
        let _ = (a, hub);
        Ok(Backend::X11 { display })
    }

    /// The X11 display to connect to (None: the default). None on the portal backend
    /// too, which has none: check `is_x11` first.
    pub fn x11_display(&self) -> Option<&str> {
        match self {
            Backend::X11 { display } => display.as_deref(),
            #[cfg(feature = "portal")]
            Backend::Portal(_) => None,
        }
    }

    pub fn is_x11(&self) -> bool {
        matches!(self, Backend::X11 { .. })
    }
}
