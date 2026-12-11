//! Input through libei (RemoteDesktop.ConnectToEIS): the portal backend of input.rs.
//!
//! The input thread gets the same `InputEvent`s as on X11, in order, and:
//! - Move: absolute pointer motion. libei wants positions in the compositor's logical
//!   coordinates, inside a region of the absolute pointer device: the region whose
//!   mapping_id (else position) matches the stream's, or for KDE's whole-workspace
//!   stream the bounding box of all of them (`pick_region`, `Region::map`).
//! - Button: X button numbers -> evdev button codes (`button_code`).
//! - ScrollPx (what the web client sends, in desktop pixels) and Scroll (wheel ticks):
//!   discrete scroll in 120ths of a notch, `px_per_notch` desktop pixels to the notch,
//!   which is what the X11 backend's smooth scrolling sends too.
//! - Key: the client sends X keysyms (what the key types in the viewer's layout), and
//!   libei wants evdev keycodes. Function, navigation and modifier keys have fixed
//!   codes (`named_keycode`). Characters are looked up in the compositor's keymap
//!   (xkb.rs) for a key and level, pressing or lifting Shift and AltGr around the key
//!   as input_x11.rs does with Shift. There are no spare keycodes to remap on Wayland,
//!   so keysyms the layout lacks go through libei's text interface if the compositor
//!   offers it, and are otherwise dropped (logged once each). The portal's Notify*
//!   methods are no way around it: they return errors once a session uses EIS.
//! - Clipboard: `clipboard.set_blocking` in order with the keys around it.
//! - ReleaseAll (any viewer disconnecting or its window losing focus) and Shutdown:
//!   release every key and button still down (`Held`). Shutdown then waits (briefly)
//!   for the compositor to confirm, closes the portal session and ends the thread.
//!
//! Each key and button is released on the device that took its press. When the
//! compositor pauses, removes or replaces a device (KWin replaces the absolute pointer
//! whenever the virtual output is resized), what was down on it is let go by the
//! compositor: `Held` forgets the device (nothing is released to another one), held
//! modifiers are pressed again on the keyboard there is now, so Ctrl or Shift still
//! applies, and a held button or key stays up until the viewer presses it again (a
//! drag in progress ends; pressing it again could click on something).
//!
//! As on X11, consecutive moves are coalesced to the latest.

use super::eis::Ei;
use super::xkb::{ISO_LEVEL3_SHIFT, SHIFT_L};
use super::Session;
use crate::input::InputEvent;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{mpsc, Arc};
use std::time::Duration;

/// Which device took a press, so its release goes to the same one. eis.rs numbers the
/// devices and never reuses a number: a device the compositor replaces gets a new one.
pub type DevId = u64;

pub fn spawn(
    session: &Arc<Session>,
    clipboard: Option<crate::desktop::ClipboardHandle>,
    px_per_notch: f64,
) -> Result<mpsc::Sender<InputEvent>, String> {
    let Some(fd) = session.eis.lock().take() else {
        // No input connection: a --read-only (screen sharing) session, or one the user
        // granted no input devices (session.rs logs that). Viewers' input goes nowhere.
        return Ok(mpsc::channel().0);
    };
    let session = session.clone();
    let px_per_notch = px_per_notch.max(1.0);
    let (tx, rx) = mpsc::channel::<InputEvent>();
    let (ready_tx, ready_rx) = mpsc::channel::<Result<(), String>>();
    // reis's event converter isn't Send: the connection lives on the input thread.
    std::thread::Builder::new()
        .name("input".into())
        .spawn(move || {
            let mut ei = match Ei::connect(fd, Duration::from_secs(5)) {
                Ok(ei) => ei,
                Err(e) => {
                    let _ = ready_tx.send(Err(e));
                    return;
                }
            };
            if !ei.dispatch_until(Duration::from_secs(5), |e| e.ready()) {
                log::warn!(
                    "portal input: the compositor hasn't offered a pointer and a keyboard yet"
                );
            }
            if ei.keymap.is_none() {
                log::warn!(
                    "portal input: no keymap from the compositor; only named keys can be typed"
                );
            }
            let _ = ready_tx.send(Ok(()));
            let inj = Injector {
                seen_generation: ei.generation,
                ei,
                session,
                clipboard,
                px_per_notch,
                held: Held::default(),
                scroll_acc: (0.0, 0.0),
                warned: BTreeSet::new(),
                region: None,
                unmapped_warned: false,
            };
            run(inj, rx);
        })
        .map_err(|e| e.to_string())?;
    ready_rx
        .recv()
        .map_err(|_| "portal input: the input thread ended".to_string())??;
    Ok(tx)
}

