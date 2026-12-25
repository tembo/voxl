//! H.264 on the Mac's media engine with VideoToolbox (`--encoder=videotoolbox`), behind
//! the same output interface as x264: Annex B, a keyframe when asked for.
//!
//! A single stream uses ScreenCaptureKit's retained NV12 buffer directly. Multiple
//! stripes still use the I420 path and an NV12 buffer from the session pool. We encode in
//! low-latency mode (real time, no reordering, no frame delay), and `encode` waits for
//! it. VideoToolbox writes AVCC (length-prefixed NAL units, with the parameter sets in
//! the format description); the output is rewritten as Annex B with SPS and PPS in front
//! of every keyframe, as x264 writes it, so viewers and recordings take it unchanged.
//!
//! Quality follows x264's CRF where macOS allows it: the CRF becomes the lowest QP a
//! frame may use (on versions with `MinAllowedFrameQP`), so the stream doesn't spend
//! more than x264 would, and paint-overs (a lower CRF) sharpen it. The bitrate cap
//! becomes the average bitrate.
//! x264's macroblock hints have no VideoToolbox equivalent; the whole stripe is encoded.

use super::capture::Frame;
use super::ffi::*;
use crate::encoder::{Encoded, EncoderConfig, Planes};
use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use parking_lot::{Condvar, Mutex};
use std::ffi::c_void;
use std::ptr;
use std::time::{Duration, Instant};

/// A CoreFoundation constant (a framework's `CFStringRef` global) as a reference.
unsafe fn cf<'a, T>(p: *const c_void) -> &'a T {
    &*(p as *const T)
}

/// `kVTCompressionPropertyKey_MinAllowedFrameQP`, if this macOS has it (newer versions
/// do); looked up at run time so voxl still starts on older ones.
fn min_qp_key() -> Option<CFStringRef> {
    let sym = unsafe {
        libc::dlsym(
            libc::RTLD_DEFAULT,
            c"kVTCompressionPropertyKey_MinAllowedFrameQP".as_ptr(),
        )
    };
    (!sym.is_null())
        .then(|| unsafe { *(sym as *const CFStringRef) })
        .filter(|k| !k.is_null())
}

/// What the output callback hands back.
#[derive(Default)]
struct Output {
    /// The latest frame the encoder finished with (emitted or dropped), by number.
    last: u64,
    /// That frame as Annex B, and whether it's a keyframe (None: dropped).
    frame: Option<(Vec<u8>, bool)>,
    error: Option<OSStatus>,
}

#[derive(Default)]
struct Shared {
    out: Mutex<Output>,
    cv: Condvar,
}

pub struct Encoder {
    session: VTCompressionSessionRef,
    /// The output callback's context; boxed so its address stays put.
    shared: Box<Shared>,
    submitted: u64,
    pts: i64,
    width: usize,
    height: usize,
    min_qp: Option<CFStringRef>,
    /// Rate last applied: CRF and kbit/s.
    applied: (f32, u32),
}

// A session may be used from any thread, one at a time.
unsafe impl Send for Encoder {}

extern "C" fn on_output(
    refcon: *mut c_void,
    frame_refcon: *mut c_void,
    status: OSStatus,
    _flags: u32,
    sample: CMSampleBufferRef,
) {
    let shared = unsafe { &*(refcon as *const Shared) };
    let frame = (status == 0 && !sample.is_null())
        .then(|| unsafe { annex_b(sample) })
        .flatten();
    let mut o = shared.out.lock();
    let n = frame_refcon as u64;
    // A callback for a dropped or timed-out submission can arrive after a later
    // frame. Do not let it overwrite the later frame or move the sequence back.
    if n <= o.last {
        return;
    }
    o.last = n;
    o.frame = frame;
    o.error = (status != 0).then_some(status);
    shared.cv.notify_all();
}

