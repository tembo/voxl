//! Screen capture with ScreenCaptureKit. Frames arrive as NV12 (converted on the GPU,
//! BT.601 like the Linux path) together with the rectangles that changed, which drive
//! the same damage bookkeeping as XDamage: nothing is converted or encoded while the
//! screen is still, and x264 skips the macroblocks that didn't change.

use super::ffi::*;
use super::stream::{self, OutputType};
use super::Geometry;
use nix::unistd::{read, write};
use objc2_core_foundation::CFString;
use objc2_screen_capture_kit::{
    SCCaptureResolutionType, SCStreamFrameInfoDirtyRects, SCStreamFrameInfoStatus,
};
use parking_lot::Mutex;
use std::ffi::c_void;
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub static DAMAGE_EVENTS: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Copy, Debug)]
pub struct Band {
    pub y0: u32,
    pub y1: u32,
}

/// One retain on an immutable NV12 surface. The encoder may outlive
/// the capture that supplied it, including across a display change.
pub(crate) struct Frame {
    pub(super) pb: CVPixelBufferRef,
}
// Capture frames are retained and immutable until their last owner drops them;
// the only writable frames are freshly allocated, unshared encoder-pool buffers.
// CPU access takes a scoped lock, which outlives every stripe worker using it.
unsafe impl Send for Frame {}

impl Frame {
    /// SAFETY: pb must be a live pixel buffer during the retain.
    pub(super) unsafe fn retain(pb: CVPixelBufferRef) -> Self {
        unsafe { CVPixelBufferRetain(pb) };
        Frame { pb }
    }

    pub(super) fn validate(&self, width: usize, height: usize) -> Result<(), String> {
        unsafe {
            if self.pb.is_null()
                || width == 0
                || height == 0
                || CVPixelBufferGetWidth(self.pb) != width
                || CVPixelBufferGetHeight(self.pb) != height
                || CVPixelBufferGetPixelFormatType(self.pb)
                    != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || !CVPixelBufferIsPlanar(self.pb)
                || CVPixelBufferGetPlaneCount(self.pb) != 2
                || CVPixelBufferGetWidthOfPlane(self.pb, 0) < width
                || CVPixelBufferGetHeightOfPlane(self.pb, 0) < height
                || CVPixelBufferGetWidthOfPlane(self.pb, 1) < width.div_ceil(2)
                || CVPixelBufferGetHeightOfPlane(self.pb, 1) < height.div_ceil(2)
            {
                return Err("unexpected NV12 frame format or dimensions".into());
            }
        }
        Ok(())
    }

    fn lock(&self, width: usize, height: usize, flags: u64) -> Result<PixelLock<'_>, String> {
        self.validate(width, height)?;
        let status = unsafe { CVPixelBufferLockBaseAddress(self.pb, flags) };
        if status != 0 {
            return Err(format!("couldn't lock captured pixels ({status})"));
        }
        let lock = PixelLock { frame: self, flags };
        unsafe {
            let y = CVPixelBufferGetBaseAddressOfPlane(self.pb, 0);
            let uv = CVPixelBufferGetBaseAddressOfPlane(self.pb, 1);
            let ys = CVPixelBufferGetBytesPerRowOfPlane(self.pb, 0);
            let uvs = CVPixelBufferGetBytesPerRowOfPlane(self.pb, 1);
            let chroma_width = width.div_ceil(2).checked_mul(2);
            let y_size = ys.checked_mul(height);
            let uv_size = uvs.checked_mul(height.div_ceil(2));
            if y.is_null()
                || uv.is_null()
                || ys < width
                || chroma_width.is_none_or(|w| uvs < w)
                || y_size.is_none_or(|n| n > isize::MAX as usize)
                || uv_size.is_none_or(|n| n > isize::MAX as usize)
            {
                return Err("invalid NV12 plane addresses or strides".into());
            }
        }
        Ok(lock)
    }

    pub(super) fn read(&self, width: usize, height: usize) -> Result<PixelLock<'_>, String> {
        self.lock(width, height, kCVPixelBufferLock_ReadOnly)
    }

    /// Only call on a newly allocated buffer that has not been shared.
    pub(super) fn write(&self, width: usize, height: usize) -> Result<PixelLock<'_>, String> {
        self.lock(width, height, 0)
    }

    /// Convert a retained capture frame for an encoder that cannot accept it directly.
    pub(crate) fn copy_i420(
        &self,
        dst: &mut crate::convert::I420,
        height: usize,
        threads: usize,
    ) -> Result<(), String> {
        let _lock = self.read(dst.width, height)?;
        unsafe {
            crate::convert::convert_nv12_band(
                CVPixelBufferGetBaseAddressOfPlane(self.pb, 0),
                CVPixelBufferGetBytesPerRowOfPlane(self.pb, 0),
                CVPixelBufferGetBaseAddressOfPlane(self.pb, 1),
                CVPixelBufferGetBytesPerRowOfPlane(self.pb, 1),
                dst,
                0,
                height,
                threads,
            );
        }
        Ok(())
    }
}

