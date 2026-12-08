//! A libei sender over the socket from RemoteDesktop.ConnectToEIS, with reis's
//! protocol types and a plain poll() loop (reis 0.7's tokio stream can miss wakeups).
//!
//! Handshake -> SeatAdded (bind capabilities) -> DeviceAdded (regions, keymap) ->
//! DeviceResumed -> start_emulating(last_serial, sequence) -> events -> frame -> flush.

use super::input::{DevId, OutputRegion as Region};
use super::xkb::Keymap;
use reis::enumflags2::BitFlags;
use reis::event::{DeviceCapability, EiEvent, EiEventConverter};
use reis::{ei, PendingRequestResult};
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

struct Dev {
    dev: reis::event::Device,
    /// voxl's own number for it (`DevId`).
    id: DevId,
    resumed: bool,
    emulating: bool,
}

pub struct Ei {
    ctx: ei::Context,
    conv: EiEventConverter,
    devices: Vec<Dev>,
    next_id: DevId,
    sequence: u32,
    pub keymap: Option<Keymap>,
    /// Why the server ended the connection, once it has.
    pub disconnected: Option<String>,
    /// Bumped whenever the devices change: added, removed, paused or resumed (and so
    /// the regions, and which keys and buttons are down on which device).
    pub generation: u32,
}

fn now_us() -> u64 {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
    ts.tv_sec as u64 * 1_000_000 + ts.tv_nsec as u64 / 1000
}

fn poll_in(fd: BorrowedFd, timeout: Duration) -> bool {
    use nix::poll::{poll, PollFd, PollFlags, PollTimeout};
    let mut p = [PollFd::new(fd, PollFlags::POLLIN)];
    let ms = timeout.as_millis().min(i32::MAX as u128) as i32;
    poll(
        &mut p,
        PollTimeout::try_from(ms).unwrap_or(PollTimeout::NONE),
    )
    .is_ok_and(|n| n > 0)
}

