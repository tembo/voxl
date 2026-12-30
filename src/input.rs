//! Input injection via XTEST. Keys arrive as keysyms; they are resolved against the
//! server keymap, falling back to temporarily remapped spare keycodes for symbols the
//! layout lacks or that need a shift level the client isn't holding.

use std::collections::HashMap;
use std::sync::mpsc;
use std::time::{Duration, Instant};
use x11rb::connection::Connection;
use x11rb::protocol::xproto::{self, ConnectionExt as _};
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;

pub enum InputEvent {
    Move {
        x: i32,
        y: i32,
    },
    Relative {
        dx: i16,
        dy: i16,
    },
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

enum ShiftFix {
    None,
    /// Symbol lives on the shifted level but no Shift is held.
    Add,
    /// Symbol lives on the plain level but Shift is held.
    Lift,
}

fn scratch_file(display: Option<&str>) -> std::path::PathBuf {
    let dir = std::env::var("XDG_RUNTIME_DIR").unwrap_or_else(|_| "/tmp".into());
    let d = display.unwrap_or(":0").replace([':', '/'], "_");
    std::path::Path::new(&dir).join(format!("voxl-keymap{d}"))
}

/// X keycodes (evdev + 8) with no entry in Chromium's DOM code table.
const SAFE_SCRATCH: &[u8] = &[
    92, 109, 120, 126, 138, 147, 149, 153, 154, 155, 156, 157, 159, 161, 162, 165, 168, 170, 178,
    183, 184, 185, 186, 203, 204, 205, 206, 207, 208, 210, 211, 213, 219, 220, 221, 222, 223, 224,
    226, 227, 228, 229, 230, 231, 234, 235, 244, 245, 246, 247, 248, 249, 250, 251, 253, 254, 255,
];

const SHIFT_L: u32 = 0xffe1;

/// Scroll units per wheel notch (the X server's scroll increment, as for hi-res wheels).
const NOTCH: f64 = 120.0;

/// Smooth scrolling through relative motion on the XTEST pointer's scroll axes.
/// Stock X servers give that device no scroll axes; Xvfb built with
/// patches/xorg-server-xtest-scroll.patch does.
struct SmoothScroll {
    device: u16,
    vaxis: u8,
    haxis: u8,
    xtest_opcode: u8,
    xi_first_event: u8,
}

impl SmoothScroll {
    fn detect(conn: &RustConnection) -> Option<Self> {
        use x11rb::connection::RequestConnection;
        use x11rb::protocol::xinput::{self, ConnectionExt as _, DeviceClassData, ScrollType};
        let xtest = conn
            .extension_information(x11rb::protocol::xtest::X11_EXTENSION_NAME)
            .ok()??;
        let xi = conn
            .extension_information(xinput::X11_EXTENSION_NAME)
            .ok()??;
        conn.xinput_xi_query_version(2, 2).ok()?.reply().ok()?;
        let reply = conn
            .xinput_xi_query_device(xinput::Device::ALL)
            .ok()?
            .reply()
            .ok()?;
        for dev in reply.infos {
            if !String::from_utf8_lossy(&dev.name).contains("XTEST pointer") {
                continue;
            }
            let (mut v, mut h) = (None, None);
            for class in &dev.classes {
                if let DeviceClassData::Scroll(sc) = &class.data {
                    match sc.scroll_type {
                        ScrollType::VERTICAL => v = Some(sc.number as u8),
                        ScrollType::HORIZONTAL => h = Some(sc.number as u8),
                        _ => {}
                    }
                }
            }
            if let (Some(vaxis), Some(haxis)) = (v.filter(|&a| a < 6), h.filter(|&a| a < 6)) {
                return Some(SmoothScroll {
                    device: dev.deviceid,
                    vaxis,
                    haxis,
                    xtest_opcode: xtest.major_opcode,
                    xi_first_event: xi.first_event,
                });
            }
        }
        None
    }