fn run(mut inj: Injector, rx: mpsc::Receiver<InputEvent>) {
    loop {
        let first = match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(ev) => Some(ev),
            Err(mpsc::RecvTimeoutError::Timeout) => None,
            Err(mpsc::RecvTimeoutError::Disconnected) => return,
        };
        // Device changes, keymap and modifier updates, pings.
        inj.ei.dispatch();
        if let Some(why) = inj.ei.disconnected.take() {
            log::error!("portal input: the compositor ended the input connection ({why}); viewers can no longer control the desktop");
            // Keep draining so senders don't pile up; nothing more can be sent, but a
            // shutdown still closes the session.
            while let Ok(ev) = rx.recv() {
                if matches!(ev, InputEvent::Shutdown) {
                    inj.session.close(Duration::from_millis(150));
                    return;
                }
            }
            return;
        }
        inj.reconcile();
        let Some(first) = first else { continue };
        let mut pending_move: Option<(i32, i32)> = None;
        let mut shutdown = false;
        let mut handle = |inj: &mut Injector, ev: InputEvent| match ev {
            InputEvent::Move { x, y } => pending_move = Some((x, y)),
            // Nothing after it is applied.
            InputEvent::Shutdown => {
                pending_move = None;
                shutdown = true;
            }
            _ if shutdown => {}
            other => {
                if let Some((x, y)) = pending_move.take() {
                    inj.handle(InputEvent::Move { x, y });
                }
                inj.handle(other);
            }
        };
        handle(&mut inj, first);
        while let Ok(ev) = rx.try_recv() {
            handle(&mut inj, ev);
        }
        if let Some((x, y)) = pending_move {
            inj.handle(InputEvent::Move { x, y });
        }
        if shutdown {
            inj.shutdown();
            return;
        }
        inj.ei.flush();
    }
}

struct Injector {
    ei: Ei,
    session: Arc<Session>,
    clipboard: Option<crate::desktop::ClipboardHandle>,
    px_per_notch: f64,
    held: Held,
    /// The device generation `held` was last reconciled with.
    seen_generation: u32,
    /// Scroll not yet sent, in 120ths of a notch.
    scroll_acc: (f64, f64),
    /// Keysyms already reported as untypeable.
    warned: BTreeSet<u32>,
    /// The pointer mapping, for (device generation, stream size).
    region: Option<((u32, u32, u32), Region)>,
    /// "Can't place the pointer" was logged.
    unmapped_warned: bool,
}

const SHIFT_R: u32 = 0xffe2;
const MODE_SWITCH: u32 = 0xff7e;

impl Injector {
    fn report(&self, r: Result<(), String>) {
        if let Err(e) = r {
            log::debug!("portal input: {e}");
        }
    }

    fn region(&mut self) -> Option<Region> {
        use std::sync::atomic::Ordering;
        let hub = &self.session.hub;
        // The stream's own size: an odd-sized capture leaves out its last column or row
        // (capture.rs), and positions map as on the full frame.
        let cap = self.session.stream_size().unwrap_or((
            hub.width.load(Ordering::Relaxed),
            hub.height.load(Ordering::Relaxed),
        ));
        let key = (self.ei.generation, cap.0, cap.1);
        if let Some((k, r)) = &self.region {
            if *k == key {
                return Some(*r);
            }
        }
        let regions = self.ei.regions();
        let Some((r, how)) = pick_region(&self.session.stream, &regions, cap) else {
            if !regions.is_empty() && !std::mem::replace(&mut self.unmapped_warned, true) {
                log::warn!(
                    "portal input: none of the pointer's regions is the streamed screen; pointer moves are dropped until one is"
                );
            }
            return None;
        };
        log::info!(
            "portal input: pointer mapped to {}x{} at {},{} ({how}) for a {}x{} capture",
            r.width,
            r.height,
            r.x,
            r.y,
            cap.0,
            cap.1
        );
        self.region = Some((key, r));
        Some(r)
    }

