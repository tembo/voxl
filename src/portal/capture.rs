//! Capture from the portal's ScreenCast stream: the portal backend of capture.rs.
//!
//! The PipeWire thread (pipewire.rs) is the producer: for each buffer it takes
//! a `FrameQueue::buffer`, copies the BGRx pixels into it (keeping the stream's row
//! stride, padding included), and `push`es a `Frame` with the buffer's damage
//! rectangles (SPA_META_VideoDamage; None if the compositor sent none, which means
//! everything changed). Cursor bitmaps (SPA_META_Cursor) go straight to clients with
//! `crate::desktop::publish_cursor`; positions aren't needed, clients draw the cursor
//! where their own pointer is.
//!
//! The video thread is the consumer, through `Capturer`: it polls `fd()` (an eventfd
//! the queue signals), and `pump` swaps the newest frame in and turns its damage into
//! rows, macroblocks and `/wait` areas. If frames arrive faster than the video thread
//! takes them, the newest one wins and the damage of the ones it replaced is merged
//! into it, so nothing that changed is lost. A frame of a new size is left in the queue
//! and the capturer asks for a rebuild; the next `Capturer::new` starts from it.
//!
//! Odd sizes: 4:2:0 video needs an even width and height, and a monitor (or a scaled
//! output) can be odd. As on Windows, the last column or row is left out: the
//! capture is the frame's top-left `width & !1` x `height & !1` (`CaptureState`), the
//! frame keeps its own size, and input.rs maps pointer positions with the stream's
//! full size, so every pixel shown is where it is on the desktop.

use super::Session;
use crate::capture::{Band, CaptureState, DAMAGE_EVENTS};
use parking_lot::Mutex;
use std::os::fd::{AsFd, BorrowedFd, FromRawFd, OwnedFd};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// A changed area of a frame, in its pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: u32,
    pub h: u32,
}

/// One frame of the stream.
pub struct Frame {
    pub width: u32,
    pub height: u32,
    /// Bytes per row, at least `width * 4` (PipeWire buffers may pad rows).
    pub stride: usize,
    /// BGRx (or BGRA, alpha ignored) pixels: `stride * height` bytes, B first.
    pub data: Vec<u8>,
    /// What changed since the previous frame; None: everything.
    pub damage: Option<Vec<Rect>>,
}

#[derive(Default)]
struct Slot {
    /// The newest frame the video thread hasn't taken yet.
    next: Option<Frame>,
    /// Buffers of frames the video thread is done with, for the producer to reuse.
    spare: Vec<Vec<u8>>,
    /// Why the stream ended, if it did.
    ended: Option<String>,
}

/// Hands frames from the stream's thread to the video thread (see the module docs).
pub struct FrameQueue {
    slot: Mutex<Slot>,
    /// Readable while a frame (or the end of the stream) waits.
    event: OwnedFd,
    /// voxl is closing the session: the stream ending is expected, not an error.
    closing: std::sync::atomic::AtomicBool,
}

impl FrameQueue {
    pub fn new() -> Result<Self, String> {
        let fd = unsafe { libc::eventfd(0, libc::EFD_NONBLOCK | libc::EFD_CLOEXEC) };
        if fd < 0 {
            return Err(format!("eventfd: {}", std::io::Error::last_os_error()));
        }
        Ok(FrameQueue {
            slot: Mutex::new(Slot::default()),
            // A new descriptor that nothing else owns.
            event: unsafe { OwnedFd::from_raw_fd(fd) },
            closing: Default::default(),
        })
    }

    /// Producer: a buffer of `len` bytes to copy the next frame into (contents
    /// undefined), reusing one the video thread is done with when it can.
    pub fn buffer(&self, len: usize) -> Vec<u8> {
        let mut b = self.slot.lock().spare.pop().unwrap_or_default();
        b.resize(len, 0);
        b
    }

    /// Producer: hands a frame to the video thread, replacing (and merging the damage
    /// of) one it hasn't taken yet.
    pub fn push(&self, mut f: Frame) {
        let mut s = self.slot.lock();
        if let Some(old) = s.next.take() {
            if (old.width, old.height) == (f.width, f.height) {
                f.damage = match (old.damage, f.damage.take()) {
                    (Some(mut a), Some(b)) => {
                        a.extend(b);
                        Some(a)
                    }
                    _ => None,
                };
            }
            s.spare.push(old.data);
        }
        s.next = Some(f);
        drop(s);
        self.signal();
    }