    /// XTestFakeInput with an XI DeviceMotionNotify (relative) followed by a
    /// DeviceValuator event carrying the scroll deltas. x11rb's FakeInput helper
    /// can't attach valuator events, so the request is assembled here.
    fn send(&self, conn: &RustConnection, vertical: i32, horizontal: i32) {
        use x11rb::connection::RequestConnection;
        // Always start at axis 0: XTest stores valuators at absolute indices but
        // builds the event mask relative to the first one, so a non-zero first
        // valuator loses the values. x/y get relative 0 (no pointer motion).
        let n = self.vaxis.max(self.haxis) as usize + 1;
        let mut vals = [0i32; 6];
        vals[self.vaxis as usize] = vertical;
        vals[self.haxis as usize] = horizontal;
        let mut req = Vec::with_capacity(4 + 64);
        req.extend_from_slice(&[self.xtest_opcode, 2, 17, 0]); // FakeInput, 68 bytes = 17 words
        let mut ev = [0u8; 32];
        ev[0] = self.xi_first_event + 5; // XI DeviceMotionNotify
        ev[1] = 1; // relative
        ev[31] = self.device as u8;
        req.extend_from_slice(&ev);
        let mut dv = [0u8; 32];
        dv[0] = self.xi_first_event; // XI DeviceValuator
        dv[1] = self.device as u8;
        dv[6] = n as u8; // num_valuators
        dv[7] = 0; // first_valuator
        for (i, v) in vals.iter().take(n).enumerate() {
            dv[8 + i * 4..12 + i * 4].copy_from_slice(&v.to_ne_bytes());
        }
        req.extend_from_slice(&dv);
        let _ = conn.send_request_without_reply(&[std::io::IoSlice::new(&req)], vec![]);
    }
}
const SHIFT_R: u32 = 0xffe2;

struct Injector {
    conn: RustConnection,
    root: u32,
    min_kc: u8,
    per: usize,
    syms: Vec<u32>,
    lookup: HashMap<u32, (u8, usize)>,
    scratch: Vec<u8>,
    /// keysym -> scratch keycode currently mapped (with last-use time).
    scratch_map: HashMap<u32, (u8, Instant)>,
    pressed: HashMap<u32, u8>,
    buttons: [bool; 16],
    shift_down: u32,
    clipboard: Option<crate::desktop::ClipboardHandle>,
    smooth: Option<SmoothScroll>,
    /// Scroll units (120 per notch) not yet sent: fractions, or partial notches
    /// when falling back to wheel clicks.
    scroll_acc: (f64, f64),
    px_per_notch: f64,
    shift_kc: u8,
    scratch_path: std::path::PathBuf,
    relative_atom: xproto::Atom,
}

impl Injector {
    fn new(display: Option<&str>) -> Result<Self, String> {
        let (conn, n) = RustConnection::connect(display).map_err(|e| e.to_string())?;
        let root = conn.setup().roots[n].root;
        let min_kc = conn.setup().min_keycode;
        let max_kc = conn.setup().max_keycode;
        let relative_atom = conn
            .intern_atom(false, b"_VOXL_RELATIVE_MOTION")
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|e| e.to_string())?
            .atom;
        let mut me = Injector {
            relative_atom,
            conn,
            root,
            min_kc,
            per: 0,
            syms: vec![],
            lookup: HashMap::new(),
            scratch: vec![],
            scratch_map: HashMap::new(),
            pressed: HashMap::new(),
            buttons: [false; 16],
            shift_down: 0,
            clipboard: None,
            smooth: None,
            scroll_acc: (0.0, 0.0),
            px_per_notch: 180.0,
            shift_kc: 0,
            scratch_path: scratch_file(display),
        };
        // Undo remaps left behind by a previous run that didn't exit cleanly.
        if let Ok(old) = std::fs::read_to_string(&me.scratch_path) {
            me.load_keymap(max_kc)?;
            for kc in old.split_whitespace().filter_map(|k| k.parse::<u8>().ok()) {
                if kc >= min_kc && kc <= max_kc {
                    let _ = me
                        .conn
                        .change_keyboard_mapping(1, kc, me.per as u8, &vec![0; me.per]);
                }
            }
            let _ = me.conn.sync();
            let _ = std::fs::remove_file(&me.scratch_path);
        }
        me.load_keymap(max_kc)?;
        me.shift_kc = me.lookup.get(&SHIFT_L).map(|&(k, _)| k).unwrap_or(50);
        me.smooth = SmoothScroll::detect(&me.conn);
        match &me.smooth {
            Some(s) => log::info!(
                "smooth scrolling via XTEST device {} (axes {}/{})",
                s.device,
                s.vaxis,
                s.haxis
            ),
            None => log::info!("XTEST pointer has no scroll axes; scrolling with wheel clicks"),
        }
        Ok(me)
    }