impl Ei {
    /// Connects and waits (up to `timeout`) for the handshake.
    pub fn connect(fd: OwnedFd, timeout: Duration) -> Result<Self, String> {
        let ctx = ei::Context::new(UnixStream::from(fd)).map_err(|e| format!("ei: {e}"))?;
        let mut hs = reis::handshake::EiHandshaker::new("voxl", ei::handshake::ContextType::Sender);
        let until = Instant::now() + timeout;
        let resp = 'hs: loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err("ei: no handshake from the compositor".into());
            }
            if !poll_in(ctx.as_fd(), left) {
                continue;
            }
            match ctx.read() {
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(e) => return Err(format!("ei: handshake: {e}")),
            }
            while let Some(r) = ctx.pending_event() {
                let ev = match r {
                    PendingRequestResult::Request(ev) => ev,
                    PendingRequestResult::ParseError(e) => return Err(format!("ei: {e}")),
                    PendingRequestResult::InvalidObject(_) => continue,
                };
                if let Some(resp) = hs.handle_event(ev).map_err(|e| format!("ei: {e}"))? {
                    break 'hs resp;
                }
            }
        };
        let conv = EiEventConverter::new(&ctx, resp);
        Ok(Ei {
            ctx,
            conv,
            devices: Vec::new(),
            next_id: 1,
            sequence: 0,
            keymap: None,
            disconnected: None,
            generation: 0,
        })
    }

    /// Reads and handles whatever the compositor sent; never blocks.
    pub fn dispatch(&mut self) {
        match self.ctx.read() {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => {
                self.disconnected
                    .get_or_insert_with(|| "the compositor closed the connection".into());
            }
            Err(e) => {
                self.disconnected.get_or_insert_with(|| e.to_string());
            }
        }
        while let Some(r) = self.ctx.pending_event() {
            match r {
                PendingRequestResult::Request(ev) => {
                    if let Err(e) = self.conv.handle_event(ev) {
                        log::warn!("portal input: {e}");
                    }
                }
                PendingRequestResult::ParseError(e) => log::warn!("portal input: {e}"),
                PendingRequestResult::InvalidObject(_) => {}
            }
        }
        while let Some(ev) = self.conv.next_event() {
            self.handle(ev);
        }
    }

    /// Handles events until `done` or `timeout`.
    pub fn dispatch_until(&mut self, timeout: Duration, done: impl Fn(&Self) -> bool) -> bool {
        let until = Instant::now() + timeout;
        loop {
            self.dispatch();
            if done(self) || self.disconnected.is_some() {
                return done(self);
            }
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            poll_in(self.ctx.as_fd(), left.min(Duration::from_millis(100)));
        }
    }

    fn handle(&mut self, ev: EiEvent) {
        match ev {
            EiEvent::SeatAdded(s) => {
                let caps: BitFlags<DeviceCapability> = DeviceCapability::Pointer
                    | DeviceCapability::PointerAbsolute
                    | DeviceCapability::Keyboard
                    | DeviceCapability::Button
                    | DeviceCapability::Scroll
                    | DeviceCapability::Text;
                s.seat.bind_capabilities(caps);
                let _ = self.ctx.flush();
            }
            EiEvent::DeviceAdded(d) => {
                let caps: Vec<String> = [
                    DeviceCapability::Pointer,
                    DeviceCapability::PointerAbsolute,
                    DeviceCapability::Keyboard,
                    DeviceCapability::Scroll,
                    DeviceCapability::Button,
                    DeviceCapability::Text,
                ]
                .into_iter()
                .filter(|c| d.device.has_capability(*c))
                .map(|c| format!("{c:?}"))
                .collect();
                let regions: Vec<String> = d
                    .device
                    .regions()
                    .iter()
                    .map(|r| {
                        format!(
                            "{}x{}@{},{}{}",
                            r.width,
                            r.height,
                            r.x,
                            r.y,
                            r.mapping_id
                                .as_deref()
                                .map(|m| format!(" ({m})"))
                                .unwrap_or_default()
                        )
                    })
                    .collect();
                log::info!(
                    "portal input: device {:?}: {}{}",
                    d.device.name().unwrap_or("?"),
                    caps.join(" "),
                    if regions.is_empty() {
                        String::new()
                    } else {
                        format!("; regions {}", regions.join(", "))
                    }
                );
                if let Some(k) = d.device.keymap() {
                    match load_keymap(k) {
                        Ok(km) => self.keymap = Some(km),
                        Err(e) => {
                            log::warn!("portal input: keymap: {e}; only named keys can be typed")
                        }
                    }
                }
                self.devices.push(Dev {
                    dev: d.device,
                    id: self.next_id,
                    resumed: false,
                    emulating: false,
                });
                self.next_id += 1;
                self.generation += 1;
            }
            EiEvent::DeviceRemoved(d) => {
                log::debug!(
                    "portal input: device {:?} removed",
                    d.device.name().unwrap_or("?")
                );
                self.devices.retain(|x| x.dev.device() != d.device.device());
                self.generation += 1;
            }
            // A paused device's keys and buttons are up (as for a removed one): what
            // was down on it is no longer (input.rs `Injector::reconcile`).
            EiEvent::DevicePaused(d) => {
                log::debug!(
                    "portal input: device {:?} paused",
                    d.device.name().unwrap_or("?")
                );
                if let Some(x) = self.find_dev(&d.device) {
                    x.resumed = false;
                    x.emulating = false;
                }
                self.generation += 1;
            }
            EiEvent::DeviceResumed(d) => {
                log::debug!(
                    "portal input: device {:?} resumed",
                    d.device.name().unwrap_or("?")
                );
                if let Some(x) = self.find_dev(&d.device) {
                    x.resumed = true;
                }
                self.generation += 1;
            }
            EiEvent::KeyboardModifiers(m) => {
                if let Some(k) = &mut self.keymap {
                    k.set_locked(m.locked, m.group);
                }
            }
            EiEvent::Disconnected(d) => {
                self.disconnected = Some(format!(
                    "{:?}{}",
                    d.reason,
                    d.explanation.map(|e| format!(": {e}")).unwrap_or_default()
                ));
            }
            _ => {}
        }
    }

    fn find_dev(&mut self, d: &reis::event::Device) -> Option<&mut Dev> {
        self.devices
            .iter_mut()
            .find(|x| x.dev.device() == d.device())
    }

    pub fn ready(&self) -> bool {
        self.find(DeviceCapability::PointerAbsolute).is_some()
            && self.find(DeviceCapability::Keyboard).is_some()
    }

    fn find(&self, cap: DeviceCapability) -> Option<usize> {
        self.devices
            .iter()
            .position(|d| d.resumed && d.dev.has_capability(cap))
    }

    pub fn has(&self, cap: DeviceCapability) -> bool {
        self.find(cap).is_some()
    }

    /// Whether device `id` is there and resumed: what was pressed on it is still down.
    pub fn live(&self, id: DevId) -> bool {
        self.index_of(id).is_some()
    }

    fn index_of(&self, id: DevId) -> Option<usize> {
        self.devices.iter().position(|d| d.id == id && d.resumed)
    }

    /// The regions of the absolute pointers that can be used now (resumed).
    pub fn regions(&self) -> Vec<Region> {
        self.devices
            .iter()
            .filter(|d| d.resumed && d.dev.has_capability(DeviceCapability::PointerAbsolute))
            .flat_map(|d| d.dev.regions().iter())
            .map(|r| Region {
                x: r.x as f64,
                y: r.y as f64,
                w: r.width as f64,
                h: r.height as f64,
                mapping_id: r.mapping_id.clone(),
            })
            .collect()
    }

    fn begin(&mut self, i: usize) {
        let serial = self.conv.connection().serial();
        if !self.devices[i].emulating {
            self.sequence += 1;
            self.devices[i]
                .dev
                .device()
                .start_emulating(serial, self.sequence);
            self.devices[i].emulating = true;
        }
    }

    fn frame(&mut self, i: usize) {
        let serial = self.conv.connection().serial();
        self.devices[i].dev.device().frame(serial, now_us());
    }

    /// Sends what's buffered.
    pub fn flush(&self) {
        if let Err(e) = self.ctx.flush() {
            log::warn!("portal input: send: {e}");
        }
    }

    /// Sends through device `i`; the device's id on success.
    fn with<T: ei::Interface>(
        &mut self,
        i: Option<usize>,
        what: &str,
        f: impl FnOnce(T),
    ) -> Result<DevId, String> {
        let i = i.ok_or_else(|| format!("no {what} device"))?;
        let iface = self.devices[i]
            .dev
            .interface::<T>()
            .ok_or_else(|| format!("no {what} interface"))?;
        self.begin(i);
        f(iface);
        self.frame(i);
        Ok(self.devices[i].id)
    }

    /// Device `id`, if it is still there and resumed, else an error saying so.
    fn on(&self, id: DevId, what: &str) -> Result<Option<usize>, String> {
        self.index_of(id)
            .map(Some)
            .ok_or_else(|| format!("the {what} device it went to is gone"))
    }

    /// The device with `cap`, preferring the absolute pointer (KWin gives button and
    /// scroll to both pointers).
    fn pointer_with(&self, cap: DeviceCapability) -> Option<usize> {
        self.devices
            .iter()
            .position(|d| {
                d.resumed
                    && d.dev.has_capability(cap)
                    && d.dev.has_capability(DeviceCapability::PointerAbsolute)
            })
            .or_else(|| self.find(cap))
    }

    pub fn motion_absolute(&mut self, x: f64, y: f64) -> Result<(), String> {
        let i = self.find(DeviceCapability::PointerAbsolute);
        self.with::<ei::PointerAbsolute>(i, "absolute pointer", |p| {
            p.motion_absolute(x as f32, y as f32)
        })
        .map(drop)
    }

    /// `code` is an evdev button code (BTN_LEFT = 0x110); a press goes to the pointer
    /// that has buttons, a release to `on` (the device that took the press).
    pub fn button(&mut self, code: u32, down: bool, on: Option<DevId>) -> Result<DevId, String> {
        let i = match on {
            Some(id) => self.on(id, "button")?,
            None => self.pointer_with(DeviceCapability::Button),
        };
        let st = if down {
            ei::button::ButtonState::Press
        } else {
            ei::button::ButtonState::Released
        };
        self.with::<ei::Button>(i, "button", |b| b.button(code, st))
    }

    /// Wheel scroll, 120 per notch.
    pub fn scroll_discrete(&mut self, dx: i32, dy: i32) -> Result<(), String> {
        let i = self.pointer_with(DeviceCapability::Scroll);
        self.with::<ei::Scroll>(i, "scroll", |s| s.scroll_discrete(dx, dy))
            .map(drop)
    }

    /// `code` is an evdev key code (KEY_A = 30), to the keyboard, or to `on`.
    pub fn key(&mut self, code: u32, down: bool, on: Option<DevId>) -> Result<DevId, String> {
        let i = match on {
            Some(id) => self.on(id, "keyboard")?,
            None => self.find(DeviceCapability::Keyboard),
        };
        let st = if down {
            ei::keyboard::KeyState::Press
        } else {
            ei::keyboard::KeyState::Released
        };
        self.with::<ei::Keyboard>(i, "keyboard", |k| k.key(code, st))
    }

    /// A keysym through ei_text, for compositors that offer it, to `on` if given.
    pub fn text_keysym(
        &mut self,
        keysym: u32,
        down: bool,
        on: Option<DevId>,
    ) -> Result<DevId, String> {
        let i = match on {
            Some(id) => self.on(id, "text")?,
            None => self.find(DeviceCapability::Text),
        };
        let st = if down {
            ei::keyboard::KeyState::Press
        } else {
            ei::keyboard::KeyState::Released
        };
        self.with::<ei::Text>(i, "text", |t| t.keysym(keysym, st))
    }

    /// Sends what's buffered and waits (up to `timeout`) for the compositor to say it
    /// has handled everything sent before (ei_connection.sync).
    pub fn sync(&mut self, timeout: Duration) -> bool {
        let done = std::rc::Rc::new(std::cell::Cell::new(false));
        let cb = self.conv.connection().connection().sync(1);
        let d = done.clone();
        self.conv.add_callback_handler(cb, move |_| d.set(true));
        self.flush();
        self.dispatch_until(timeout, |_| done.get())
    }

    /// Ends emulation on every device (after releasing what's held).
    pub fn stop_all(&mut self) {
        let serial = self.conv.connection().serial();
        for d in self.devices.iter_mut().filter(|d| d.emulating) {
            d.dev.device().stop_emulating(serial);
            d.emulating = false;
        }
        self.flush();
    }
}