    /// Producer: the stream is gone (portal session closed, PipeWire error); capture
    /// fails with `why`, which ends voxl as an X server going away does.
    pub fn end(&self, why: String) {
        if self.closing.load(std::sync::atomic::Ordering::Relaxed) {
            log::debug!("{why} (closing)");
            return;
        }
        self.slot.lock().ended = Some(why);
        self.signal();
    }

    /// voxl is closing the session (shutdown): the stream ending is no error.
    pub(super) fn closing(&self) {
        self.closing
            .store(true, std::sync::atomic::Ordering::Relaxed);
    }

    fn signal(&self) {
        let _ = nix::unistd::write(&self.event, &1u64.to_ne_bytes());
    }

    fn drain(&self) {
        let _ = nix::unistd::read(&self.event, &mut [0u8; 8]);
    }

    fn recycle(&self, data: Vec<u8>) {
        let mut s = self.slot.lock();
        if s.spare.len() < 2 {
            s.spare.push(data);
        }
    }

    /// Size of the frame waiting, if any.
    fn next_size(&self) -> Option<(u32, u32)> {
        self.slot.lock().next.as_ref().map(|f| (f.width, f.height))
    }

    /// Waits up to `timeout` for a frame.
    fn wait_frame(&self, timeout: Duration) -> Result<Frame, String> {
        let until = Instant::now() + timeout;
        loop {
            {
                let mut s = self.slot.lock();
                if let Some(why) = &s.ended {
                    return Err(why.clone());
                }
                if let Some(f) = s.next.take() {
                    return Ok(f);
                }
            }
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err("portal: no frame from the screen cast stream".into());
            }
            crate::hub::wait_any(&[self.event.as_fd()], left.as_millis().max(1) as i32);
            self.drain();
        }
    }
}

/// Damage bookkeeping from the stream's rectangles: the same rows, macroblocks and
/// `/wait` areas capture_x11.rs keeps for XDamage events.
struct DamageAcc {
    width: u32,
    height: u32,
    /// Rows touched since the last take.
    rows: Option<(u32, u32)>,
    /// Macroblocks (16x16) touched since the last take, row-major.
    mb_dirty: Vec<u8>,
    mb_cols: usize,
}

impl DamageAcc {
    fn new(width: u32, height: u32) -> Self {
        let mb_cols = (width as usize).div_ceil(16);
        DamageAcc {
            width,
            height,
            rows: None,
            mb_dirty: vec![0; mb_cols * (height as usize).div_ceil(16)],
            mb_cols,
        }
    }

    /// Notes a changed rectangle (clipped to the screen) in `state` and here.
    fn add(&mut self, state: &mut CaptureState, x: i32, y: i32, w: u32, h: u32) {
        let top = y.clamp(0, self.height as i32) as u32;
        let bot = (y as i64 + h as i64).clamp(0, self.height as i64) as u32;
        let left = x.clamp(0, self.width as i32) as u32;
        let right = (x as i64 + w as i64).clamp(0, self.width as i64) as u32;
        if bot <= top || right <= left {
            return;
        }
        DAMAGE_EVENTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let (x0, x1) = (left as usize / 16, (right as usize).div_ceil(16));
        for row in (top as usize / 16)..(bot as usize).div_ceil(16) {
            self.mb_dirty[row * self.mb_cols + x0..row * self.mb_cols + x1].fill(1);
        }
        state.changes.push((left, top, right, bot));
        self.rows = Some(match self.rows {
            Some((a, b)) => (a.min(top), b.max(bot)),
            None => (top, bot),
        });
        state.damaged = true;
        state.damaged_at.get_or_insert_with(Instant::now);
    }

    /// Takes the damaged rows as a band aligned to even rows (4:2:0).
    fn take_band(&mut self, state: &mut CaptureState) -> Option<Band> {
        state.damaged = false;
        state.damaged_at = None;
        let (y0, y1) = self.rows.take()?;
        Some(Band {
            y0: y0 & !1,
            y1: ((y1 + 1) & !1).min(self.height),
        })
    }

    fn take_mb_map(&mut self) -> Vec<u8> {
        let n = self.mb_dirty.len();
        std::mem::replace(&mut self.mb_dirty, vec![0; n])
    }
}