    fn load_keymap(&mut self, max_kc: u8) -> Result<(), String> {
        let count = max_kc - self.min_kc + 1;
        let r = self
            .conn
            .get_keyboard_mapping(self.min_kc, count)
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|e| e.to_string())?;
        self.per = r.keysyms_per_keycode as usize;
        self.syms = r.keysyms;
        self.lookup.clear();
        self.scratch.clear();
        for i in 0..count as usize {
            let kc = self.min_kc + i as u8;
            let row = &self.syms[i * self.per..(i + 1) * self.per];
            if row.iter().all(|&s| s == 0) {
                self.scratch.push(kc);
                continue;
            }
            // Only the first two levels (plain, shift) are reachable without extra modifiers.
            for (lvl, &s) in row.iter().take(2).enumerate() {
                if s != 0 {
                    self.lookup.entry(s).or_insert((kc, lvl));
                }
            }
        }
        // Only use keycodes whose evdev code browsers/Electron don't map to a physical key:
        // apps derive KeyboardEvent.code (and shortcuts like New Tab, Enter, media keys)
        // from the keycode, so a remapped "New" key would open tabs instead of typing.
        self.scratch.retain(|k| SAFE_SCRATCH.contains(k));
        self.scratch.reverse();
        log::info!(
            "keymap: {} keysyms, {} scratch keycodes",
            self.lookup.len(),
            self.scratch.len()
        );
        Ok(())
    }

    fn row(&self, kc: u8) -> &[u32] {
        let i = (kc - self.min_kc) as usize;
        &self.syms[i * self.per..(i + 1) * self.per]
    }

    fn has_xtest(&self) -> bool {
        self.conn
            .xtest_get_version(2, 2)
            .is_ok_and(|c| c.reply().is_ok())
    }

    fn fake(&self, ty: u8, detail: u8, x: i16, y: i16) {
        let _ = self
            .conn
            .xtest_fake_input(ty, detail, x11rb::CURRENT_TIME, self.root, x, y, 0);
    }

    fn resolve(&mut self, keysym: u32) -> (u8, ShiftFix) {
        let want_level = if self.shift_down > 0 { 1 } else { 0 };
        if let Some(&(kc, lvl)) = self.lookup.get(&keysym) {
            let row = self.row(kc);
            let l0 = row[0];
            let l1 = if row.len() > 1 { row[1] } else { 0 };
            let shift_neutral = l1 == 0 || l0 == l1 || (0xfd00..0x10000).contains(&keysym);
            if lvl == want_level || shift_neutral {
                return (kc, ShiftFix::None);
            }
            return (
                kc,
                if lvl == 1 {
                    ShiftFix::Add
                } else {
                    ShiftFix::Lift
                },
            );
        }
        if let Some((kc, t)) = self.scratch_map.get_mut(&keysym) {
            *t = Instant::now();
            return (*kc, ShiftFix::None);
        }
        if self.scratch.is_empty() {
            return (0, ShiftFix::None);
        }
        // Map the keysym onto a spare keycode at every level.
        let kc = if self.scratch_map.len() < self.scratch.len() {
            self.scratch[self.scratch_map.len()]
        } else {
            let (&old, _) = self
                .scratch_map
                .iter()
                .min_by_key(|(_, (_, t))| *t)
                .unwrap();
            self.scratch_map.remove(&old).unwrap().0
        };
        let row = vec![keysym; self.per];
        let _ = self
            .conn
            .change_keyboard_mapping(1, kc, self.per as u8, &row);
        let _ = self.conn.sync();
        // Clients must process MappingNotify before they see the key.
        std::thread::sleep(Duration::from_millis(8));
        let i = (kc - self.min_kc) as usize;
        let per = self.per;
        self.syms[i * per..(i + 1) * per].copy_from_slice(&row);
        self.scratch_map.insert(keysym, (kc, Instant::now()));
        let used: Vec<String> = self
            .scratch_map
            .values()
            .map(|(k, _)| k.to_string())
            .collect();
        let _ = std::fs::write(&self.scratch_path, used.join(" "));
        (kc, ShiftFix::None)
    }

    fn restore_keymap(&mut self) {
        for (_, (kc, _)) in std::mem::take(&mut self.scratch_map) {
            let _ = self
                .conn
                .change_keyboard_mapping(1, kc, self.per as u8, &vec![0; self.per]);
        }
        let _ = self.conn.sync();
        let _ = std::fs::remove_file(&self.scratch_path);
    }

    /// Nested displays can consume deltas directly, without moving the host pointer
    /// against a window edge. Other applications get ordinary relative XTEST input.
    fn forward_relative(&self, dx: i16, dy: i16) -> Option<()> {
        let target = self.conn.get_input_focus().ok()?.reply().ok()?.focus;
        if target <= 1 || target == self.root {
            return None;
        }
        let atom = self.relative_atom;
        let prop = self
            .conn
            .get_property(false, target, atom, xproto::AtomEnum::CARDINAL, 0, 1)
            .ok()?
            .reply()
            .ok()?;
        if prop.value32()?.next()? != 1 {
            return None;
        }
        let data = [dx as u32, dy as u32, 0, 0, 0];
        let event = xproto::ClientMessageEvent::new(32, target, atom, data);
        self.conn
            .send_event(false, target, xproto::EventMask::NO_EVENT, event)
            .ok()?;
        Some(())
    }

    fn handle(&mut self, ev: InputEvent) {
        match ev {
            InputEvent::Move { x, y } => {
                self.fake(xproto::MOTION_NOTIFY_EVENT, 0, x as i16, y as i16)
            }
            InputEvent::Relative { dx, dy } => {
                if self.forward_relative(dx, dy).is_none() {
                    self.fake(xproto::MOTION_NOTIFY_EVENT, 1, dx, dy);
                }
            }
            InputEvent::Button { button, down } => {
                if (button as usize) < self.buttons.len() {
                    if self.buttons[button as usize] == down {
                        return;
                    }
                    self.buttons[button as usize] = down;
                }
                self.fake(
                    if down {
                        xproto::BUTTON_PRESS_EVENT
                    } else {
                        xproto::BUTTON_RELEASE_EVENT
                    },
                    button,
                    0,
                    0,
                )
            }
            InputEvent::Scroll { dx, dy } => {
                let click = |b: u8, n: i32| {
                    for _ in 0..n.min(20) {
                        self.fake(xproto::BUTTON_PRESS_EVENT, b, 0, 0);
                        self.fake(xproto::BUTTON_RELEASE_EVENT, b, 0, 0);
                    }
                };
                // X buttons: 4/5 scroll up/down, 6/7 left/right.
                match dy.cmp(&0) {
                    std::cmp::Ordering::Greater => click(5, dy),
                    std::cmp::Ordering::Less => click(4, -dy),
                    std::cmp::Ordering::Equal => {}
                }
                match dx.cmp(&0) {
                    std::cmp::Ordering::Greater => click(7, dx),
                    std::cmp::Ordering::Less => click(6, -dx),
                    std::cmp::Ordering::Equal => {}
                }
            }
            InputEvent::ScrollPx { dx, dy } => {
                let k = NOTCH / self.px_per_notch;
                self.scroll_acc.0 += dx * k;
                self.scroll_acc.1 += dy * k;
                if let Some(sm) = &self.smooth {
                    let (ux, uy) = (self.scroll_acc.0.trunc(), self.scroll_acc.1.trunc());
                    if ux != 0.0 || uy != 0.0 {
                        self.scroll_acc.0 -= ux;
                        self.scroll_acc.1 -= uy;
                        sm.send(&self.conn, uy as i32, ux as i32);
                    }
                } else {
                    // Whole notches only; the remainder carries into the next gesture event.
                    let (nx, ny) = (
                        (self.scroll_acc.0 / NOTCH).trunc(),
                        (self.scroll_acc.1 / NOTCH).trunc(),
                    );
                    self.scroll_acc.0 -= nx * NOTCH;
                    self.scroll_acc.1 -= ny * NOTCH;
                    if nx != 0.0 || ny != 0.0 {
                        self.handle(InputEvent::Scroll {
                            dx: nx as i32,
                            dy: ny as i32,
                        });
                    }
                }
            }
            InputEvent::Key { keysym, down } => {
                if down {
                    if self.pressed.contains_key(&keysym) {
                        // Autorepeat: re-press without release is fine for X.
                        let kc = self.pressed[&keysym];
                        self.fake(xproto::KEY_PRESS_EVENT, kc, 0, 0);
                        return;
                    }
                    let (kc, fix) = self.resolve(keysym);
                    if kc == 0 {
                        return;
                    }
                    if keysym == SHIFT_L || keysym == SHIFT_R {
                        self.shift_down += 1;
                    }
                    self.pressed.insert(keysym, kc);
                    match fix {
                        ShiftFix::None => self.fake(xproto::KEY_PRESS_EVENT, kc, 0, 0),
                        ShiftFix::Add => {
                            self.fake(xproto::KEY_PRESS_EVENT, self.shift_kc, 0, 0);
                            self.fake(xproto::KEY_PRESS_EVENT, kc, 0, 0);
                            self.fake(xproto::KEY_RELEASE_EVENT, self.shift_kc, 0, 0);
                        }
                        ShiftFix::Lift => {
                            let held: Vec<u8> = [SHIFT_L, SHIFT_R]
                                .iter()
                                .filter_map(|k| self.pressed.get(k).copied())
                                .collect();
                            for &h in &held {
                                self.fake(xproto::KEY_RELEASE_EVENT, h, 0, 0);
                            }
                            self.fake(xproto::KEY_PRESS_EVENT, kc, 0, 0);
                            for &h in &held {
                                self.fake(xproto::KEY_PRESS_EVENT, h, 0, 0);
                            }
                        }
                    }
                } else if let Some(kc) = self.pressed.remove(&keysym) {
                    if keysym == SHIFT_L || keysym == SHIFT_R {
                        self.shift_down = self.shift_down.saturating_sub(1);
                    }
                    self.fake(xproto::KEY_RELEASE_EVENT, kc, 0, 0);
                }
            }
            InputEvent::Clipboard(text) => {
                if let Some(c) = &self.clipboard {
                    c.set_blocking(text);
                }
            }
            InputEvent::Shutdown => {
                self.handle(InputEvent::ReleaseAll);
                self.restore_keymap();
            }
            InputEvent::ReleaseAll => {
                for (_, kc) in std::mem::take(&mut self.pressed) {
                    self.fake(xproto::KEY_RELEASE_EVENT, kc, 0, 0);
                }
                self.shift_down = 0;
                for b in 1..self.buttons.len() {
                    if self.buttons[b] {
                        self.buttons[b] = false;
                        self.fake(xproto::BUTTON_RELEASE_EVENT, b as u8, 0, 0);
                    }
                }
            }
        }
    }
}