fn load_keymap(k: &reis::event::Keymap) -> Result<Keymap, String> {
    if k.type_ != ei::keyboard::KeymapType::Xkb {
        return Err(format!("{:?} keymaps aren't supported", k.type_));
    }
    Keymap::from_text(&read_keymap(k.fd.as_fd(), k.size as usize)?)
}

/// The `size` bytes the compositor said its keymap file has. Read rather than mapped:
/// a mapping past the end of a shorter (or shrinking) file faults on access.
fn read_keymap(fd: BorrowedFd, size: usize) -> Result<Vec<u8>, String> {
    if size == 0 || size > 16 << 20 {
        return Err(format!("keymap of {size} bytes"));
    }
    let mut buf = vec![0u8; size];
    let mut got = 0;
    while got < size {
        let rest = &mut buf[got..];
        let n = unsafe {
            libc::pread(
                std::os::fd::AsRawFd::as_raw_fd(&fd),
                rest.as_mut_ptr().cast(),
                rest.len(),
                got as libc::off_t,
            )
        };
        match n {
            0 => {
                return Err(format!(
                    "the keymap file has {got} bytes, not the {size} announced"
                ))
            }
            n if n > 0 => got += n as usize,
            _ => {
                let e = std::io::Error::last_os_error();
                if e.kind() != std::io::ErrorKind::Interrupted {
                    return Err(format!("reading the keymap: {e}"));
                }
            }
        }
    }
    Ok(buf)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn a_keymap_shorter_than_announced_is_refused() {
        let path = std::env::temp_dir().join(format!("voxl-keymap-{}", std::process::id()));
        let mut f = std::fs::File::create(&path).unwrap();
        f.write_all(b"xkb_keymap { };\0").unwrap();
        let f = std::fs::File::open(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        assert_eq!(read_keymap(f.as_fd(), 16).unwrap().len(), 16);
        assert_eq!(read_keymap(f.as_fd(), 10).unwrap(), b"xkb_keymap");
        // Announced longer than the file: an error, not a fault.
        let e = read_keymap(f.as_fd(), 4096).unwrap_err();
        assert!(e.contains("16 bytes"), "{e}");
        assert!(read_keymap(f.as_fd(), 0).is_err());
        assert!(read_keymap(f.as_fd(), 64 << 20).is_err());
    }
}
