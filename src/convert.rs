//! Conversion of captured frames to I420, split across a persistent worker pool by
//! row bands (or dirty macroblock rectangles): BGRX via libyuv on Linux and Windows,
//! NV12 (already YUV, from ScreenCaptureKit) on macOS.

use parking_lot::{Condvar, Mutex};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

#[cfg(not(target_os = "macos"))]
extern "C" {
    fn ARGBToI420(
        src_argb: *const u8,
        src_stride_argb: i32,
        dst_y: *mut u8,
        dst_stride_y: i32,
        dst_u: *mut u8,
        dst_stride_u: i32,
        dst_v: *mut u8,
        dst_stride_v: i32,
        width: i32,
        height: i32,
    ) -> i32;
}

pub struct I420 {
    pub width: usize,
    pub height: usize,
    pub y: Vec<u8>,
    pub u: Vec<u8>,
    pub v: Vec<u8>,
}

impl I420 {
    pub fn new(width: usize, height: usize) -> Self {
        let cw = width.div_ceil(2);
        let ch = height.div_ceil(2);
        I420 {
            width,
            height,
            y: vec![16; width * height],
            u: vec![128; cw * ch],
            v: vec![128; cw * ch],
        }
    }
    pub fn stride_uv(&self) -> usize {
        self.width.div_ceil(2)
    }
}

/// Per-macroblock dirty generation map: any macroblock `i` with `versions[i] > held`
/// needs to be converted into the destination `I420` buffer.
#[derive(Clone, Copy)]
pub struct DirtyMap<'a> {
    pub versions: &'a [u32],
    pub held: u32,
    pub cols: usize,
}

#[derive(Clone, Copy)]
struct SendPtr(*mut u8);
unsafe impl Send for SendPtr {}
unsafe impl Sync for SendPtr {}
impl SendPtr {
    fn get(self) -> *mut u8 {
        self.0
    }
}

struct PoolState {
    gen: u64,
    active: usize,
    run: Option<unsafe fn(*const (), usize)>,
    ctx: usize,
    shutdown: bool,
}

struct PoolShared {
    state: Mutex<PoolState>,
    wake: Condvar,
    done_lock: Mutex<()>,
    done_wake: Condvar,
    done: AtomicUsize,
}

/// Persistent worker pool for frame conversion, avoiding per-frame OS thread creation.
pub struct ConvertPool {
    shared: Arc<PoolShared>,
    workers: Vec<std::thread::JoinHandle<()>>,
    /// Reusable scratch buffer for coalescing dirty macroblock rectangles.
    rects: Vec<MbRect>,
}

#[derive(Clone, Copy)]
struct MbRect {
    x0: usize,
    x1: usize,
    y0: usize,
    y1: usize,
}

#[cfg(not(target_os = "macos"))]
unsafe fn convert_bgra_y_only_row(
    src_row: *const u8,
    src_stride: usize,
    dst_y_row: *mut u8,
    dst_stride_y: usize,
    pw: usize,
) {
    // Convert a single odd-boundary row's luma via libyuv while discarding chroma into a
    // stack scratch buffer so chroma rows straddling the band edge stay untouched.
    let mut u_tmp = [0u8; 256];
    let mut v_tmp = [0u8; 256];
    let mut off = 0;
    while off < pw {
        let chunk = (pw - off).min(512);
        let cw = chunk.div_ceil(2) as i32;
        ARGBToI420(
            src_row.add(off * 4),
            src_stride as i32,
            dst_y_row.add(off),
            dst_stride_y as i32,
            u_tmp.as_mut_ptr(),
            cw,
            v_tmp.as_mut_ptr(),
            cw,
            chunk as i32,
            1,
        );
        off += chunk;
    }
}

fn clamp_rect(r: MbRect, w: usize, y0: usize, y1: usize) -> Option<(usize, usize, usize, usize)> {
    let px = r.x0 * 16;
    if px >= w {
        return None;
    }
    let pw = ((r.x1 - r.x0) * 16).min(w - px);
    let py0 = (r.y0 * 16).max(y0);
    let py1 = (r.y1 * 16).min(y1);
    (pw > 0 && py0 < py1).then_some((px, py0, pw, py1))
}

impl ConvertPool {
    pub fn new(threads: usize) -> Self {
        let bg = threads.saturating_sub(1);
        let shared = Arc::new(PoolShared {
            state: Mutex::new(PoolState {
                gen: 0,
                active: 0,
                run: None,
                ctx: 0,
                shutdown: false,
            }),
            wake: Condvar::new(),
            done_lock: Mutex::new(()),
            done_wake: Condvar::new(),
            done: AtomicUsize::new(0),
        });
        let mut workers = Vec::with_capacity(bg);
        for id in 0..bg {
            let s = shared.clone();
            workers.push(
                std::thread::Builder::new()
                    .name(format!("conv-{id}"))
                    .spawn(move || worker_loop(id, s))
                    .unwrap(),
            );
        }
        ConvertPool {
            shared,
            workers,
            rects: Vec::with_capacity(32),
        }
    }