pub(super) struct PixelLock<'a> {
    frame: &'a Frame,
    flags: u64,
}

impl Drop for PixelLock<'_> {
    fn drop(&mut self) {
        unsafe { CVPixelBufferUnlockBaseAddress(self.frame.pb, self.flags) };
    }
}

impl Clone for Frame {
    fn clone(&self) -> Self {
        unsafe { Self::retain(self.pb) }
    }
}

impl Drop for Frame {
    fn drop(&mut self) {
        unsafe { CVPixelBufferRelease(self.pb) };
    }
}

/// Handed from the capture queue to the capture thread.
#[derive(Default)]
struct Incoming {
    frame: Option<Frame>,
    refresh: bool,
    invalid_count: u32,
    invalid_since: Option<Instant>,
    /// Changed areas as (x0, y0, x1, y1) in frame pixels.
    rects: Vec<(u32, u32, u32, u32)>,
}

impl Incoming {
    fn invalid_sample(&mut self, now: Instant) {
        self.refresh = true;
        self.invalid_count = self.invalid_count.saturating_add(1);
        self.invalid_since.get_or_insert(now);
    }

    fn needs_rebuild(&self, now: Instant) -> bool {
        self.invalid_count >= 3
            && self
                .invalid_since
                .is_some_and(|since| now.saturating_duration_since(since) >= Duration::from_secs(2))
    }

    // Validate before replacing even a queued frame. After a gap, the next
    // sample's dirty rectangles alone may not describe everything we missed.
    fn push(&mut self, frame: Frame, rects: Vec<(u32, u32, u32, u32)>, w: u32, h: u32) -> bool {
        if let Err(e) = frame.validate(w as usize, h as usize) {
            if !self.refresh {
                log::warn!("discarding ScreenCaptureKit sample: {e}");
            }
            self.invalid_sample(Instant::now());
            return false;
        }
        self.invalid_count = 0;
        self.invalid_since = None;
        self.frame = Some(frame);
        if std::mem::take(&mut self.refresh) {
            self.rects.clear();
            self.rects.push((0, 0, w, h));
        } else {
            self.rects.extend(rects);
        }
        true
    }

    fn take_rects(&mut self, first: bool, width: u32, height: u32) -> Vec<(u32, u32, u32, u32)> {
        // Report the first complete frame to /wait even on a still desktop.
        if first && self.rects.is_empty() {
            self.rects.push((0, 0, width, height));
        }
        std::mem::take(&mut self.rects)
    }
}

pub struct Capturer {
    pub width: u32,
    pub height: u32,
    geometry: Geometry,
    incoming: Arc<Mutex<Incoming>>,
    wake_r: OwnedFd,
    /// Enabled only after the full-display hardware encoder opened successfully.
    pub direct: bool,
    /// Most recent valid sample, including updates with no dirty rectangles.
    current: Option<Frame>,
    pub damaged: bool,
    /// When the first damage since the last take arrived.
    pub damaged_at: Option<Instant>,
    acc: Option<(u32, u32)>,
    mb_dirty: Vec<u8>,
    pub mb_cols: usize,
    /// Areas (x0, y0, x1, y1) changed since the video thread last took them, for `/wait`.
    pub changes: Vec<(u32, u32, u32, u32)>,
    stream: stream::Stream,
    last_check: Instant,
    rebuild: bool,
}

/// Number from a CFNumber value of a frame-info dictionary.
unsafe fn dict_i64(dict: CFDictionaryRef, key: *const c_void) -> Option<i64> {
    let v = CFDictionaryGetValue(dict, key);
    let mut out = 0i64;
    (!v.is_null() && CFNumberGetValue(v, kCFNumberSInt64Type, &mut out as *mut i64 as *mut c_void))
        .then_some(out)
}