pub struct Capturer {
    /// The capture: the frame's size rounded down to even numbers (module docs).
    pub state: CaptureState,
    session: Arc<Session>,
    /// The frame `convert` and `snapshot` read, at the stream's own size.
    frame: Frame,
    damage: DamageAcc,
    resize_pending: bool,
}

/// The capture size for a frame: even (4:2:0), the last column or row left out.
fn even(w: u32, h: u32) -> (u32, u32) {
    (w & !1, h & !1)
}

impl Capturer {
    /// Starts from the stream's newest frame (waiting for the first one). Called again
    /// after each resize: the session and its stream outlive capturers.
    pub fn new(session: &Arc<Session>) -> Result<Self, String> {
        let mut frame = session.frames.wait_frame(Duration::from_secs(10))?;
        if frame.stride < frame.width as usize * 4
            || frame.data.len() < frame.stride * frame.height as usize
        {
            return Err(format!(
                "portal: bad frame {}x{} stride {} ({} bytes)",
                frame.width,
                frame.height,
                frame.stride,
                frame.data.len()
            ));
        }
        let (w, h) = even(frame.width, frame.height);
        if w == 0 || h == 0 {
            return Err(format!(
                "portal: a {}x{} frame is too small to stream",
                frame.width, frame.height
            ));
        }
        if (w, h) != (frame.width, frame.height) {
            log::info!(
                "portal: the stream is {}x{}; streaming {w}x{h} (video needs even sizes)",
                frame.width,
                frame.height
            );
        }
        // Everything is new to this capturer.
        frame.damage = None;
        Ok(Capturer {
            state: CaptureState::new(w, h),
            damage: DamageAcc::new(w, h),
            session: session.clone(),
            frame,
            resize_pending: false,
        })
    }

    /// The stream's own frame size (odd sizes included), what pointer positions map to.
    fn stream_size(&self) -> (u32, u32) {
        (self.frame.width, self.frame.height)
    }

