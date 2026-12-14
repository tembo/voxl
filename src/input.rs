//! Input from viewers into the desktop, through the backend (backend.rs): XTEST on an
//! X11 display (input_x11.rs), or in a build with the experimental portal backend, libei
//! (portal/input.rs).
//!
//! server.rs turns the client's commands (web/src/protocol.ts) into `InputEvent`s and
//! sends them to the input thread `spawn` starts, in order, on one channel. The thread
//! owns all held state: `ReleaseAll` (sent when any viewer disconnects or its window
//! loses focus) and `Shutdown` must release every key and button it holds.

use crate::backend::Backend;
use std::sync::mpsc;

pub enum InputEvent {
    /// Absolute pointer position in desktop pixels (0..width, 0..height of the capture).
    Move {
        x: i32,
        y: i32,
    },
    /// X button numbers: 1 left, 2 middle, 3 right, 8 back, 9 forward.
    Button {
        button: u8,
        down: bool,
    },
    /// Wheel ticks: positive dy scrolls down, positive dx scrolls right.
    Scroll {
        dx: i32,
        dy: i32,
    },
    /// Precise scroll in desktop pixels (trackpads, smooth wheels).
    ScrollPx {
        dx: f64,
        dy: f64,
    },
    /// An X keysym (what the key types under the viewer's layout, not where it is):
    /// Latin-1 directly, other Unicode as 0x01000000 + code point, and the X function
    /// and modifier keysyms (0xff08 BackSpace, 0xffe1 Shift_L, ...).
    Key {
        keysym: u32,
        down: bool,
    },
    /// Remote clipboard update, ordered with the key events around it.
    Clipboard(crate::desktop::ClipContent),
    ReleaseAll,
    /// Undo keymap changes before exit.
    Shutdown,
}

/// Starts the input thread for `backend`; `clipboard` sets the desktop's clipboard
/// for `InputEvent::Clipboard`.
pub fn spawn(
    backend: &Backend,
    clipboard: Option<crate::desktop::ClipboardHandle>,
    px_per_notch: f64,
) -> Result<mpsc::Sender<InputEvent>, String> {
    match backend {
        Backend::X11 { display } => {
            crate::input_x11::spawn(display.clone(), clipboard, px_per_notch)
        }
        #[cfg(feature = "portal")]
        Backend::Portal(session) => crate::portal::input::spawn(session, clipboard, px_per_notch),
    }
}