impl Capturer {
    pub fn new(_display: Option<&str>) -> Result<Self, String> {
        let display = super::display();
        let (width, height) = super::capture_size(display);
        let geometry = Geometry {
            display,
            bounds: unsafe { CGDisplayBounds(display) },
            width,
        };
        *super::GEOMETRY.lock() = Some(geometry);
        let fps = super::fps();
        let incoming = Arc::new(Mutex::new(Incoming::default()));
        let (wake_r, wake_w) = crate::hub::wake_pipe().map_err(|e| e.to_string())?;
        let debug = std::env::var("VOXL_DEBUG_DAMAGE").is_ok();
        let inc = incoming.clone();
        let (w, h) = (width, height);
        let on_frame = move |sb: CMSampleBufferRef, ty: OutputType| unsafe {
            if ty != OutputType::Screen || !CMSampleBufferIsValid(sb) {
                return;
            }
            let att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
            if att.is_null() || CFArrayGetCount(att) == 0 {
                return;
            }
            let info = CFArrayGetValueAtIndex(att, 0);
            let status_key = SCStreamFrameInfoStatus as *const _ as *const c_void;
            // Only complete frames carry new pixels (idle ones repeat the last).
            if dict_i64(info, status_key) != Some(0) {
                return;
            }
            let pb = CMSampleBufferGetImageBuffer(sb);
            if pb.is_null() {
                inc.lock().invalid_sample(Instant::now());
                let _ = write(&wake_w, &[1u8]);
                return;
            }
            let mut rects = Vec::new();
            let list = CFDictionaryGetValue(info, SCStreamFrameInfoDirtyRects as *const _ as _);
            if list.is_null() {
                rects.push((0, 0, w, h));
            } else {
                for i in 0..CFArrayGetCount(list) {
                    let mut r = CGRect::default();
                    if CGRectMakeWithDictionaryRepresentation(
                        CFArrayGetValueAtIndex(list, i),
                        &mut r,
                    ) {
                        let x0 = r.origin.x.floor().clamp(0.0, w as f64) as u32;
                        let y0 = r.origin.y.floor().clamp(0.0, h as f64) as u32;
                        let x1 = (r.origin.x + r.size.width).ceil().clamp(0.0, w as f64) as u32;
                        let y1 = (r.origin.y + r.size.height).ceil().clamp(0.0, h as f64) as u32;
                        if x1 > x0 && y1 > y0 {
                            rects.push((x0, y0, x1, y1));
                        }
                    }
                }
            }
            if debug {
                log::info!(
                    "frame {}x{} dirty {:?}",
                    CVPixelBufferGetWidth(pb),
                    CVPixelBufferGetHeight(pb),
                    rects
                );
            }
            inc.lock().push(Frame::retain(pb), rects, w, h);
            let _ = write(&wake_w, &[1u8]);
        };
        let stream = stream::start(
            display,
            "capture",
            &[OutputType::Screen],
            |cfg| unsafe {
                cfg.setWidth(width as usize);
                cfg.setHeight(height as usize);
                cfg.setMinimumFrameInterval(objc2_core_media::CMTime {
                    value: 1,
                    timescale: fps as i32,
                    flags: objc2_core_media::CMTimeFlags::Valid,
                    epoch: 0,
                });
                cfg.setPixelFormat(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
                cfg.setColorMatrix(&*(kCGDisplayStreamYCbCrMatrix_ITU_R_601_4 as *const CFString));
                // Convert to sRGB on the GPU: without this, wide-gamut displays (P3) are
                // captured in their native space and shown desaturated as BT.709/sRGB.
                cfg.setColorSpaceName(&*(kCGColorSpaceSRGB as *const CFString));
                // Clients draw the cursor themselves (see desktop.rs), so pointer motion
                // costs no encode and has no stream latency.
                // If the system cursor can't be read, or --show-cursor is set (e.g. for viewers),
                // it has to be in the video.
                cfg.setShowsCursor(super::show_cursor() || !super::desktop::cursor_readable());
                cfg.setCaptureResolution(SCCaptureResolutionType::Best);
                cfg.setQueueDepth(6);
            },
            on_frame,
        )?;
        let mut me = Capturer {
            width,
            height,
            geometry,
            incoming,
            wake_r,
            direct: false,
            current: None,
            damaged: true,
            damaged_at: None,
            acc: None,
            mb_dirty: vec![0; (width as usize).div_ceil(16) * (height as usize).div_ceil(16)],
            mb_cols: (width as usize).div_ceil(16),
            changes: Vec::new(),
            stream,
            last_check: Instant::now(),
            rebuild: false,
        };
        // The stream opens with a full frame; have it before anything is converted.
        let t = Instant::now();
        while me.current.is_none() && t.elapsed() < Duration::from_secs(3) {
            std::thread::sleep(Duration::from_millis(5));
            me.pump()?;
        }
        if me.current.is_none() {
            log::warn!("no frame from ScreenCaptureKit yet");
        }
        log::info!("capturing display {display} with ScreenCaptureKit at {width}x{height}");
        Ok(me)
    }

    pub fn fd(&self) -> BorrowedFd<'_> {
        self.wake_r.as_fd()
    }