    pub fn threads(&self) -> usize {
        self.workers.len() + 1
    }

    /// Runs `f(0..n)` across up to `self.threads()` threads, running the last chunk on
    /// the calling thread. Blocks until every chunk completes.
    fn dispatch<F: Fn(usize) + Sync>(&self, n: usize, f: &F) {
        let n = n.clamp(1, self.threads());
        if n == 1 {
            f(0);
            return;
        }
        unsafe fn call<F: Fn(usize) + Sync>(ctx: *const (), id: usize) {
            (*(ctx as *const F))(id);
        }
        let bg = n - 1;
        self.shared.done.store(0, Ordering::Relaxed);
        {
            let mut st = self.shared.state.lock();
            st.active = bg;
            st.run = Some(call::<F>);
            st.ctx = (f as *const F) as usize;
            st.gen += 1;
            self.shared.wake.notify_all();
        }
        // Guard ensures background workers finish before `f` goes out of scope even on panic.
        struct WaitGuard<'a> {
            shared: &'a PoolShared,
            bg: usize,
        }
        impl Drop for WaitGuard<'_> {
            fn drop(&mut self) {
                for _ in 0..64 {
                    if self.shared.done.load(Ordering::Acquire) == self.bg {
                        return;
                    }
                    std::hint::spin_loop();
                }
                let mut g = self.shared.done_lock.lock();
                while self.shared.done.load(Ordering::Acquire) < self.bg {
                    self.shared.done_wake.wait(&mut g);
                }
            }
        }
        let _guard = WaitGuard {
            shared: &self.shared,
            bg,
        };
        f(bg);
    }

    /// Runs `run(a, b)` over row chunks of `[y0, y1)` with even-aligned internal splits.
    fn split_rows(&self, y0: usize, y1: usize, run: impl Fn(usize, usize) + Sync) {
        let rows = y1 - y0;
        if rows == 0 {
            return;
        }
        let n = self.threads().clamp(1, (rows / 64).max(1));
        if n == 1 {
            run(y0, y1);
            return;
        }
        let chunk = (rows.div_ceil(n) + 1) & !1;
        let parts = rows.div_ceil(chunk);
        self.dispatch(parts, &|id| {
            let a = if id == 0 { y0 } else { (y0 + id * chunk) & !1 };
            if a < y1 {
                let b = if id + 1 == parts {
                    y1
                } else {
                    ((y0 + (id + 1) * chunk) & !1).min(y1)
                };
                if a < b {
                    run(a, b);
                }
            }
        });
    }

    /// Coalesces dirty macroblocks in row range `[y0, y1)` into vertical rectangles.
    /// Returns `None` if more than half the band is dirty (full-band conversion is faster).
    fn collect_dirty_rects(&mut self, y0: usize, y1: usize, dirty: DirtyMap<'_>) -> Option<usize> {
        let cols = dirty.cols;
        if cols == 0 {
            return Some(0);
        }
        let r0 = y0 / 16;
        let r1 = y1.div_ceil(16).min(dirty.versions.len() / cols);
        if r1 <= r0 {
            return Some(0);
        }
        let band_mbs = (r1 - r0) * cols;
        self.rects.clear();
        let mut dirty_mbs = 0usize;
        let mut prev_start = 0usize;
        for ry in r0..r1 {
            let row = &dirty.versions[ry * cols..(ry + 1) * cols];
            let cur_start = self.rects.len();
            let mut x = 0;
            while x < cols {
                if row[x] <= dirty.held {
                    x += 1;
                    continue;
                }
                let x0 = x;
                x += 1;
                while x < cols && row[x] > dirty.held {
                    x += 1;
                }
                dirty_mbs += x - x0;
                // Extend a matching rectangle from the immediately preceding row if one exists.
                let mut merged = false;
                for r in &mut self.rects[prev_start..cur_start] {
                    if r.x0 == x0 && r.x1 == x && r.y1 == ry {
                        r.y1 = ry + 1;
                        merged = true;
                        break;
                    }
                }
                if !merged {
                    self.rects.push(MbRect {
                        x0,
                        x1: x,
                        y0: ry,
                        y1: ry + 1,
                    });
                }
            }
            // If every run merged into `prev_start..cur_start`, keep that range as the
            // active frontier for the next row; otherwise advance to the newly added runs.
            if self.rects.len() > cur_start {
                prev_start = cur_start;
            }
            // Bail out early if the band is mostly dirty: full-width SIMD is faster.
            if dirty_mbs * 2 >= band_mbs {
                return None;
            }
        }
        Some(dirty_mbs)
    }

    fn convert_regions(
        &mut self,
        w: usize,
        h: usize,
        y0: usize,
        y1: usize,
        dirty: Option<DirtyMap<'_>>,
        rect_convert: impl Fn(usize, usize, usize, usize) + Sync,
    ) {
        let y1 = y1.min(h);
        if y1 <= y0 {
            return;
        }
        if let Some(d) = dirty {
            if let Some(dirty_mbs) = self.collect_dirty_rects(y0, y1, d) {
                if dirty_mbs == 0 {
                    return;
                }
                let rects = &self.rects;
                // Small/medium updates (< 512 Ki pixels, e.g. 640x360 or two 512x256
                // regions) convert faster inline than waking sleeping worker threads.
                let total_px = dirty_mbs * 256;
                if total_px < 512 * 1024 || self.threads() == 1 {
                    for &r in rects {
                        if let Some((px, py0, pw, py1)) = clamp_rect(r, w, y0, y1) {
                            rect_convert(px, py0, pw, py1 - py0);
                        }
                    }
                    return;
                }
                if rects.len() == 1 {
                    if let Some((px, py0, pw, py1)) = clamp_rect(rects[0], w, y0, y1) {
                        self.split_rows(py0, py1, |a, b| rect_convert(px, a, pw, b - a));
                    }
                    return;
                }
                // Multiple rects: distribute across workers.
                let n = self.threads().min(rects.len());
                self.dispatch(n, &|id| {
                    let mut i = id;
                    while i < rects.len() {
                        if let Some((px, py0, pw, py1)) = clamp_rect(rects[i], w, y0, y1) {
                            rect_convert(px, py0, pw, py1 - py0);
                        }
                        i += n;
                    }
                });
                return;
            }
        }

        self.split_rows(y0, y1, |a, b| rect_convert(0, a, w, b - a));
    }

    /// Convert rows `[y0, y1)` of `src` into `dst`, restricting work to macroblocks newer
    /// than `dirty.held` when fewer than half the band changed. Rows outside `[y0, y1)`
    /// (and chroma row pairs straddling an odd boundary) are never written.
    #[cfg(not(target_os = "macos"))]
    pub fn convert_band(
        &mut self,
        src: &[u8],
        src_stride: usize,
        dst: &mut I420,
        y0: usize,
        y1: usize,
        dirty: Option<DirtyMap<'_>>,
    ) {
        let w = dst.width;
        let h = dst.height;
        let y1 = y1.min(h);
        if y1 <= y0 {
            return;
        }
        let suv = dst.stride_uv();
        let (yp, up, vp) = (
            SendPtr(dst.y.as_mut_ptr()),
            SendPtr(dst.u.as_mut_ptr()),
            SendPtr(dst.v.as_mut_ptr()),
        );
        let src_p = SendPtr(src.as_ptr() as *mut u8);

        self.convert_regions(w, h, y0, y1, dirty, |px, py, pw, ph| unsafe {
            let py1 = py + ph;
            let even_y0 = (py + 1) & !1;
            let even_y1 = if py1 == h { h } else { py1 & !1 };
            if even_y0 < even_y1 {
                if py < even_y0 {
                    convert_bgra_y_only_row(
                        src_p.get().add(py * src_stride + px * 4),
                        src_stride,
                        yp.get().add(py * w + px),
                        w,
                        pw,
                    );
                }
                ARGBToI420(
                    src_p.get().add(even_y0 * src_stride + px * 4),
                    src_stride as i32,
                    yp.get().add(even_y0 * w + px),
                    w as i32,
                    up.get().add((even_y0 / 2) * suv + px / 2),
                    suv as i32,
                    vp.get().add((even_y0 / 2) * suv + px / 2),
                    suv as i32,
                    pw as i32,
                    (even_y1 - even_y0) as i32,
                );
                if even_y1 < py1 {
                    convert_bgra_y_only_row(
                        src_p.get().add(even_y1 * src_stride + px * 4),
                        src_stride,
                        yp.get().add(even_y1 * w + px),
                        w,
                        pw,
                    );
                }
            } else {
                for r in py..py1 {
                    convert_bgra_y_only_row(
                        src_p.get().add(r * src_stride + px * 4),
                        src_stride,
                        yp.get().add(r * w + px),
                        w,
                        pw,
                    );
                }
            }
        });
    }

    /// Copy rows `[y0, y1)` of an NV12 frame into `dst`: the luma rows as they are, the
    /// interleaved chroma split into U and V. Rows outside `[y0, y1)` (and chroma row
    /// pairs straddling an odd boundary) are never written.
    #[cfg(any(target_os = "macos", test))]
    #[allow(clippy::too_many_arguments)]
    pub fn convert_nv12_band(
        &mut self,
        src_y: *const u8,
        stride_y: usize,
        src_uv: *const u8,
        stride_uv: usize,
        dst: &mut I420,
        y0: usize,
        y1: usize,
        dirty: Option<DirtyMap<'_>>,
    ) {
        let w = dst.width;
        let h = dst.height;
        let y1 = y1.min(h);
        if y1 <= y0 {
            return;
        }
        let suv = dst.stride_uv();
        let (yp, up, vp) = (
            SendPtr(dst.y.as_mut_ptr()),
            SendPtr(dst.u.as_mut_ptr()),
            SendPtr(dst.v.as_mut_ptr()),
        );
        let (sy, suv_src) = (SendPtr(src_y as *mut u8), SendPtr(src_uv as *mut u8));

        self.convert_regions(w, h, y0, y1, dirty, |px, py, pw, ph| unsafe {
            let py1 = py + ph;
            let cw = pw.div_ceil(2);
            let cx = px / 2;
            for r in py..py1 {
                std::ptr::copy_nonoverlapping(
                    sy.get().add(r * stride_y + px),
                    yp.get().add(r * w + px),
                    pw,
                );
            }
            let cy0 = py.div_ceil(2);
            let cy1 = if py1 == h { h.div_ceil(2) } else { py1 / 2 };
            for r in cy0..cy1 {
                let src =
                    std::slice::from_raw_parts(suv_src.get().add(r * stride_uv + cx * 2), cw * 2);
                let u = std::slice::from_raw_parts_mut(up.get().add(r * suv + cx), cw);
                let v = std::slice::from_raw_parts_mut(vp.get().add(r * suv + cx), cw);
                for ((uv, u), v) in src.chunks_exact(2).zip(u.iter_mut()).zip(v.iter_mut()) {
                    *u = uv[0];
                    *v = uv[1];
                }
            }
        });
    }
}