/// An encoded sample as Annex B (SPS and PPS first on a keyframe), and whether it's a
/// keyframe.
unsafe fn annex_b(sample: CMSampleBufferRef) -> Option<(Vec<u8>, bool)> {
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    let not_sync = if attachments.is_null() || CFArrayGetCount(attachments) == 0 {
        ptr::null()
    } else {
        CFDictionaryGetValue(
            CFArrayGetValueAtIndex(attachments, 0),
            kCMSampleAttachmentKey_NotSync,
        )
    };
    let key = not_sync.is_null() || !CFBooleanGetValue(not_sync);
    let desc = CMSampleBufferGetFormatDescription(sample);
    let mut out = Vec::new();
    // The parameter sets, and how long the NAL unit length prefixes are.
    let (mut i, mut count, mut len_size) = (0, 1, 4);
    while i < count {
        let (mut set, mut size) = (ptr::null(), 0);
        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            desc,
            i,
            &mut set,
            &mut size,
            &mut count,
            &mut len_size,
        ) != 0
        {
            return None;
        }
        if key {
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(std::slice::from_raw_parts(set, size));
        }
        i += 1;
    }
    let block = CMSampleBufferGetDataBuffer(sample);
    if block.is_null() {
        return None;
    }
    let mut data = vec![0u8; CMBlockBufferGetDataLength(block)];
    if CMBlockBufferCopyDataBytes(block, 0, data.len(), data.as_mut_ptr().cast()) != 0 {
        return None;
    }
    avcc_to_annex_b(&data, len_size as usize, &mut out)?;
    Some((out, key))
}

/// Rewrites NAL units with `len_size`-byte big-endian length prefixes (AVCC) as Annex B
/// (4-byte start codes), appending to `out`. None if a length runs past the end.
fn avcc_to_annex_b(mut data: &[u8], len_size: usize, out: &mut Vec<u8>) -> Option<()> {
    if !(1..=4).contains(&len_size) {
        return None;
    }
    while !data.is_empty() {
        let (head, rest) = data.split_at_checked(len_size)?;
        let n = head.iter().fold(0usize, |n, &b| n << 8 | b as usize);
        let (nal, rest) = rest.split_at_checked(n)?;
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(nal);
        data = rest;
    }
    Some(())
}

impl Encoder {
    /// A hardware encoder, or an error if this Mac has none for these settings.
    pub fn new(cfg: &EncoderConfig) -> Result<Self, String> {
        Self::open(cfg, true)
    }