    /// Take frames and changed areas that arrived since the last call.
    pub fn pump(&mut self) -> Result<(), String> {
        let mut drain = [0u8; 64];
        while matches!(read(&self.wake_r, &mut drain), Ok(n) if n > 0) {}
        let rects = {
            let mut inc = self.incoming.lock();
            let first = inc.frame.is_some() && self.current.is_none();
            if let Some(f) = inc.frame.take() {
                self.current = Some(f);
            }
            inc.take_rects(first, self.width, self.height)
        };
        for (x0, y0, x1, y1) in rects {
            DAMAGE_EVENTS.fetch_add(1, Ordering::Relaxed);
            let (c0, c1) = (x0 as usize / 16, (x1 as usize).div_ceil(16));
            for row in (y0 as usize / 16)..(y1 as usize).div_ceil(16) {
                self.mb_dirty[row * self.mb_cols + c0..row * self.mb_cols + c1].fill(1);
            }
            self.acc = Some(match self.acc {
                Some((a, b)) => (a.min(y0), b.max(y1)),
                None => (y0, y1),
            });
            self.changes.push((x0, y0, x1, y1));
            self.damaged = true;
            self.damaged_at.get_or_insert_with(Instant::now);
        }
        if self.last_check.elapsed() >= Duration::from_secs(1) {
            self.last_check = Instant::now();
            // Resolution changed (System Settings, another display arrangement).
            let b = unsafe { CGDisplayBounds(self.geometry.display) };
            if b.size != self.geometry.bounds.size
                || super::capture_size(self.geometry.display) != (self.width, self.height)
            {
                log::info!("display changed; restarting capture");
                self.rebuild = true;
            } else if b.origin != self.geometry.bounds.origin {
                self.geometry.bounds = b;
                *super::GEOMETRY.lock() = Some(self.geometry);
            }
        }
        Ok(())
    }

    /// Take accumulated damage as a row band.
    pub fn take_damage(&mut self) -> Result<Option<Band>, String> {
        self.damaged = false;
        self.damaged_at = None;
        let Some((y0, y1)) = self.acc.take() else {
            return Ok(None);
        };
        Ok(Some(Band {
            y0: y0 & !1,
            y1: ((y1 + 1) & !1).min(self.height),
        }))
    }

    /// Take the dirty-macroblock map accumulated with the current damage.
    pub fn take_mb_map(&mut self) -> Vec<u8> {
        let n = self.mb_dirty.len();
        std::mem::replace(&mut self.mb_dirty, vec![0; n])
    }

    pub fn full(&self) -> Band {
        Band {
            y0: 0,
            y1: self.height,
        }
    }

    /// ScreenCaptureKit already supplied the whole screen in pump().
    pub fn grab(&mut self, _band: Band) -> Result<(), String> {
        Ok(())
    }

    pub fn latest_frame(&self) -> Option<&Frame> {
        self.current.as_ref()
    }

    /// Retry the entire image after a failed read, including on a still desktop.
    pub fn invalidate(&mut self) {
        self.acc = Some((0, self.height));
        self.damaged = true;
    }

    fn current_frame(&self) -> Result<&Frame, String> {
        self.latest_frame()
            .ok_or_else(|| "no ScreenCaptureKit frame yet".into())
    }