/// The input thread's queue, and whether relative motion reaches every app: that takes
/// XTEST, while windows that opt into direct messages would get it without.
pub fn spawn(
    display: Option<String>,
    clipboard: Option<crate::desktop::ClipboardHandle>,
    px_per_notch: f64,
) -> Result<(mpsc::Sender<InputEvent>, bool), String> {
    let mut inj = Injector::new(display.as_deref())?;
    inj.clipboard = clipboard;
    inj.px_per_notch = px_per_notch.max(1.0);
    let relative = inj.has_xtest();
    if !relative {
        log::warn!("the X server has no XTEST: viewers can't use the mouse or keyboard");
    }
    let (tx, rx) = mpsc::channel::<InputEvent>();
    std::thread::Builder::new()
        .name("input".into())
        .spawn(move || {
            while let Ok(first) = rx.recv() {
                let mut pending_move: Option<(i32, i32)> = None;
                let handle =
                    |inj: &mut Injector, ev: InputEvent, pm: &mut Option<(i32, i32)>| match ev {
                        InputEvent::Move { x, y } => *pm = Some((x, y)),
                        other => {
                            if let Some((x, y)) = pm.take() {
                                inj.handle(InputEvent::Move { x, y });
                            }
                            inj.handle(other);
                        }
                    };
                handle(&mut inj, first, &mut pending_move);
                // Coalesce whatever queued up meanwhile; moves collapse to the latest.
                while let Ok(ev) = rx.try_recv() {
                    handle(&mut inj, ev, &mut pending_move);
                }
                if let Some((x, y)) = pending_move {
                    inj.handle(InputEvent::Move { x, y });
                }
                let _ = inj.conn.flush();
            }
        })
        .unwrap();
    Ok((tx, relative))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::process::{Child, Command, Stdio};
    use x11rb::protocol::Event;

    struct Xvfb(Child, String);

    impl Xvfb {
        fn start(args: &[&str]) -> Self {
            let mut child = Command::new("Xvfb")
                .args(["-displayfd", "1", "-screen", "0", "800x600x24"])
                .args(["-nolisten", "tcp"])
                .args(args)
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            let mut n = String::new();
            BufReader::new(child.stdout.take().unwrap())
                .read_line(&mut n)
                .unwrap();
            Xvfb(child, format!(":{}", n.trim()))
        }
    }

    impl Drop for Xvfb {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    /// A focused window over the whole screen, as an app that listens for the mouse.
    fn app(display: &str) -> (RustConnection, u32) {
        let (conn, n) = RustConnection::connect(Some(display)).unwrap();
        let root = conn.setup().roots[n].root;
        let win = conn.generate_id().unwrap();
        let aux = xproto::CreateWindowAux::new()
            .override_redirect(1)
            .event_mask(xproto::EventMask::POINTER_MOTION);
        conn.create_window(
            0,
            win,
            root,
            0,
            0,
            800,
            600,
            0,
            xproto::WindowClass::INPUT_OUTPUT,
            0,
            &aux,
        )
        .unwrap();
        conn.map_window(win).unwrap();
        conn.sync().unwrap();
        conn.set_input_focus(xproto::InputFocus::PARENT, win, x11rb::CURRENT_TIME)
            .unwrap();
        conn.sync().unwrap();
        (conn, win)
    }

    /// The next event, or None after `wait`.
    fn next(conn: &RustConnection, wait: Duration) -> Option<Event> {
        let end = Instant::now() + wait;
        while Instant::now() < end {
            if let Some(ev) = conn.poll_for_event().unwrap() {
                return Some(ev);
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        None
    }

    fn moved_to(conn: &RustConnection) -> (i16, i16) {
        match next(conn, Duration::from_secs(5)) {
            Some(Event::MotionNotify(e)) => (e.root_x, e.root_y),
            other => panic!("not a motion event: {other:?}"),
        }
    }

    const QUIET: Duration = Duration::from_millis(300);

    // Run with `cargo test relative_motion -- --ignored`.
    #[test]
    #[ignore = "requires Xvfb"]
    fn relative_motion_reaches_apps_with_xtest() {
        let x = Xvfb::start(&[]);
        let (conn, win) = app(&x.1);
        let (tx, relative) = spawn(Some(x.1.clone()), None, 180.0).unwrap();
        assert!(relative);
        tx.send(InputEvent::Move { x: 200, y: 100 }).unwrap();
        assert_eq!(moved_to(&conn), (200, 100));
        tx.send(InputEvent::Relative { dx: -30, dy: 17 }).unwrap();
        assert_eq!(moved_to(&conn), (170, 117));

        // A window that opted in gets the deltas, and the pointer stays.
        let atom = conn
            .intern_atom(false, b"_VOXL_RELATIVE_MOTION")
            .unwrap()
            .reply()
            .unwrap()
            .atom;
        conn.change_property32(
            xproto::PropMode::REPLACE,
            win,
            atom,
            xproto::AtomEnum::CARDINAL,
            &[1],
        )
        .unwrap();
        conn.sync().unwrap();
        tx.send(InputEvent::Relative { dx: -5, dy: 6 }).unwrap();
        match next(&conn, Duration::from_secs(5)) {
            Some(Event::ClientMessage(e)) => {
                assert_eq!(e.type_, atom);
                assert_eq!(e.data.as_data32()[..2], [-5i32 as u32, 6]);
            }
            other => panic!("not a client message: {other:?}"),
        }
        assert!(next(&conn, QUIET).is_none(), "the pointer moved too");
        tx.send(InputEvent::Move { x: 300, y: 200 }).unwrap();
        assert_eq!(moved_to(&conn), (300, 200));
    }

    #[test]
    #[ignore = "requires Xvfb"]
    fn relative_motion_is_not_offered_without_xtest() {
        let x = Xvfb::start(&["-extension", "XTEST"]);
        let (conn, _win) = app(&x.1);
        let (tx, relative) = spawn(Some(x.1.clone()), None, 180.0).unwrap();
        // What the answer is about: an app that hasn't opted in gets nothing.
        tx.send(InputEvent::Relative { dx: 40, dy: 40 }).unwrap();
        assert!(next(&conn, QUIET).is_none());
        assert!(!relative);
    }
}