    fn shift_held(&self) -> bool {
        self.held.pressed(SHIFT_L) || self.held.pressed(SHIFT_R)
    }

    fn level3_held(&self) -> bool {
        self.held.pressed(ISO_LEVEL3_SHIFT) || self.held.pressed(MODE_SWITCH)
    }

    /// The devices changed (`Ei::generation`): what was down on one that is gone was
    /// let go by the compositor (module docs).
    fn reconcile(&mut self) {
        if self.ei.generation == self.seen_generation {
            return;
        }
        self.seen_generation = self.ei.generation;
        let ei = &self.ei;
        let lost = self.held.lose(|d| ei.live(d));
        if lost > 0 {
            log::info!("portal input: the compositor let go of {lost} held key(s) or button(s) (a device was paused or replaced)");
        }
        let mut again = false;
        for (keysym, code) in self.held.unpressed_modifiers() {
            if let Ok(d) = self.ei.key(code, true, None) {
                self.held.press_key(keysym, code, Some(d));
                again = true;
            }
        }
        if again {
            self.ei.flush();
        }
    }

    fn key_down(&mut self, keysym: u32) {
        if self.held.is_down(keysym) {
            // Autorepeat: the compositor repeats held keys itself.
            return;
        }
        let km = self.ei.keymap.as_ref();
        let modifier = match keysym {
            ISO_LEVEL3_SHIFT | MODE_SWITCH => Some(
                km.and_then(|k| k.modifier_code(ISO_LEVEL3_SHIFT))
                    .unwrap_or(100),
            ),
            _ => named_keycode(keysym),
        };
        if let Some(code) = modifier {
            match self.ei.key(code, true, None) {
                Ok(d) => {
                    self.held.press_key(keysym, code, Some(d));
                }
                Err(e) => self.report(Err(e)),
            }
            return;
        }
        let typed = km.and_then(|k| k.resolve(keysym, self.shift_held(), self.level3_held()));
        let Some(t) = typed else {
            if self.ei.has(reis::event::DeviceCapability::Text) {
                match self.ei.text_keysym(keysym, true, None) {
                    Ok(d) => self.held.press_text(keysym, d),
                    Err(e) => self.report(Err(e)),
                }
            } else if self.warned.insert(keysym) {
                log::warn!(
                    "portal input: the desktop's keyboard layout has no key for keysym {keysym:#x}{}; it can't be typed",
                    char::from_u32(if keysym >= 0x0100_0000 { keysym - 0x0100_0000 } else { keysym })
                        .filter(|c| !c.is_control())
                        .map(|c| format!(" ({c:?})"))
                        .unwrap_or_default()
                );
            }
            return;
        };
        log::trace!("portal input: keysym {keysym:#x} -> {t:?}");
        let k = km.unwrap();
        // Modifier keys to tap around the key, or lift while it goes down.
        let mut add = Vec::new();
        let mut lift = Vec::new();
        if t.shift && !self.shift_held() {
            add.extend(k.modifier_code(SHIFT_L));
        } else if !t.shift && self.shift_held() {
            lift.extend(self.held.pressed_codes(&[SHIFT_L, SHIFT_R]));
        }
        if t.level3 && !self.level3_held() {
            add.extend(k.modifier_code(ISO_LEVEL3_SHIFT));
        } else if !t.level3 && self.level3_held() {
            lift.extend(self.held.pressed_codes(&[ISO_LEVEL3_SHIFT, MODE_SWITCH]));
        }
        let mut r = Ok(());
        for &(c, d) in lift.iter() {
            r = r.and(self.ei.key(c, false, Some(d)).map(drop));
        }
        let mut added = Vec::new();
        for &c in add.iter() {
            match self.ei.key(c, true, None) {
                Ok(d) => added.push((c, d)),
                Err(e) => r = r.and(Err(e)),
            }
        }
        match self.ei.key(t.code, true, None) {
            Ok(d) => {
                self.held.press_key(keysym, t.code, Some(d));
            }
            Err(e) => r = r.and(Err(e)),
        }
        for &(c, d) in added.iter().rev() {
            r = r.and(self.ei.key(c, false, Some(d)).map(drop));
        }
        for &(c, d) in lift.iter() {
            r = r.and(self.ei.key(c, true, Some(d)).map(drop));
        }
        self.report(r);
    }