    /// Convert rows [y0, y1) of the current frame into `dst`.
    pub fn convert(
        &self,
        dst: &mut crate::convert::I420,
        y0: usize,
        y1: usize,
        threads: usize,
    ) -> Result<(), String> {
        let f = self.current_frame()?;
        let _lock = f.read(self.width as usize, self.height as usize)?;
        unsafe {
            let pb = f.pb;
            crate::convert::convert_nv12_band(
                CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                CVPixelBufferGetBaseAddressOfPlane(pb, 1),
                CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
                dst,
                y0,
                y1.min(self.height as usize),
                threads,
            );
        }
        Ok(())
    }

    /// The current frame as packed BGRX (`width * 4` bytes per row), for screenshots.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, String> {
        self.pump()?;
        let (w, h) = (self.width as usize, self.height as usize);
        let f = self.current_frame()?;
        let _lock = f.read(w, h)?;
        let mut out = vec![0u8; w * h * 4];
        unsafe {
            let pb = f.pb;
            let (ys, uvs) = (
                CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
            );
            let y = std::slice::from_raw_parts(CVPixelBufferGetBaseAddressOfPlane(pb, 0), ys * h);
            let uv = std::slice::from_raw_parts(
                CVPixelBufferGetBaseAddressOfPlane(pb, 1),
                uvs * h.div_ceil(2),
            );
            crate::convert::nv12_to_bgrx(y, ys, uv, uvs, w, h, &mut out);
        }
        Ok(out)
    }

    /// Frames are NV12 here, so the BGRX debug marker probe doesn't apply.
    pub fn bgrx(&self) -> Option<(&[u8], usize)> {
        None
    }

    /// The display changed or the stream ended: capture must be set up again.
    pub fn needs_rebuild(&self) -> bool {
        self.rebuild
            || self.stream.stopped.load(Ordering::Relaxed)
            || self.incoming.lock().needs_rebuild(Instant::now())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_samples_preserve_queued_pixels_and_force_a_full_refresh() {
        fn sample(width: usize, format: u32) -> Frame {
            extern "C" {
                fn CVPixelBufferCreate(
                    allocator: *const c_void,
                    width: usize,
                    height: usize,
                    format: u32,
                    attrs: *const c_void,
                    out: *mut CVPixelBufferRef,
                ) -> i32;
            }
            let mut pb = std::ptr::null_mut();
            let status = unsafe {
                CVPixelBufferCreate(
                    std::ptr::null(),
                    width,
                    32,
                    format,
                    std::ptr::null(),
                    &mut pb,
                )
            };
            assert_eq!(status, 0);
            assert!(!pb.is_null());
            Frame { pb }
        }
        let mut inc = Incoming::default();
        let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        let good = sample(64, nv12);
        assert!(inc.push(good.clone(), vec![(2, 3, 4, 5)], 64, 32));
        assert!(!inc.push(sample(128, nv12), vec![], 64, 32));
        let bgra = sample(64, 0x4247_5241);
        assert!(bgra.read(64, 32).is_err());
        assert!(!inc.push(bgra, vec![], 64, 32));
        assert_eq!(inc.frame.take().unwrap().pb, good.pb);
        assert_eq!(inc.take_rects(false, 64, 32), [(2, 3, 4, 5)]);
        assert!(inc.push(sample(64, nv12), vec![], 64, 32));
        assert_eq!(inc.invalid_count, 0);
        assert!(inc.invalid_since.is_none());
        assert_ne!(inc.frame.take().unwrap().pb, good.pb);
        assert_eq!(inc.take_rects(false, 64, 32), [(0, 0, 64, 32)]);
    }

    #[test]
    fn only_first_sample_needs_damage_on_a_still_display() {
        let mut incoming = Incoming::default();
        assert_eq!(incoming.take_rects(true, 64, 32), [(0, 0, 64, 32)]);
        assert!(incoming.take_rects(false, 64, 32).is_empty());
        incoming.rects.push((2, 3, 4, 5));
        assert_eq!(incoming.take_rects(true, 64, 32), [(2, 3, 4, 5)]);
    }

    #[test]
    fn repeated_invalid_complete_samples_trigger_bounded_recovery() {
        let mut incoming = Incoming::default();
        let now = Instant::now();
        incoming.invalid_sample(now);
        incoming.invalid_sample(now);
        assert!(!incoming.needs_rebuild(now + Duration::from_secs(3)));
        incoming.invalid_sample(now + Duration::from_secs(1));
        assert!(!incoming.needs_rebuild(now + Duration::from_secs(1)));
        assert!(incoming.needs_rebuild(now + Duration::from_secs(2)));
    }
}