impl Drop for ConvertPool {
    fn drop(&mut self) {
        {
            let mut st = self.shared.state.lock();
            st.shutdown = true;
            self.shared.wake.notify_all();
        }
        for w in self.workers.drain(..) {
            let _ = w.join();
        }
    }
}

fn worker_loop(id: usize, shared: Arc<PoolShared>) {
    let mut seen = 0u64;
    loop {
        let (run, ctx, active) = {
            let mut st = shared.state.lock();
            while !st.shutdown && st.gen == seen {
                shared.wake.wait(&mut st);
            }
            if st.shutdown {
                return;
            }
            seen = st.gen;
            (st.run, st.ctx, st.active)
        };
        if id < active {
            if let Some(f) = run {
                unsafe { f(ctx as *const (), id) };
            }
            if shared.done.fetch_add(1, Ordering::Release) + 1 == active {
                let _g = shared.done_lock.lock();
                shared.done_wake.notify_one();
            }
        }
    }
}

/// An NV12 frame (BT.601 limited range, as ScreenCaptureKit delivers it) as packed BGRX.
#[cfg(target_os = "macos")]
pub fn nv12_to_bgrx(
    y: &[u8],
    y_stride: usize,
    uv: &[u8],
    uv_stride: usize,
    w: usize,
    h: usize,
    out: &mut [u8],
) {
    let clamp = |v: i32| (v >> 8).clamp(0, 255) as u8;
    for (row, line) in out.chunks_exact_mut(w * 4).take(h).enumerate() {
        let (yr, cr) = (&y[row * y_stride..][..w], &uv[(row / 2) * uv_stride..]);
        for (x, px) in line.chunks_exact_mut(4).enumerate() {
            let c = 298 * (yr[x] as i32 - 16);
            let d = cr[x / 2 * 2] as i32 - 128;
            let e = cr[x / 2 * 2 + 1] as i32 - 128;
            px[0] = clamp(c + 516 * d + 128);
            px[1] = clamp(c - 100 * d - 208 * e + 128);
            px[2] = clamp(c + 409 * e + 128);
            px[3] = 255;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(not(target_os = "macos"))]
    fn make_bgrx(w: usize, h: usize, seed: u8) -> Vec<u8> {
        let mut buf = vec![0u8; w * h * 4];
        for y in 0..h {
            for x in 0..w {
                let i = (y * w + x) * 4;
                buf[i] = ((x * 3 + y * 5) as u8).wrapping_add(seed);
                buf[i + 1] = (((x * 7) ^ (y * 11)) as u8).wrapping_add(seed.wrapping_mul(3));
                buf[i + 2] = ((x + y * 13) as u8).wrapping_add(seed.wrapping_mul(7));
                buf[i + 3] = 255;
            }
        }
        buf
    }

    fn make_nv12(
        w: usize,
        h: usize,
        stride_y: usize,
        stride_uv: usize,
        seed: u8,
    ) -> (Vec<u8>, Vec<u8>) {
        let ch = h.div_ceil(2);
        let cw = w.div_ceil(2);
        let mut y_plane = vec![0xaa; stride_y * h];
        let mut uv_plane = vec![0x55; stride_uv * ch];
        for y in 0..h {
            for x in 0..w {
                y_plane[y * stride_y + x] = ((x * 3 + y * 5) as u8).wrapping_add(seed);
            }
        }
        for y in 0..ch {
            for x in 0..cw {
                let i = y * stride_uv + x * 2;
                uv_plane[i] = (((x * 7) ^ (y * 11)) as u8).wrapping_add(seed.wrapping_mul(3));
                uv_plane[i + 1] = ((x + y * 13) as u8).wrapping_add(seed.wrapping_mul(7));
            }
        }
        (y_plane, uv_plane)
    }

    #[test]
    fn dirty_rect_nv12_conversion_is_bit_exact() {
        for (w, h) in [
            (2560usize, 1600usize),
            (1920, 1080),
            (1366, 770),
            (333, 211),
        ] {
            // Pad strides to 64 bytes, matching macOS CVPixelBuffer row alignment.
            let stride_y = (w + 63) & !63;
            let stride_uv = (w.div_ceil(2) * 2 + 63) & !63;
            let (mut src_y, mut src_uv) = make_nv12(w, h, stride_y, stride_uv, 1);
            let mut pool = ConvertPool::new(4);
            let mut full = I420::new(w, h);
            let mut partial = I420::new(w, h);

            // Initial full frame into both.
            pool.convert_nv12_band(
                src_y.as_ptr(),
                stride_y,
                src_uv.as_ptr(),
                stride_uv,
                &mut full,
                0,
                h,
                None,
            );
            pool.convert_nv12_band(
                src_y.as_ptr(),
                stride_y,
                src_uv.as_ptr(),
                stride_uv,
                &mut partial,
                0,
                h,
                None,
            );

            // Exercise both inline (<512 Ki px) and multi-threaded (>512 Ki px) dirty paths
            // as well as non-mod-16 right/bottom edges.
            let cols = w.div_ceil(16);
            let rows = h.div_ceil(16);
            let mut versions = vec![1u32; cols * rows];
            let small_rects = [
                (16usize, 16usize, 96usize.min(w), 80usize.min(h)),
                (w.saturating_sub(70), h.saturating_sub(50), w, h),
            ];
            let large_rects = [
                (32usize, 32usize, 960usize.min(w), 480usize.min(h)),
                (w.saturating_sub(640), h.saturating_sub(320), w, h),
            ];
            type Rect = (usize, usize, usize, usize);
            let cases: &[(&[Rect], u32)] = if w >= 1920 {
                &[(&small_rects, 2), (&large_rects, 3)]
            } else {
                &[(&small_rects, 2)]
            };

            for &(rects, next_ver) in cases {
                for &(x0, y0, x1, y1) in rects {
                    for y in y0..y1 {
                        for x in x0..x1 {
                            src_y[y * stride_y + x] ^= 0x5a;
                        }
                    }
                    for y in (y0 / 2)..y1.div_ceil(2) {
                        for x in (x0 / 2)..x1.div_ceil(2) {
                            let i = y * stride_uv + x * 2;
                            src_uv[i] = src_uv[i].wrapping_add(37);
                            src_uv[i + 1] ^= 0xa5;
                        }
                    }
                    for ry in (y0 / 16)..y1.div_ceil(16) {
                        for rx in (x0 / 16)..x1.div_ceil(16) {
                            versions[ry * cols + rx] = next_ver;
                        }
                    }
                }

                pool.convert_nv12_band(
                    src_y.as_ptr(),
                    stride_y,
                    src_uv.as_ptr(),
                    stride_uv,
                    &mut full,
                    0,
                    h,
                    None,
                );
                pool.convert_nv12_band(
                    src_y.as_ptr(),
                    stride_y,
                    src_uv.as_ptr(),
                    stride_uv,
                    &mut partial,
                    0,
                    h,
                    Some(DirtyMap {
                        versions: &versions,
                        held: next_ver - 1,
                        cols,
                    }),
                );
                assert_eq!(
                    partial.y, full.y,
                    "NV12 Y mismatch at {w}x{h} ver {next_ver}"
                );
                assert_eq!(
                    partial.u, full.u,
                    "NV12 U mismatch at {w}x{h} ver {next_ver}"
                );
                assert_eq!(
                    partial.v, full.v,
                    "NV12 V mismatch at {w}x{h} ver {next_ver}"
                );
            }
        }
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn dirty_rect_conversion_is_bit_exact() {
        for (w, h) in [
            (2560usize, 1600usize),
            (1920, 1080),
            (1366, 770),
            (333, 211),
        ] {
            let mut src = make_bgrx(w, h, 1);
            let mut pool = ConvertPool::new(4);
            let mut full = I420::new(w, h);
            let mut partial = I420::new(w, h);
            // Initial full frame into both.
            pool.convert_band(&src, w * 4, &mut full, 0, h, None);
            pool.convert_band(&src, w * 4, &mut partial, 0, h, None);

            // Modify two disjoint regions (including right/bottom edges) and update dirty map.
            let cols = w.div_ceil(16);
            let rows = h.div_ceil(16);
            let mut versions = vec![1u32; cols * rows];
            let rects = [
                (16usize, 16usize, 96usize.min(w), 80usize.min(h)),
                (w.saturating_sub(70), h.saturating_sub(50), w, h),
            ];
            for &(x0, y0, x1, y1) in &rects {
                for y in y0..y1 {
                    for x in x0..x1 {
                        let i = (y * w + x) * 4;
                        src[i] ^= 0x5a;
                        src[i + 1] = src[i + 1].wrapping_add(37);
                        src[i + 2] ^= 0xa5;
                    }
                }
                for ry in (y0 / 16)..y1.div_ceil(16) {
                    for rx in (x0 / 16)..x1.div_ceil(16) {
                        versions[ry * cols + rx] = 2;
                    }
                }
            }

            pool.convert_band(&src, w * 4, &mut full, 0, h, None);
            pool.convert_band(
                &src,
                w * 4,
                &mut partial,
                0,
                h,
                Some(DirtyMap {
                    versions: &versions,
                    held: 1,
                    cols,
                }),
            );
            assert_eq!(partial.y, full.y, "Y mismatch at {w}x{h}");
            assert_eq!(partial.u, full.u, "U mismatch at {w}x{h}");
            assert_eq!(partial.v, full.v, "V mismatch at {w}x{h}");
        }
    }

    fn assert_band_sentinels(
        dst: &I420,
        expected: &I420,
        y0: usize,
        y1: usize,
        dirty_px_rects: &[(usize, usize, usize, usize)],
        sentinel: (u8, u8, u8),
        label: &str,
    ) {
        let (w, h) = (dst.width, dst.height);
        let suv = dst.stride_uv();
        let ch = h.div_ceil(2);
        let cy0 = y0.div_ceil(2);
        let cy1 = if y1 == h { ch } else { y1 / 2 };

        for y in 0..h {
            let row = &dst.y[y * w..(y + 1) * w];
            if y < y0 || y >= y1 {
                let bad = row.iter().filter(|&&b| b != sentinel.0).count();
                assert_eq!(
                    bad, 0,
                    "{label}: luma row {y} outside [{y0}, {y1}) had {bad} overwritten bytes"
                );
            } else {
                for (x, &actual) in row.iter().enumerate() {
                    let in_dirty = dirty_px_rects
                        .iter()
                        .any(|&(rx0, ry0, rx1, ry1)| x >= rx0 && x < rx1 && y >= ry0 && y < ry1);
                    let want = if in_dirty {
                        expected.y[y * w + x]
                    } else {
                        sentinel.0
                    };
                    assert_eq!(
                        actual, want,
                        "{label}: luma ({x}, {y}) mismatch inside [{y0}, {y1})"
                    );
                }
            }
        }

        for cy in 0..ch {
            let u_row = &dst.u[cy * suv..(cy + 1) * suv];
            let v_row = &dst.v[cy * suv..(cy + 1) * suv];
            if cy < cy0 || cy >= cy1 {
                let bad_u = u_row.iter().filter(|&&b| b != sentinel.1).count();
                let bad_v = v_row.iter().filter(|&&b| b != sentinel.2).count();
                assert_eq!(
                    bad_u, 0,
                    "{label}: U chroma row {cy} outside [{cy0}, {cy1}) (band [{y0}, {y1})) had {bad_u} overwritten bytes"
                );
                assert_eq!(
                    bad_v, 0,
                    "{label}: V chroma row {cy} outside [{cy0}, {cy1}) (band [{y0}, {y1})) had {bad_v} overwritten bytes"
                );
            } else {
                for cx in 0..suv {
                    let px = cx * 2;
                    let py = cy * 2;
                    let in_dirty = dirty_px_rects.iter().any(|&(rx0, ry0, rx1, ry1)| {
                        px >= rx0 && px < rx1 && py >= ry0 && py < ry1
                    });
                    let (want_u, want_v) = if in_dirty {
                        (expected.u[cy * suv + cx], expected.v[cy * suv + cx])
                    } else {
                        (sentinel.1, sentinel.2)
                    };
                    assert_eq!(
                        u_row[cx], want_u,
                        "{label}: U chroma ({cx}, {cy}) mismatch inside [{y0}, {y1})"
                    );
                    assert_eq!(
                        v_row[cx], want_v,
                        "{label}: V chroma ({cx}, {cy}) mismatch inside [{y0}, {y1})"
                    );
                }
            }
        }
    }

    fn make_sentinel_i420(w: usize, h: usize, sentinel: (u8, u8, u8)) -> I420 {
        let mut img = I420::new(w, h);
        img.y.fill(sentinel.0);
        img.u.fill(sentinel.1);
        img.v.fill(sentinel.2);
        img
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn dirty_rect_bgra_respects_band_bounds() {
        let sentinel = (0xFE, 0xFD, 0xFC);
        let mut pool = ConvertPool::new(4);

        // 1. Small/narrow & odd-boundary cases (inline dirty path)
        for &(w, h, y0, y1, mb_rects, label) in &[
            (
                128usize,
                64usize,
                18usize,
                20usize,
                &[(1usize, 1usize, 2usize, 2usize)][..],
                "128x64 narrow even [18,20) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                21,
                &[(1, 1, 2, 2)][..],
                "128x64 odd [17,21) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                20,
                &[(1, 1, 2, 2)][..],
                "128x64 odd-start [17,20) mb(1,1)",
            ),
            (
                128,
                64,
                18,
                21,
                &[(1, 1, 2, 2)][..],
                "128x64 odd-end [18,21) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                19,
                &[(1, 1, 2, 2)][..],
                "128x64 no-complete-chroma [17,19) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                18,
                &[(1, 1, 2, 2)][..],
                "128x64 single odd row [17,18) mb(1,1)",
            ),
            (
                128,
                64,
                18,
                19,
                &[(1, 1, 2, 2)][..],
                "128x64 single even row [18,19) mb(1,1)",
            ),
            (
                128,
                64,
                13,
                35,
                &[(1, 0, 3, 3)][..],
                "128x64 straddling multi-MB [13,35)",
            ),
            (
                133,
                63,
                61,
                63,
                &[(1, 3, 2, 4)][..],
                "133x63 odd-height tail [61,63)",
            ),
            // 2. Single large dirty rect (>= 512 Ki px, < 50% of band -> rects.len() == 1 split_rows path)
            (
                2048,
                1024,
                17,
                601,
                &[(4, 0, 64, 40)][..],
                "2048x1024 single-large-rect [17,601)",
            ),
            // 3. Multiple large dirty rects (>= 512 Ki px, < 50% of band -> parallel rect dispatch path)
            (
                2048,
                1024,
                19,
                603,
                &[(2, 0, 34, 40), (50, 10, 84, 50)][..],
                "2048x1024 multi-large-rects [19,603)",
            ),
        ] {
            let src = make_bgrx(w, h, 9);
            let mut expected = I420::new(w, h);
            pool.convert_band(&src, w * 4, &mut expected, 0, h, None);

            let cols = w.div_ceil(16);
            let rows = h.div_ceil(16);
            let mut versions = vec![1u32; cols * rows];
            let mut px_rects = Vec::new();
            for &(mx0, my0, mx1, my1) in mb_rects {
                for ry in my0..my1 {
                    for rx in mx0..mx1 {
                        versions[ry * cols + rx] = 2;
                    }
                }
                px_rects.push((mx0 * 16, my0 * 16, (mx1 * 16).min(w), (my1 * 16).min(h)));
            }

            let mut dst = make_sentinel_i420(w, h, sentinel);
            pool.convert_band(
                &src,
                w * 4,
                &mut dst,
                y0,
                y1,
                Some(DirtyMap {
                    versions: &versions,
                    held: 1,
                    cols,
                }),
            );
            assert_band_sentinels(&dst, &expected, y0, y1, &px_rects, sentinel, label);
        }

        // 4. Full-band fallback (dirty = None and >=50% dirty) with odd bounds across workers
        let (w, h, y0, y1) = (256usize, 256usize, 17usize, 201usize);
        let src = make_bgrx(w, h, 9);
        let mut expected = I420::new(w, h);
        pool.convert_band(&src, w * 4, &mut expected, 0, h, None);
        let mut dst = make_sentinel_i420(w, h, sentinel);
        pool.convert_band(&src, w * 4, &mut dst, y0, y1, None);
        assert_band_sentinels(
            &dst,
            &expected,
            y0,
            y1,
            &[(0, 0, w, h)],
            sentinel,
            "BGRA full-band odd [17,201)",
        );
    }

    #[test]
    fn dirty_rect_nv12_respects_band_bounds() {
        let sentinel = (0xFE, 0xFD, 0xFC);
        let mut pool = ConvertPool::new(4);

        for &(w, h, y0, y1, mb_rects, label) in &[
            (
                128usize,
                64usize,
                18usize,
                20usize,
                &[(1usize, 1usize, 2usize, 2usize)][..],
                "NV12 128x64 narrow even [18,20) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                21,
                &[(1, 1, 2, 2)][..],
                "NV12 128x64 odd [17,21) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                20,
                &[(1, 1, 2, 2)][..],
                "NV12 128x64 odd-start [17,20) mb(1,1)",
            ),
            (
                128,
                64,
                18,
                21,
                &[(1, 1, 2, 2)][..],
                "NV12 128x64 odd-end [18,21) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                19,
                &[(1, 1, 2, 2)][..],
                "NV12 128x64 no-complete-chroma [17,19) mb(1,1)",
            ),
            (
                128,
                64,
                17,
                18,
                &[(1, 1, 2, 2)][..],
                "NV12 128x64 single odd row [17,18) mb(1,1)",
            ),
            (
                128,
                64,
                18,
                19,
                &[(1, 1, 2, 2)][..],
                "NV12 128x64 single even row [18,19) mb(1,1)",
            ),
            (
                128,
                64,
                13,
                35,
                &[(1, 0, 3, 3)][..],
                "NV12 128x64 straddling multi-MB [13,35)",
            ),
            (
                133,
                63,
                61,
                63,
                &[(1, 3, 2, 4)][..],
                "NV12 133x63 odd-height tail [61,63)",
            ),
            (
                2048,
                1024,
                17,
                601,
                &[(4, 0, 64, 40)][..],
                "NV12 2048x1024 single-large-rect [17,601)",
            ),
            (
                2048,
                1024,
                19,
                603,
                &[(2, 0, 34, 40), (50, 10, 84, 50)][..],
                "NV12 2048x1024 multi-large-rects [19,603)",
            ),
        ] {
            let stride_y = (w + 63) & !63;
            let stride_uv = (w.div_ceil(2) * 2 + 63) & !63;
            let (src_y, src_uv) = make_nv12(w, h, stride_y, stride_uv, 9);
            let mut expected = I420::new(w, h);
            pool.convert_nv12_band(
                src_y.as_ptr(),
                stride_y,
                src_uv.as_ptr(),
                stride_uv,
                &mut expected,
                0,
                h,
                None,
            );

            let cols = w.div_ceil(16);
            let rows = h.div_ceil(16);
            let mut versions = vec![1u32; cols * rows];
            let mut px_rects = Vec::new();
            for &(mx0, my0, mx1, my1) in mb_rects {
                for ry in my0..my1 {
                    for rx in mx0..mx1 {
                        versions[ry * cols + rx] = 2;
                    }
                }
                px_rects.push((mx0 * 16, my0 * 16, (mx1 * 16).min(w), (my1 * 16).min(h)));
            }

            let mut dst = make_sentinel_i420(w, h, sentinel);
            pool.convert_nv12_band(
                src_y.as_ptr(),
                stride_y,
                src_uv.as_ptr(),
                stride_uv,
                &mut dst,
                y0,
                y1,
                Some(DirtyMap {
                    versions: &versions,
                    held: 1,
                    cols,
                }),
            );
            assert_band_sentinels(&dst, &expected, y0, y1, &px_rects, sentinel, label);
        }

        // Full-band fallback with odd bounds across workers
        let (w, h, y0, y1) = (256usize, 256usize, 17usize, 201usize);
        let stride_y = (w + 63) & !63;
        let stride_uv = (w.div_ceil(2) * 2 + 63) & !63;
        let (src_y, src_uv) = make_nv12(w, h, stride_y, stride_uv, 9);
        let mut expected = I420::new(w, h);
        pool.convert_nv12_band(
            src_y.as_ptr(),
            stride_y,
            src_uv.as_ptr(),
            stride_uv,
            &mut expected,
            0,
            h,
            None,
        );
        let mut dst = make_sentinel_i420(w, h, sentinel);
        pool.convert_nv12_band(
            src_y.as_ptr(),
            stride_y,
            src_uv.as_ptr(),
            stride_uv,
            &mut dst,
            y0,
            y1,
            None,
        );
        assert_band_sentinels(
            &dst,
            &expected,
            y0,
            y1,
            &[(0, 0, w, h)],
            sentinel,
            "NV12 full-band odd [17,201)",
        );
    }

    /// cargo test --release convert_cost -- --ignored --nocapture
    #[cfg(not(target_os = "macos"))]
    #[test]
    #[ignore]
    fn convert_cost() {
        let (w, h) = (2560usize, 1600usize);
        let src = make_bgrx(w, h, 42);
        let mut dst = I420::new(w, h);
        let mut pool = ConvertPool::new(4);
        let cols = w.div_ceil(16);
        let rows = h.div_ceil(16);

        type Rect = (usize, usize, usize, usize);
        let scenarios: &[(&str, &[Rect], usize, usize)] = &[
            ("256x256", &[(100, 100, 356, 356)], 100, 356),
            (
                "split_corners",
                &[(32, 32, 544, 288), (2000, 1300, 2512, 1556)],
                32,
                1556,
            ),
            ("640x360", &[(200, 200, 840, 560)], 200, 560),
            ("1920x1080", &[(300, 150, 2220, 1230)], 150, 1230),
            ("2560x1600", &[(0, 0, 2560, 1600)], 0, 1600),
        ];

        for &(name, rects, y0, y1) in scenarios {
            let mut versions = vec![1u32; cols * rows];
            for &(x0, ry0, x1, ry1) in rects {
                for ry in (ry0 / 16)..ry1.div_ceil(16) {
                    for rx in (x0 / 16)..x1.div_ceil(16) {
                        versions[ry * cols + rx] = 2;
                    }
                }
            }
            let dirty = DirtyMap {
                versions: &versions,
                held: 1,
                cols,
            };
            // Warmup
            for _ in 0..20 {
                pool.convert_band(&src, w * 4, &mut dst, y0, y1, Some(dirty));
            }
            let iters = 200;
            let t0 = std::time::Instant::now();
            for _ in 0..iters {
                pool.convert_band(&src, w * 4, &mut dst, y0, y1, Some(dirty));
            }
            let pool_us = t0.elapsed().as_secs_f64() * 1e6 / iters as f64;

            // Compare with full-band on the same persistent pool
            let t1 = std::time::Instant::now();
            for _ in 0..iters {
                pool.convert_band(&src, w * 4, &mut dst, y0, y1, None);
            }
            let full_us = t1.elapsed().as_secs_f64() * 1e6 / iters as f64;

            println!(
                "{name:15}: dirty_pool {pool_us:7.1} us/frame | full_pool {full_us:7.1} us/frame"
            );
        }
    }
}