    fn open(cfg: &EncoderConfig, hardware: bool) -> Result<Self, String> {
        let t = CFBoolean::new(true);
        let mut spec_keys: Vec<&CFString> = Vec::new();
        unsafe {
            spec_keys.push(cf(kVTVideoEncoderSpecification_EnableLowLatencyRateControl));
            if hardware {
                spec_keys.push(cf(
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
                ));
            }
        }
        let spec_values: Vec<&CFType> = spec_keys.iter().map(|_| t as &CFType).collect();
        let spec = CFDictionary::<CFString, CFType>::from_slices(&spec_keys, &spec_values);
        let nv12 = CFNumber::new_i32(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange as i32);
        let (w, h) = (
            CFNumber::new_i32(cfg.width as i32),
            CFNumber::new_i32(cfg.height as i32),
        );
        let iosurface = CFDictionary::<CFString, CFType>::empty();
        let attrs = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[
                    cf(kCVPixelBufferPixelFormatTypeKey),
                    cf(kCVPixelBufferWidthKey),
                    cf(kCVPixelBufferHeightKey),
                    cf(kCVPixelBufferIOSurfacePropertiesKey),
                ],
                &[&nv12, &w, &h, &iosurface],
            )
        };
        let shared = Box::<Shared>::default();
        let mut session = ptr::null_mut();
        let status = unsafe {
            VTCompressionSessionCreate(
                ptr::null(),
                cfg.width as i32,
                cfg.height as i32,
                kCMVideoCodecType_H264,
                CFRetained::as_ptr(&spec).as_ptr().cast(),
                CFRetained::as_ptr(&attrs).as_ptr().cast(),
                ptr::null(),
                on_output,
                &*shared as *const Shared as *mut c_void,
                &mut session,
            )
        };
        if status != 0 || session.is_null() {
            return Err(format!("VTCompressionSessionCreate failed ({status})"));
        }
        let mut enc = Encoder {
            session,
            shared,
            submitted: 0,
            pts: 0,
            width: cfg.width as usize,
            height: cfg.height as usize,
            min_qp: min_qp_key(),
            applied: (-1.0, 0),
        };
        let f = CFBoolean::new(false);
        let fps = CFNumber::new_i32(cfg.fps as i32);
        // Keyframes only when voxl asks for one (a new viewer, a lost frame).
        let keyint = CFNumber::new_i32(i32::MAX);
        unsafe {
            enc.set(kVTCompressionPropertyKey_RealTime, t);
            enc.set(kVTCompressionPropertyKey_AllowFrameReordering, f);
            enc.set(
                kVTCompressionPropertyKey_ProfileLevel,
                cf::<CFType>(kVTProfileLevel_H264_High_AutoLevel),
            );
            enc.set(
                kVTCompressionPropertyKey_H264EntropyMode,
                cf::<CFType>(kVTH264EntropyMode_CABAC),
            );
            enc.set(kVTCompressionPropertyKey_MaxKeyFrameInterval, &keyint);
            enc.set(kVTCompressionPropertyKey_ExpectedFrameRate, &fps);
            // BT.601 limited range in BT.709 primaries, as x264 marks it (the capture's
            // and libyuv's conversion).
            enc.set(
                kVTCompressionPropertyKey_ColorPrimaries,
                cf::<CFType>(kCVImageBufferColorPrimaries_ITU_R_709_2),
            );
            enc.set(
                kVTCompressionPropertyKey_TransferFunction,
                cf::<CFType>(kCVImageBufferTransferFunction_ITU_R_709_2),
            );
            enc.set(
                kVTCompressionPropertyKey_YCbCrMatrix,
                cf::<CFType>(kCVImageBufferYCbCrMatrix_ITU_R_601_4),
            );
        }
        enc.set_rate(cfg.crf, cfg.max_kbps);
        let status = unsafe { VTCompressionSessionPrepareToEncodeFrames(enc.session) };
        if status != 0 {
            return Err(format!(
                "VideoToolbox couldn't prepare to encode ({status})"
            ));
        }
        Ok(enc)
    }

    /// Sets a session property; one this encoder doesn't support is skipped.
    fn set(&self, key: CFStringRef, value: &CFType) {
        let status =
            unsafe { VTSessionSetProperty(self.session, key, (value as *const CFType).cast()) };
        if status != 0 {
            log::debug!("VideoToolbox: {} not set ({status})", unsafe {
                cf_string(key)
            });
        }
    }

    /// Quality and bitrate cap, as for x264: `crf` becomes the lowest QP a frame may use,
    /// `max_kbps` the average bitrate.
    pub fn set_rate(&mut self, crf: f32, max_kbps: u32) {
        if (crf, max_kbps) == self.applied {
            return;
        }
        if max_kbps > 0 && max_kbps != self.applied.1 {
            let bps = CFNumber::new_i32((max_kbps as u64 * 1000).min(i32::MAX as u64) as i32);
            self.set(unsafe { kVTCompressionPropertyKey_AverageBitRate }, &bps);
        }
        if let Some(key) = self.min_qp.filter(|_| crf != self.applied.0) {
            self.set(key, &CFNumber::new_i32(crf.round().clamp(1.0, 51.0) as i32));
        }
        self.applied = (crf, max_kbps);
    }

    /// As `set_rate`; VideoToolbox has no separate buffer size.
    pub fn set_rate_buf(&mut self, crf: f32, max_kbps: u32, _buf_kbit: u32) {
        self.set_rate(crf, max_kbps);
    }

    /// Encode an I420 stripe using a buffer from the session pool.
    pub fn encode(
        &mut self,
        p: &Planes,
        ts_ms: i64,
        force_idr: bool,
        out: &mut Vec<u8>,
    ) -> Result<Encoded, String> {
        self.encode_frame(&self.nv12(p)?, ts_ms, force_idr, out)
    }

    /// Wait for Annex B output. A dropped frame leaves `out` unchanged.
    pub fn encode_frame(
        &mut self,
        frame: &Frame,
        ts_ms: i64,
        force_idr: bool,
        out: &mut Vec<u8>,
    ) -> Result<Encoded, String> {
        frame.validate(self.width, self.height)?;
        // VideoToolbox retains the buffer for any asynchronous work.
        let pb = frame.pb;
        // Strictly increasing pts even if the wall clock stalls.
        self.pts = ts_ms.max(self.pts + 1);
        let pts = CMTime {
            value: self.pts,
            timescale: 1000,
            flags: kCMTimeFlags_Valid,
            epoch: 0,
        };
        let props = force_idr.then(|| unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[cf(kVTEncodeFrameOptionKey_ForceKeyFrame)],
                &[CFBoolean::new(true)],
            )
        });
        // Numbered, so a late callback for an earlier (dropped) frame isn't taken for it.
        self.submitted += 1;
        let n = self.submitted;
        let mut flags = 0;
        let status = unsafe {
            VTCompressionSessionEncodeFrame(
                self.session,
                pb,
                pts,
                CMTime::default(),
                props
                    .as_ref()
                    .map_or(ptr::null(), |d| CFRetained::as_ptr(d).as_ptr().cast()),
                n as *mut c_void,
                &mut flags,
            )
        };
        if status != 0 {
            return Err(format!("VTCompressionSessionEncodeFrame failed ({status})"));
        }
        if flags & kVTEncodeInfo_FrameDropped != 0 {
            return Ok(Encoded::default());
        }
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut o = self.shared.out.lock();
        while o.last < n {
            if self.shared.cv.wait_until(&mut o, deadline).timed_out() {
                // Low-latency mode emits every frame at once; if this one is held back
                // anyway, have the encoder finish it (without the lock its callback takes).
                drop(o);
                let status = unsafe { VTCompressionSessionCompleteFrames(self.session, pts) };
                o = self.shared.out.lock();
                if o.last < n {
                    if status != 0 {
                        return Err(format!(
                            "VTCompressionSessionCompleteFrames failed ({status})"
                        ));
                    }
                    return Err("VideoToolbox didn't return the frame".into());
                }
            }
        }
        if let Some(e) = o.error.take() {
            return Err(format!("VideoToolbox encode failed ({e})"));
        }
        let mut encoded = Encoded::default();
        if let Some((data, key)) = o.frame.take() {
            out.extend_from_slice(&data);
            encoded.keyframe = key;
        }
        Ok(encoded)
    }

    /// The picture as an NV12 pixel buffer from the session's pool (retained).
    fn nv12(&self, p: &Planes) -> Result<Frame, String> {
        let pool = unsafe { VTCompressionSessionGetPixelBufferPool(self.session) };
        if pool.is_null() {
            return Err("VideoToolbox has no pixel buffer pool".into());
        }
        let mut pb = ptr::null_mut();
        let status = unsafe { CVPixelBufferPoolCreatePixelBuffer(ptr::null(), pool, &mut pb) };
        if status != 0 || pb.is_null() {
            return Err(format!("no pixel buffer for VideoToolbox ({status})"));
        }
        let frame = Frame { pb };
        let (w, h) = (self.width, self.height);
        let lock = frame.write(w, h)?;
        unsafe {
            let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) as *mut u8;
            let y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
            for row in 0..h {
                let src = &p.y[row * p.stride_y..][..w];
                std::slice::from_raw_parts_mut(y.add(row * y_stride), w).copy_from_slice(src);
            }
            let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1) as *mut u8;
            let uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
            let cw = w.div_ceil(2);
            for row in 0..h.div_ceil(2) {
                let dst = std::slice::from_raw_parts_mut(uv.add(row * uv_stride), cw * 2);
                let (u, v) = (
                    &p.u[row * p.stride_uv..][..cw],
                    &p.v[row * p.stride_uv..][..cw],
                );
                for (i, pair) in dst.chunks_exact_mut(2).enumerate() {
                    pair[0] = u[i];
                    pair[1] = v[i];
                }
            }
        }
        drop(lock);
        Ok(frame)
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        // No callbacks after this, so `shared` can go with the encoder.
        unsafe {
            VTCompressionSessionInvalidate(self.session);
            CFRelease(self.session as CFTypeRef);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ignores_late_callback_from_an_older_submission() {
        let shared = Shared::default();
        let context = (&shared as *const Shared).cast_mut().cast();
        on_output(
            context,
            ptr::without_provenance_mut(2),
            -20,
            0,
            ptr::null_mut(),
        );
        on_output(
            context,
            ptr::without_provenance_mut(1),
            -10,
            0,
            ptr::null_mut(),
        );
        let output = shared.out.lock();
        assert_eq!(
            output.last, 2,
            "older callbacks must not overwrite newer output"
        );
        assert_eq!(output.error, Some(-20));
    }

    /// NAL unit types in an Annex B stream.
    fn nal_types(mut s: &[u8]) -> Vec<u8> {
        let mut types = Vec::new();
        while let Some(i) = s.windows(4).position(|w| w == [0, 0, 0, 1]) {
            s = &s[i + 4..];
            if let Some(&b) = s.first() {
                types.push(b & 0x1f);
            }
        }
        types
    }

    #[test]
    fn rewrites_avcc_as_annex_b() {
        let mut out = Vec::new();
        let avcc = [0, 0, 0, 2, 0x65, 0xaa, 0, 0, 0, 1, 0x41];
        avcc_to_annex_b(&avcc, 4, &mut out).unwrap();
        assert_eq!(out, [0, 0, 0, 1, 0x65, 0xaa, 0, 0, 0, 1, 0x41]);
        out.clear();
        avcc_to_annex_b(&[0, 2, 0x65, 0xaa], 2, &mut out).unwrap();
        assert_eq!(out, [0, 0, 0, 1, 0x65, 0xaa]);
        // A length that runs past the end.
        assert!(avcc_to_annex_b(&[0, 0, 0, 9, 0x65], 4, &mut Vec::new()).is_none());
    }

    /// CPU time this process has used (ms).
    fn own_cpu_ms() -> f64 {
        let mut r: libc::rusage = unsafe { std::mem::zeroed() };
        unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut r) };
        (r.ru_utime.tv_sec + r.ru_stime.tv_sec) as f64 * 1e3
            + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) as f64 / 1e3
    }

    /// CPU time the whole machine has used (ms): VideoToolbox encodes in another process.
    #[allow(deprecated)]
    fn host_cpu_ms() -> f64 {
        unsafe {
            let mut info: libc::host_cpu_load_info = std::mem::zeroed();
            let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
            libc::host_statistics(
                libc::mach_host_self(),
                libc::HOST_CPU_LOAD_INFO,
                &mut info as *mut _ as libc::host_info_t,
                &mut count,
            );
            // user, system, idle, nice
            let t = info.cpu_ticks.map(u64::from);
            (t[0] + t[1] + t[3]) as f64 * 1000.0 / libc::sysconf(libc::_SC_CLK_TCK) as f64
        }
    }

    /// VideoToolbox against x264 on a 2560x1600 desktop with a 1080p window scrolling text
    /// (like bench/loadgen): CPU and wall time per frame, and bitrate, at two bitrate
    /// caps. With VOXL_VT_DUMP=dir, the source (I420) and every stream go there, for
    /// checking quality with ffmpeg's psnr filter.
    ///
    /// cargo test --release vt::tests::encode_cost -- --ignored --nocapture
    #[test]
    #[ignore]
    fn encode_cost() {
        use crate::encoder::Encoder as Any;
        let (w, h, fps, frames) = (2560usize, 1600usize, 60, 120usize);
        // A page of text-like rows twice the window's height, scrolled 8 px a frame.
        let (pw, ph) = (1920usize, 1080usize);
        let page: Vec<u8> = (0..pw * ph * 2)
            .map(|i| {
                let (x, y) = (i % pw, i / pw);
                let (line, row) = (y / 24, y % 24);
                if line % 17 == 0 {
                    return 105;
                }
                let ink = row > 4
                    && row < 18
                    && x > 40
                    && x < 40 + (line * 7919) % (pw - 200)
                    && (x / 9 + line * 31) % 7 != 0
                    && x % 9 < 7
                    && (x * 13 + y * 7 + line) % 5 < 3;
                if ink {
                    32
                } else {
                    245
                }
            })
            .collect();
        let frame = |f: usize, y: &mut [u8]| {
            for r in 0..ph {
                let src = (r + f * 8) % (ph * 2);
                y[(150 + r) * w + 300..][..pw].copy_from_slice(&page[src * pw..][..pw]);
            }
        };
        // Colour gradients, so a mix-up of the chroma planes would show.
        let (cw, ch) = (w / 2, h / 2);
        let u: Vec<u8> = (0..cw * ch)
            .map(|i| (64 + (i % cw) * 128 / cw) as u8)
            .collect();
        let v: Vec<u8> = (0..cw * ch)
            .map(|i| (192 - (i / cw) * 128 / ch) as u8)
            .collect();
        let dump = std::env::var("VOXL_VT_DUMP")
            .ok()
            .map(std::path::PathBuf::from);
        if let Some(d) = &dump {
            let mut src = Vec::with_capacity(w * h * 3 / 2 * frames);
            let mut y = vec![30u8; w * h];
            for f in 0..frames {
                frame(f, &mut y);
                src.extend_from_slice(&y);
                src.extend_from_slice(&u);
                src.extend_from_slice(&v);
            }
            std::fs::create_dir_all(d).unwrap();
            std::fs::write(d.join("source.yuv"), src).unwrap();
        }
        println!("MinAllowedFrameQP: {}", min_qp_key().is_some());
        for kbps in [16000u32, 60000] {
            for hardware in [false, true] {
                let cfg = EncoderConfig {
                    width: w as u32,
                    height: h as u32,
                    fps: fps as u32,
                    preset: "ultrafast".into(),
                    threads: 4,
                    crf: 24.0,
                    max_kbps: kbps,
                    hardware,
                };
                for paced in [false, true] {
                    let mut enc = Any::new(&cfg).unwrap();
                    assert_eq!(enc.is_hardware(), hardware);
                    let name = if hardware { "videotoolbox" } else { "x264" };
                    let mut y = vec![30u8; w * h];
                    let mut stream = Vec::new();
                    let mut lat = Vec::new();
                    let (t0, c0, o0) = (Instant::now(), host_cpu_ms(), own_cpu_ms());
                    for f in 0..frames {
                        frame(f, &mut y);
                        if paced {
                            // As captures arrive: one every 1/60 s.
                            let due = t0 + Duration::from_micros((f * 1_000_000 / fps) as u64);
                            std::thread::sleep(due.saturating_duration_since(Instant::now()));
                        }
                        let planes = Planes {
                            y: &y,
                            u: &u,
                            v: &v,
                            stride_y: w,
                            stride_uv: w / 2,
                        };
                        // As voxl's stripe worker does: a keyframe gets 4x the cap.
                        if f == 0 {
                            enc.set_rate_buf(24.0, kbps * 4, kbps * 4 / fps as u32 * 8);
                        } else if f == 1 {
                            enc.set_rate(24.0, kbps);
                        }
                        let t = Instant::now();
                        enc.encode(
                            &planes,
                            (f * 1000 / fps) as i64,
                            f == 0,
                            None,
                            None,
                            &mut stream,
                        )
                        .unwrap();
                        lat.push(t.elapsed().as_secs_f64() * 1000.0);
                    }
                    let (wall, cpu, own) = (
                        t0.elapsed().as_secs_f64() * 1000.0,
                        host_cpu_ms() - c0,
                        own_cpu_ms() - o0,
                    );
                    lat.sort_by(f64::total_cmp);
                    println!(
                        "{name} at {kbps} kbps{}: {:.2} ms/frame wall, CPU {:.2} ms/frame (this process) {:.2} (machine), encode p50 {:.1} p99 {:.1} ms, {:.1} Mbps",
                        if paced { ", paced" } else { "" },
                        wall / frames as f64,
                        own / frames as f64,
                        cpu / frames as f64,
                        lat[frames / 2],
                        lat[frames * 99 / 100],
                        stream.len() as f64 * 8.0 * fps as f64 / frames as f64 / 1e6
                    );
                    if let (Some(d), true) = (&dump, paced) {
                        std::fs::write(d.join(format!("{name}-{kbps}.h264")), &stream).unwrap();
                    }
                }
            }
        }
    }

    /// Encodes a moving picture and checks what viewers get: Annex B, SPS and PPS ahead
    /// of every keyframe, and keyframes where they were asked for.
    #[test]
    fn encodes_annex_b_with_keyframes_on_request() {
        let (w, h) = (640usize, 368usize);
        let cfg = EncoderConfig {
            width: w as u32,
            height: h as u32,
            fps: 60,
            preset: "ultrafast".into(),
            threads: 1,
            crf: 24.0,
            max_kbps: 8000,
            hardware: true,
        };
        // CI's Macs are VMs without a media engine: there, VideoToolbox's software
        // encoder stands in, which is enough to check the plumbing.
        let mut enc = Encoder::new(&cfg)
            .or_else(|e| {
                eprintln!("no hardware encoder ({e}); trying VideoToolbox's software one");
                Encoder::open(&cfg, false)
            })
            .expect("a VideoToolbox H.264 encoder");
        let mut y = vec![0u8; w * h];
        let (u, v) = (vec![90u8; w * h / 4], vec![160u8; w * h / 4]);
        let mut out = Vec::new();
        for f in 0..12usize {
            for (i, p) in y.iter_mut().enumerate() {
                *p = ((i % w + f * 5) ^ (i / w)) as u8;
            }
            let planes = Planes {
                y: &y,
                u: &u,
                v: &v,
                stride_y: w,
                stride_uv: w / 2,
            };
            let want_key = f == 0 || f == 7;
            out.clear();
            // Alternate the stripe path and a retained NV12 surface. Release the
            // producer's reference first, as capture does when a new frame arrives.
            let ts = f as i64 * 16;
            let encoded = if f % 2 == 0 {
                enc.encode(&planes, ts, want_key, &mut out).unwrap()
            } else {
                let producer = enc.nv12(&planes).unwrap();
                let frame = producer.clone();
                drop(producer);
                if f == 1 {
                    assert!(frame.read(w + 2, h).is_err());
                    drop(frame.read(w, h).unwrap());
                    drop(frame.read(w, h).unwrap());
                    let mut recovered = crate::convert::I420::new(w, h);
                    frame.copy_i420(&mut recovered, h, 1).unwrap();
                    assert_eq!(recovered.y, y);
                    assert_eq!(recovered.u, u);
                    assert_eq!(recovered.v, v);
                }
                enc.encode_frame(&frame, ts, want_key, &mut out).unwrap()
            };
            let key = encoded.keyframe;
            let types = nal_types(&out);
            assert!(!types.is_empty(), "frame {f}: no output");
            assert_eq!(
                key, want_key,
                "frame {f}: keyframe {key}, NAL types {types:?}"
            );
            if want_key {
                assert_eq!(&types[..2], [7, 8], "frame {f}: SPS and PPS first");
                assert!(types.contains(&5), "frame {f}: no IDR slice in {types:?}");
            } else {
                assert!(types.contains(&1), "frame {f}: no slice in {types:?}");
                assert!(
                    !types.contains(&7),
                    "frame {f}: parameter sets on a delta frame"
                );
            }
        }
    }
}
