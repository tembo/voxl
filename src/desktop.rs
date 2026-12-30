//! Cursor shape and two-way clipboard sync with the desktop, through the backend
//! (backend.rs): an X11 display (desktop_x11.rs: XFixes cursor, CLIPBOARD selection), or
//! in a build with the experimental portal backend, a Wayland session (the compositor's
//! data-control protocol, portal/clipboard.rs; the cursor comes with the video stream,
//! portal/pipewire.rs). Both hand desktop selections to `publish`, cursors to
//! `publish_cursor`.

use crate::backend::Backend;
use crate::hub::{Hub, Out};
use bytes::Bytes;
use std::sync::Arc;

/// Clipboard contents exchanged with clients.
pub enum ClipContent {
    Text(String),
    /// PNG bytes.
    Image(Vec<u8>),
}

/// --enable-clipboard: which way the clipboard is synced.
pub struct ClipboardMode {
    pub to_server: bool,
    pub to_client: bool,
}

/// Sets the desktop's clipboard and returns once it is in effect, so a paste shortcut
/// injected right afterwards (by the input thread, which calls this in order with the
/// keys around it) sees the new contents.
#[derive(Clone)]
pub enum ClipboardHandle {
    X11(crate::desktop_x11::ClipboardHandle),
    #[cfg(feature = "portal")]
    Portal(crate::portal::clipboard::ClipboardHandle),
}

impl ClipboardHandle {
    pub fn set_blocking(&self, content: ClipContent) {
        match self {
            ClipboardHandle::X11(h) => h.set_blocking(content),
            #[cfg(feature = "portal")]
            ClipboardHandle::Portal(h) => h.set_blocking(content),
        }
    }
}

/// Starts cursor tracking and clipboard sync. Desktop clipboard changes go to clients
/// as `{"t":"clip","d":text}` (remembered in `hub.last_clipboard`) or a 0x04 + PNG
/// message; cursor shapes as `publish_cursor` messages.
pub fn spawn(
    backend: &Backend,
    hub: Arc<Hub>,
    mode: ClipboardMode,
) -> Result<ClipboardHandle, String> {
    match backend {
        Backend::X11 { display } => {
            crate::desktop_x11::spawn(display.clone(), hub, mode).map(ClipboardHandle::X11)
        }
        #[cfg(feature = "portal")]
        Backend::Portal(_) => {
            crate::portal::clipboard::spawn(hub, mode).map(ClipboardHandle::Portal)
        }
    }
}

/// Largest image moved through the clipboard (X requests are capped near 16 MiB).
pub const MAX_IMAGE: usize = 15 << 20;

pub fn hash(data: &[u8]) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    data.hash(&mut h);
    h.finish()
}

/// Sends a new desktop selection to clients: text as `{"t":"clip","d":...}` unless it
/// equals `hub.last_clipboard`, a PNG (`png`) as 0x04 + bytes unless its hash is
/// `last_image`.
pub fn publish(hub: &Hub, png: bool, data: Vec<u8>, last_image: &mut Option<u64>) {
    if png {
        if data.is_empty() || data.len() > MAX_IMAGE {
            return;
        }
        let h = hash(&data);
        if *last_image == Some(h) {
            return;
        }
        *last_image = Some(h);
        let mut msg = Vec::with_capacity(data.len() + 1);
        msg.push(0x04);
        msg.extend_from_slice(&data);
        let b = Bytes::from(msg);
        hub.broadcast(|| Out::Bin(b.clone()));
        return;
    }
    let Ok(text) = String::from_utf8(data) else {
        return;
    };
    if text.is_empty() {
        return;
    }
    {
        let mut last = hub.last_clipboard.lock();
        if last.as_deref() == Some(text.as_str()) {
            return;
        }
        *last = Some(text.clone());
    }
    let msg = serde_json::json!({"t": "clip", "d": text}).to_string();
    hub.broadcast(|| Out::Text(msg.clone()));
}

/// A cursor image for clients, which draw the cursor themselves.
pub struct Cursor {
    pub width: u16,
    pub height: u16,
    pub xhot: u16,
    pub yhot: u16,
    /// Changes with the shape; clients cache by it.
    pub serial: u32,
    /// Straight (not premultiplied) RGBA, `width * height * 4` bytes.
    pub rgba: Vec<u8>,
}

/// Sends a cursor shape to every client and keeps it for new ones: type 0x03, a zero
/// byte, then width, height, hotspot x and y (u16) and serial (u32), big-endian, then
/// the RGBA pixels.
pub fn publish_cursor(hub: &Hub, c: &Cursor) {
    let mut msg = Vec::with_capacity(14 + c.rgba.len());
    msg.push(0x03);
    msg.push(0);
    msg.extend_from_slice(&c.width.to_be_bytes());
    msg.extend_from_slice(&c.height.to_be_bytes());
    msg.extend_from_slice(&c.xhot.to_be_bytes());
    msg.extend_from_slice(&c.yhot.to_be_bytes());
    msg.extend_from_slice(&c.serial.to_be_bytes());
    msg.extend_from_slice(&c.rgba);
    let b = Bytes::from(msg);
    *hub.cursor.lock() = Some(b.clone());
    hub.broadcast(|| Out::Bin(b.clone()));
}