    pub fn fd(&self) -> BorrowedFd<'_> {
        self.session.frames.event.as_fd()
    }

    /// Swaps in the newest frame and notes what changed.
    pub fn pump(&mut self) -> Result<(), String> {
        let q = &self.session.frames;
        q.drain();
        let f = {
            let mut s = q.slot.lock();
            if let Some(why) = &s.ended {
                return Err(why.clone());
            }
            match &s.next {
                Some(f) if (f.width, f.height) != self.stream_size() => {
                    // Left for the next capturer, built at the new size.
                    self.resize_pending = true;
                    return Ok(());
                }
                Some(_) => s.next.take(),
                None => None,
            }
        };
        let Some(mut f) = f else {
            return Ok(());
        };
        let full = [Rect {
            x: 0,
            y: 0,
            w: f.width,
            h: f.height,
        }];
        for r in f.damage.as_deref().unwrap_or(&full) {
            self.damage.add(&mut self.state, r.x, r.y, r.w, r.h);
        }
        f.damage = None;
        let old = std::mem::replace(&mut self.frame, f);
        q.recycle(old.data);
        Ok(())
    }

    pub fn take_damage(&mut self) -> Result<Option<Band>, String> {
        Ok(self.damage.take_band(&mut self.state))
    }

    pub fn take_mb_map(&mut self) -> Vec<u8> {
        self.damage.take_mb_map()
    }

    /// The frame is already whole: `pump` swapped it in.
    pub fn grab(&mut self, _band: Band) -> Result<(), String> {
        Ok(())
    }

    pub fn convert(&self, dst: &mut crate::convert::I420, y0: usize, y1: usize, threads: usize) {
        crate::convert::convert_band(&self.frame.data, self.frame.stride, dst, y0, y1, threads);
    }

    /// The current frame.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, String> {
        self.pump()?;
        let (row, h) = (self.state.width as usize * 4, self.state.height as usize);
        let mut out = Vec::with_capacity(row * h);
        for line in self.frame.data.chunks(self.frame.stride).take(h) {
            out.extend_from_slice(&line[..row]);
        }
        Ok(out)
    }

    pub fn bgrx(&self) -> Option<(&[u8], usize)> {
        Some((&self.frame.data, self.frame.stride))
    }

    pub fn needs_rebuild(&self) -> bool {
        self.resize_pending
    }

    pub fn geometry_changed(&self) -> bool {
        self.session
            .frames
            .next_size()
            .is_some_and(|s| s != self.stream_size())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn damage_acc_matches_rows_blocks_and_changes() {
        let mut st = CaptureState::new(100, 50);
        let mut acc = DamageAcc::new(100, 50);
        assert!(acc.take_band(&mut st).is_none());
        acc.add(&mut st, 20, 3, 10, 10);
        acc.add(&mut st, -5, 40, 200, 30);
        acc.add(&mut st, 10, 10, 0, 5); // empty: ignored
        assert!(st.damaged && st.damaged_at.is_some());
        assert_eq!(st.changes, vec![(20, 3, 30, 13), (0, 40, 100, 50)]);
        let b = acc.take_band(&mut st).unwrap();
        assert_eq!((b.y0, b.y1), (2, 50));
        assert!(!st.damaged && st.damaged_at.is_none());
        let map = acc.take_mb_map();
        // 7 macroblock columns, 4 rows: (20..30, 3..13) is column 1, row 0.
        assert_eq!(map.len(), 7 * 4);
        assert_eq!(map[1], 1);
        assert_eq!(map[0], 0);
        assert!(map[14..].iter().all(|&d| d == 1)); // rows 2-3 (y 32..50), full width
        assert!(acc.take_mb_map().iter().all(|&d| d == 0));
    }

    fn frame(w: u32, damage: Option<Vec<Rect>>) -> Frame {
        Frame {
            width: w,
            height: 4,
            stride: w as usize * 4 + 8,
            data: vec![0; (w as usize * 4 + 8) * 4],
            damage,
        }
    }

    fn r(x: i32) -> Rect {
        Rect {
            x,
            y: 0,
            w: 1,
            h: 1,
        }
    }

    #[test]
    fn newest_frame_wins_with_merged_damage() {
        let q = FrameQueue::new().unwrap();
        q.push(frame(8, Some(vec![r(1)])));
        q.push(frame(8, Some(vec![r(2)])));
        let f = q.wait_frame(Duration::from_millis(10)).unwrap();
        assert_eq!(f.damage, Some(vec![r(1), r(2)]));
        // A full-damage frame in between makes the merged one full.
        q.push(frame(8, Some(vec![r(1)])));
        q.push(frame(8, None));
        q.push(frame(8, Some(vec![r(3)])));
        assert_eq!(
            q.wait_frame(Duration::from_millis(10)).unwrap().damage,
            None
        );
        // A new size doesn't inherit the old size's damage.
        q.push(frame(8, None));
        q.push(frame(16, Some(vec![r(3)])));
        assert_eq!(
            q.wait_frame(Duration::from_millis(10)).unwrap().damage,
            Some(vec![r(3)])
        );
        assert!(q.wait_frame(Duration::from_millis(10)).is_err());
        q.end("gone".into());
        assert_eq!(
            q.wait_frame(Duration::from_millis(10)).err().as_deref(),
            Some("gone")
        );
    }

    fn full(w: u32, h: u32, fill: u8) -> Frame {
        let stride = w as usize * 4 + 12;
        Frame {
            width: w,
            height: h,
            stride,
            data: vec![fill; stride * h as usize],
            damage: None,
        }
    }

    #[test]
    fn odd_sizes_stream_even() {
        let s = Session::for_test(crate::hub::Hub::new());
        s.frames.push(full(1921, 1081, 7));
        let mut c = Capturer::new(&s).unwrap();
        assert_eq!((c.state.width, c.state.height), (1920, 1080));
        assert_eq!(c.stream_size(), (1921, 1081));
        let mut i420 = crate::convert::I420::new(1920, 1080);
        c.convert(&mut i420, 0, 1080, 1);
        assert_eq!(c.snapshot().unwrap().len(), 1920 * 1080 * 4);
        c.state.changes.clear();
        // Another frame of the same (odd) size is taken in, not a resize; damage in the
        // column left out is clipped away.
        let mut f = full(1921, 1081, 8);
        f.damage = Some(vec![Rect {
            x: 1920,
            y: 0,
            w: 1,
            h: 1081,
        }]);
        s.frames.push(f);
        c.pump().unwrap();
        assert!(!c.needs_rebuild() && !c.geometry_changed());
        assert!(c.state.changes.is_empty());
        assert_eq!(c.frame.data[0], 8);
        // A new size is.
        s.frames.push(full(1279, 720, 0));
        c.pump().unwrap();
        assert!(c.needs_rebuild());
        // Too small to stream at all.
        let s = Session::for_test(crate::hub::Hub::new());
        s.frames.push(full(1, 720, 0));
        assert!(Capturer::new(&s).is_err());
    }
}