    fn key_up(&mut self, keysym: u32) {
        if let Some(dev) = self.held.release_text(keysym) {
            if let Some(d) = dev {
                let r = self.ei.text_keysym(keysym, false, Some(d)).map(drop);
                self.report(r);
            }
        } else if let Some((code, Some(d))) = self.held.release_key(keysym) {
            // Another held keysym on the same key (a and A) keeps it down.
            if !self.held.code_pressed(code, d) {
                let r = self.ei.key(code, false, Some(d)).map(drop);
                self.report(r);
            }
        }
    }

    fn release_all(&mut self) {
        let (keys, buttons, text) = self.held.release_all();
        let mut r = Ok(());
        for (k, d) in keys {
            r = r.and(self.ei.key(k, false, Some(d)).map(drop));
        }
        for (b, d) in buttons {
            r = r.and(self.ei.button(b, false, Some(d)).map(drop));
        }
        for (s, d) in text {
            r = r.and(self.ei.text_keysym(s, false, Some(d)).map(drop));
        }
        self.scroll_acc = (0.0, 0.0);
        self.report(r);
    }

    /// Shutdown: lets go of everything, waits (briefly) for the compositor to have
    /// handled it, and closes the portal session. lib.rs exits 200 ms after asking.
    fn shutdown(mut self) {
        self.release_all();
        self.ei.stop_all();
        let confirmed = self.ei.sync(Duration::from_millis(100));
        log::info!(
            "portal input: released every key and button{}",
            if confirmed {
                ""
            } else {
                " (the compositor didn't confirm in time)"
            }
        );
        let Injector { ei, session, .. } = self;
        // Closes the libei connection: the compositor drops its devices.
        drop(ei);
        if !session.close(Duration::from_millis(80)) {
            log::info!("portal: the session didn't confirm closing in time; it ends with voxl");
        }
    }

    fn handle(&mut self, ev: InputEvent) {
        match ev {
            InputEvent::Move { x, y } => {
                if let Some(region) = self.region() {
                    let (lx, ly) = region.map(x, y);
                    let r = self.ei.motion_absolute(lx, ly);
                    self.report(r);
                }
            }
            InputEvent::Button { button, down } => {
                let Some(code) = button_code(button) else {
                    return;
                };
                if down {
                    if self.held.button_down(code) {
                        return;
                    }
                    match self.ei.button(code, true, None) {
                        Ok(d) => self.held.press_button(code, d),
                        Err(e) => self.report(Err(e)),
                    }
                } else if let Some(Some(d)) = self.held.release_button(code) {
                    let r = self.ei.button(code, false, Some(d)).map(drop);
                    self.report(r);
                }
            }
            InputEvent::Scroll { dx, dy } => {
                let r = self
                    .ei
                    .scroll_discrete(dx.clamp(-20, 20) * 120, dy.clamp(-20, 20) * 120);
                self.report(r);
            }
            InputEvent::ScrollPx { dx, dy } => {
                let k = 120.0 / self.px_per_notch;
                self.scroll_acc.0 += dx * k;
                self.scroll_acc.1 += dy * k;
                let (ux, uy) = (self.scroll_acc.0.trunc(), self.scroll_acc.1.trunc());
                if ux != 0.0 || uy != 0.0 {
                    self.scroll_acc.0 -= ux;
                    self.scroll_acc.1 -= uy;
                    let r = self.ei.scroll_discrete(ux as i32, uy as i32);
                    self.report(r);
                }
            }
            InputEvent::Key { keysym, down } => {
                if down {
                    self.key_down(keysym)
                } else {
                    self.key_up(keysym)
                }
            }
            InputEvent::Clipboard(content) => {
                if let Some(c) = &self.clipboard {
                    c.set_blocking(content);
                }
            }
            InputEvent::ReleaseAll => self.release_all(),
            // `run` ends the thread with `shutdown`.
            InputEvent::Shutdown => {}
        }
    }
}

/// An absolute pointer region from libei: a monitor in the compositor's logical space.
#[derive(Clone, Debug, PartialEq)]
pub struct OutputRegion {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
    pub mapping_id: Option<String>,
}

/// Where the stream is in the compositor's logical space: the region whose mapping_id
/// matches the stream's, else the one at the stream's position, else (a stream with
/// neither, KDE's "full workspace") the bounding box of every region.
pub fn pick_region(
    stream: &super::StreamInfo,
    regions: &[OutputRegion],
    capture: (u32, u32),
) -> Option<(Region, &'static str)> {
    let region = |x: f64, y: f64, w: f64, h: f64| Region {
        x,
        y,
        width: w,
        height: h,
        capture_w: capture.0,
        capture_h: capture.1,
    };
    if let Some(r) = stream
        .mapping_id
        .as_deref()
        .and_then(|m| regions.iter().find(|r| r.mapping_id.as_deref() == Some(m)))
    {
        return Some((region(r.x, r.y, r.w, r.h), "monitor, by mapping id"));
    }
    if let Some((px, py)) = stream.position {
        if let Some(r) = regions
            .iter()
            .find(|r| r.x == px as f64 && r.y == py as f64)
        {
            return Some((region(r.x, r.y, r.w, r.h), "monitor, by position"));
        }
        // No region matches: trust the stream's own position and logical size.
        let (w, h) = stream
            .size
            .map(|(w, h)| (w as f64, h as f64))
            .unwrap_or((capture.0 as f64, capture.1 as f64));
        return Some((region(px as f64, py as f64, w, h), "stream position"));
    }
    // A virtual output is one region among the monitors': without its name or position
    // there is no telling which, and the whole workspace would put the pointer on the
    // user's monitors.
    if stream.virtual_output || regions.is_empty() {
        return None;
    }
    let x0 = regions.iter().map(|r| r.x).fold(f64::MAX, f64::min);
    let y0 = regions.iter().map(|r| r.y).fold(f64::MAX, f64::min);
    let x1 = regions.iter().map(|r| r.x + r.w).fold(f64::MIN, f64::max);
    let y1 = regions.iter().map(|r| r.y + r.h).fold(f64::MIN, f64::max);
    Some((region(x0, y0, x1 - x0, y1 - y0), "whole workspace"))
}

/// Where the streamed monitor is in the compositor's logical coordinate space (an ei
/// region of the absolute pointer device), and the capture's size in pixels.
#[derive(Clone, Copy, Debug)]
pub struct Region {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub capture_w: u32,
    pub capture_h: u32,
}

impl Region {
    /// A capture pixel (what `InputEvent::Move` carries) as a logical position, at the
    /// pixel's centre. Capture pixels and logical units differ by the monitor's scale.
    pub fn map(&self, x: i32, y: i32) -> (f64, f64) {
        let sx = self.width / self.capture_w.max(1) as f64;
        let sy = self.height / self.capture_h.max(1) as f64;
        // (clamp panics when min > max: an empty capture maps to its corner.)
        let cx = (x.clamp(0, self.capture_w.max(1) as i32 - 1) as f64 + 0.5) * sx;
        let cy = (y.clamp(0, self.capture_h.max(1) as i32 - 1) as f64 + 0.5) * sy;
        (self.x + cx, self.y + cy)
    }
}

/// X button number (web/src/client/pointer.ts: 1 left, 2 middle, 3 right, 8 back,
/// 9 forward) -> evdev button code. 4-7 are X's wheel buttons, not buttons.
pub fn button_code(button: u8) -> Option<u32> {
    Some(match button {
        1 => 0x110, // BTN_LEFT
        2 => 0x112, // BTN_MIDDLE
        3 => 0x111, // BTN_RIGHT
        8 => 0x113, // BTN_SIDE
        9 => 0x114, // BTN_EXTRA
        _ => return None,
    })
}

/// Evdev keycode of the keysyms whose key doesn't depend on the layout: the ones the
/// web client sends for named keys (web/src/client/keyboard.ts) and modifiers.
/// Characters (space included, which some layouts move) go through the keymap.
pub fn named_keycode(keysym: u32) -> Option<u32> {
    Some(match keysym {
        0xff08 => 14,                               // BackSpace
        0xff09 => 15,                               // Tab
        0xff0d => 28,  // Return (the client sends it for NumpadEnter too)
        0xff13 => 119, // Pause
        0xff14 => 70,  // Scroll_Lock
        0xff1b => 1,   // Escape
        0xff50 => 102, // Home
        0xff51 => 105, // Left
        0xff52 => 103, // Up
        0xff53 => 106, // Right
        0xff54 => 108, // Down
        0xff55 => 104, // Prior (Page Up)
        0xff56 => 109, // Next (Page Down)
        0xff57 => 107, // End
        0xff61 => 99,  // Print (KEY_SYSRQ)
        0xff63 => 110, // Insert
        0xff67 => 127, // Menu (KEY_COMPOSE)
        0xff7f => 69,  // Num_Lock
        0xff8d => 96,  // KP_Enter
        0xffbe..=0xffc7 => 59 + (keysym - 0xffbe), // F1-F10
        0xffc8 => 87,  // F11
        0xffc9 => 88,  // F12
        0xffca..=0xffd5 => 183 + (keysym - 0xffca), // F13-F24
        0xffe1 => 42,  // Shift_L
        0xffe2 => 54,  // Shift_R
        0xffe3 => 29,  // Control_L
        0xffe4 => 97,  // Control_R
        0xffe5 => 58,  // Caps_Lock
        0xffe9 => 56,  // Alt_L
        0xffea => 100, // Alt_R
        0xffeb => 125, // Super_L
        0xffec => 126, // Super_R
        0xfe03 => 100, // ISO_Level3_Shift (AltGr)
        0xffff => 111, // Delete
        _ => return None,
    })
}

/// Keys and buttons the viewer holds down, and the device each went down on: the one
/// to release it on. None: not down on any device (the one it was pressed on went away,
/// and the compositor let go of it), so there is nothing to release.
#[derive(Default)]
pub struct Held {
    /// keysym -> (keycode it was pressed as, the release must use the same; device).
    keys: BTreeMap<u32, (u32, Option<DevId>)>,
    /// button code -> device.
    buttons: BTreeMap<u32, Option<DevId>>,
    /// Keysyms pressed through libei's text interface -> device.
    text: BTreeMap<u32, Option<DevId>>,
}

/// Modifiers a viewer holds that are pressed again on a new keyboard (`Held::lose`).
const MODIFIERS: [u32; 12] = [
    0xffe1,
    0xffe2, // Shift
    0xffe3,
    0xffe4, // Control
    0xffe7,
    0xffe8, // Meta
    0xffe9,
    0xffea, // Alt
    0xffeb,
    0xffec, // Super
    ISO_LEVEL3_SHIFT,
    MODE_SWITCH,
];

impl Held {
    /// Notes a key press; false if that keysym was already down (autorepeat: libei
    /// has no repeat flag, so send another press or let the compositor repeat).
    pub fn press_key(&mut self, keysym: u32, keycode: u32, dev: Option<DevId>) -> bool {
        self.keys.insert(keysym, (keycode, dev)).is_none()
    }
    /// The keycode `keysym` was pressed as and its device, if it is held.
    pub fn release_key(&mut self, keysym: u32) -> Option<(u32, Option<DevId>)> {
        self.keys.remove(&keysym)
    }
    /// Held by the viewer (whether or not down on a device).
    pub fn is_down(&self, keysym: u32) -> bool {
        self.keys.contains_key(&keysym) || self.text.contains_key(&keysym)
    }
    /// Down on a device.
    pub fn pressed(&self, keysym: u32) -> bool {
        self.keys.get(&keysym).is_some_and(|k| k.1.is_some())
    }
    /// Keycodes and devices of these keysyms where they are down.
    pub fn pressed_codes(&self, syms: &[u32]) -> Vec<(u32, DevId)> {
        syms.iter()
            .filter_map(|s| self.keys.get(s).and_then(|&(c, d)| Some((c, d?))))
            .collect()
    }
    /// Some held keysym is down on this keycode of this device.
    pub fn code_pressed(&self, code: u32, dev: DevId) -> bool {
        self.keys.values().any(|&k| k == (code, Some(dev)))
    }
    pub fn button_down(&self, code: u32) -> bool {
        self.buttons.contains_key(&code)
    }
    pub fn press_button(&mut self, code: u32, dev: DevId) {
        self.buttons.insert(code, Some(dev));
    }
    /// The device to release `code` on (None inside: none), if it is held.
    pub fn release_button(&mut self, code: u32) -> Option<Option<DevId>> {
        self.buttons.remove(&code)
    }
    pub fn press_text(&mut self, keysym: u32, dev: DevId) {
        self.text.insert(keysym, Some(dev));
    }
    pub fn release_text(&mut self, keysym: u32) -> Option<Option<DevId>> {
        self.text.remove(&keysym)
    }
    /// Devices for which `live` is false are gone, and what was down on them with
    /// them; returns how much that was.
    pub fn lose(&mut self, live: impl Fn(DevId) -> bool) -> usize {
        let mut n = 0;
        let mut gone = |d: &mut Option<DevId>| {
            if d.is_some_and(|d| !live(d)) {
                *d = None;
                n += 1;
            }
        };
        self.keys.values_mut().for_each(|k| gone(&mut k.1));
        self.buttons.values_mut().for_each(&mut gone);
        self.text.values_mut().for_each(&mut gone);
        n
    }
    /// Modifiers the viewer holds that aren't down on any device: (keysym, keycode).
    pub fn unpressed_modifiers(&self) -> Vec<(u32, u32)> {
        self.keys
            .iter()
            .filter(|(s, k)| k.1.is_none() && MODIFIERS.contains(s))
            .map(|(&s, &(c, _))| (s, c))
            .collect()
    }
    /// Everything still down, on the device it is down on, now forgotten: (keycode,
    /// device) once per key, (button, device), (text keysym, device).
    #[allow(clippy::type_complexity)]
    pub fn release_all(&mut self) -> (Vec<(u32, DevId)>, Vec<(u32, DevId)>, Vec<(u32, DevId)>) {
        let on = |(k, d): (u32, Option<DevId>)| Some((k, d?));
        let keys: BTreeSet<(u32, DevId)> = std::mem::take(&mut self.keys)
            .into_values()
            .filter_map(on)
            .collect();
        let buttons = std::mem::take(&mut self.buttons)
            .into_iter()
            .filter_map(on)
            .collect();
        let text = std::mem::take(&mut self.text)
            .into_iter()
            .filter_map(on)
            .collect();
        (keys.into_iter().collect(), buttons, text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_capture_pixels_into_the_monitor_region() {
        // A 1920x1080 monitor at 1.5x: 1280x720 logical, right of a 1920-wide one.
        let r = Region {
            x: 1920.0,
            y: 0.0,
            width: 1280.0,
            height: 720.0,
            capture_w: 1920,
            capture_h: 1080,
        };
        let (x, y) = r.map(0, 0);
        assert!((x - (1920.0 + 0.5 / 1.5)).abs() < 1e-9 && (y - 0.5 / 1.5).abs() < 1e-9);
        let (x, y) = r.map(1919, 1079);
        assert!(x < 1920.0 + 1280.0 && y < 720.0);
        assert_eq!(r.map(5000, -3), r.map(1919, 0));
        // An empty capture doesn't panic.
        let e = Region {
            capture_w: 0,
            capture_h: 0,
            ..r
        };
        assert_eq!(e.map(10, 10), (1920.0 + 640.0, 360.0));
    }

    #[test]
    fn picks_the_streamed_region() {
        let r = |x: f64, m: &str| OutputRegion {
            x,
            y: 0.0,
            w: 1920.0,
            h: 1080.0,
            mapping_id: Some(m.into()),
        };
        let regions = [r(0.0, "HDMI-A-1"), r(1920.0, "DP-1")];
        // KDE's whole-workspace stream: no position, no mapping id.
        let ws = super::super::StreamInfo {
            size: Some((3840, 1080)),
            ..Default::default()
        };
        let (reg, how) = pick_region(&ws, &regions, (3840, 1080)).unwrap();
        assert_eq!(how, "whole workspace");
        assert_eq!(reg.map(2070, 260), (2070.5, 260.5));
        // One monitor, by mapping id, else by position; capture pixels at 1.5x.
        let mon = super::super::StreamInfo {
            mapping_id: Some("DP-1".into()),
            position: Some((1920, 0)),
            ..Default::default()
        };
        let (reg, how) = pick_region(&mon, &regions, (2880, 1620)).unwrap();
        assert_eq!(how, "monitor, by mapping id");
        assert_eq!(reg.map(0, 0), (1920.0 + 0.5 / 1.5, 0.5 / 1.5));
        let pos = super::super::StreamInfo {
            position: Some((1920, 0)),
            ..Default::default()
        };
        assert_eq!(
            pick_region(&pos, &regions, (1920, 1080)).unwrap().1,
            "monitor, by position"
        );
        assert!(pick_region(&ws, &[], (3840, 1080)).is_none());
        // A virtual output with neither a name the regions have nor a position: not the
        // whole workspace (that would put the pointer on the monitors).
        let virt = super::super::StreamInfo {
            mapping_id: Some("Virtual-voxl".into()),
            virtual_output: true,
            ..Default::default()
        };
        assert!(pick_region(&virt, &regions, (1920, 1080)).is_none());
        let named = [r(0.0, "HDMI-A-1"), r(1920.0, "Virtual-voxl")];
        assert_eq!(
            pick_region(&virt, &named, (1920, 1080))
                .unwrap()
                .0
                .map(0, 0),
            (1920.5, 0.5)
        );
    }

    #[test]
    fn named_keys_and_buttons() {
        assert_eq!(named_keycode(0xffbe), Some(59)); // F1
        assert_eq!(named_keycode(0xffc7), Some(68)); // F10
        assert_eq!(named_keycode(0xffd5), Some(194)); // F24
        assert_eq!(named_keycode(0x61), None); // 'a' depends on the layout
        assert_eq!(button_code(1), Some(0x110));
        assert_eq!(button_code(4), None);
    }

    #[test]
    fn release_all_lets_go_of_everything() {
        let mut h = Held::default();
        assert!(h.press_key(0xffe1, 42, Some(1)));
        assert!(!h.press_key(0xffe1, 42, Some(1)));
        assert!(h.press_key(0x61, 30, Some(1)));
        // a and A are the same key: released once.
        assert!(h.press_key(0x41, 30, Some(1)));
        h.press_button(0x110, 2);
        assert!(h.button_down(0x110));
        assert_eq!(h.release_key(0x61), Some((30, Some(1))));
        assert!(h.code_pressed(30, 1));
        h.press_key(0x62, 48, Some(1));
        assert_eq!(
            h.release_all(),
            (vec![(30, 1), (42, 1), (48, 1)], vec![(0x110, 2)], vec![])
        );
        assert_eq!(h.release_all(), (vec![], vec![], vec![]));
    }

    #[test]
    fn a_replaced_device_lets_go_of_what_it_held() {
        let mut h = Held::default();
        // Ctrl and x on keyboard 1, the left button on absolute pointer 2.
        h.press_key(0xffe3, 29, Some(1));
        h.press_key(0x78, 45, Some(1));
        h.press_button(0x110, 2);
        // The compositor replaces the pointer (a resize of the virtual output).
        assert_eq!(h.lose(|d| d != 2), 1);
        // The button is still held by the viewer, but not down anywhere: its release
        // goes to no device, and once released a new press isn't suppressed.
        assert!(h.button_down(0x110));
        assert_eq!(h.release_button(0x110), Some(None));
        assert!(!h.button_down(0x110));
        // The keyboard is paused: Ctrl is pressed again on the next keyboard, x isn't.
        assert_eq!(h.lose(|_| false), 2);
        assert!(!h.pressed(0xffe3) && h.is_down(0xffe3));
        assert_eq!(h.unpressed_modifiers(), vec![(0xffe3, 29)]);
        h.press_key(0xffe3, 29, Some(3));
        assert!(h.pressed(0xffe3));
        assert!(h.unpressed_modifiers().is_empty());
        // Releases go to the device each is down on, and only those.
        assert_eq!(h.release_key(0x78), Some((45, None)));
        assert_eq!(h.release_all().0, vec![(29, 3)]);
    }
}
