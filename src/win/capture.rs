//! Screen capture with DXGI Desktop Duplication.
//!
//! In CPU (`x264`) mode, dirty and moved rectangles are staged into a BGRA frame in memory so
//! `video.rs` can convert and encode only what changed.
//!
//! In GPU (`nvenc`) mode, each acquired desktop frame stays in VRAM inside a 2-slot DXGI
//! keyed-mutex shared texture ring (`GpuSurface`), avoiding staging readbacks, CPU copies, and
//! `libyuv` conversion while letting NVENC encode directly from the previous slot on its own
//! `ID3D11Device`.

use super::Geometry;
use crate::hub::{Waitable, Wake};
use parking_lot::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{HMODULE, RECT};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Multithread, ID3D11Texture2D,
    D3D11_BIND_RENDER_TARGET, D3D11_BIND_SHADER_RESOURCE, D3D11_BOX, D3D11_CPU_ACCESS_READ,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE, D3D11_MAP_READ,
    D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC,
    D3D11_USAGE_DEFAULT, D3D11_USAGE_STAGING,
};
use windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_MODE_ROTATION_IDENTITY, DXGI_MODE_ROTATION_UNSPECIFIED,
    DXGI_SAMPLE_DESC,
};
use windows::Win32::Graphics::Dxgi::{
    IDXGIAdapter, IDXGIDevice, IDXGIKeyedMutex, IDXGIOutput1, IDXGIOutputDuplication,
    IDXGIResource, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO, DXGI_OUTDUPL_MOVE_RECT,
};

pub static DAMAGE_EVENTS: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Copy, Debug)]
pub struct Band {
    pub y0: u32,
    pub y1: u32,
}

/// Double-buffered GPU-resident desktop frames (`DXGI_FORMAT_B8G8R8A8_UNORM`) exported via
/// DXGI keyed-mutex shared handles so NVENC encodes directly from slot `A` on its isolated
/// `ID3D11Device` while DXGI capture writes the next frame into slot `B`.
#[derive(Clone)]
pub struct GpuSurface {
    pub adapter: IDXGIAdapter,
    /// Two legacy DXGI shared handles (`IDXGIResource::GetSharedHandle`); owned by `frames`,
    /// never passed to `CloseHandle`.
    pub shared_handles: [usize; 2],
    pub frames: [ID3D11Texture2D; 2],
    pub mutexes: [IDXGIKeyedMutex; 2],
    /// Slot index (`0` or `1`) holding the newest completed desktop frame.
    pub latest_slot: Arc<AtomicUsize>,
    /// Slot index (`0` or `1`) currently being encoded by NVENC, or `usize::MAX` when idle.
    pub encoding_slot: Arc<AtomicUsize>,
    /// Serializes `AcquireSync` callers on the capture `ID3D11Device` (`capture_thread` vs
    /// `snapshot()`), since `IDXGIKeyedMutex` only synchronizes across different devices.
    pub local_lock: Arc<Mutex<()>>,
    pub ctx: ID3D11DeviceContext,
    pub width: u32,
    pub height: u32,
}

// SAFETY: COM interfaces (`IDXGIAdapter`, `ID3D11Texture2D`, `IDXGIKeyedMutex`,
// `ID3D11DeviceContext` protected by `ID3D11Multithread`) and the kernel DXGI shared handles
// are safe to send and share across threads.
unsafe impl Send for GpuSurface {}
unsafe impl Sync for GpuSurface {}

struct KeyedMutexGuard<'a>(&'a IDXGIKeyedMutex);

impl Drop for KeyedMutexGuard<'_> {
    fn drop(&mut self) {
        // SAFETY: Matches a successful `AcquireSync(0, ...)` on `self.0`.
        unsafe {
            let _ = self.0.ReleaseSync(0);
        }
    }
}

/// Handed from the capture thread to the video thread.
struct Shared {
    /// The desktop as BGRA, `width * 4` bytes per row (CPU `x264` mode).
    buf: Vec<u8>,
    /// Changed areas as (x0, y0, x1, y1) since the last pump.
    rects: Vec<(u32, u32, u32, u32)>,
    frames: u64,
    /// The display changed size or went away: capture must be set up again.
    rebuild: bool,
}

pub struct Capturer {
    pub width: u32,
    pub height: u32,
    geometry: Geometry,
    shared: Arc<Mutex<Shared>>,
    gpu: Option<GpuSurface>,
    snapshot_staging: Option<ID3D11Texture2D>,
    device: ID3D11Device,
    gpu_only: Arc<AtomicBool>,
    wake: Arc<Wake>,
    /// The frame conversions read from: rows are copied from `shared` at each grab (CPU mode).
    frame: Vec<u8>,
    pub damaged: bool,
    /// When the first damage since the last take arrived.
    pub damaged_at: Option<Instant>,
    acc: Option<(u32, u32)>,
    mb_dirty: Vec<u8>,
    pub mb_cols: usize,
    /// Areas (x0, y0, x1, y1) changed since the video thread last took them, for `/wait`.
    pub changes: Vec<(u32, u32, u32, u32)>,
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
    last_check: Instant,
    rebuild: bool,
}

/// What the capture thread needs, all of it created on that thread.
struct Dup {
    device: ID3D11Device,
    ctx: ID3D11DeviceContext,
    dup: Option<IDXGIOutputDuplication>,
    gpu: Option<GpuSurface>,
    staging: ID3D11Texture2D,
    width: u32,
    height: u32,
    // Reusable scratch buffers for `fill_frame_rects` (avoids per-frame heap allocations).
    moves_buf: Vec<DXGI_OUTDUPL_MOVE_RECT>,
    dirty_buf: Vec<RECT>,
    rects_buf: Vec<(u32, u32, u32, u32)>,
}

fn open_output_dup(device: &ID3D11Device) -> Result<(IDXGIOutputDuplication, u32, u32), String> {
    let out = super::output().ok_or("no display attached to the desktop")?;
    let output1: IDXGIOutput1 = super::cast(&out.output)?;
    // SAFETY: `device` is a live D3D11 device created on the matching adapter.
    let dup = unsafe { output1.DuplicateOutput(device) }.map_err(|e| {
        format!(
            "DuplicateOutput: {e} (capture needs an interactive desktop session; \
             under Remote Desktop, a session that stays connected)"
        )
    })?;
    // SAFETY: `dup` is a valid `IDXGIOutputDuplication`.
    let desc = unsafe { dup.GetDesc() };
    let rot = desc.Rotation;
    if rot != DXGI_MODE_ROTATION_IDENTITY && rot != DXGI_MODE_ROTATION_UNSPECIFIED {
        log::warn!("the display is rotated; it streams in its unrotated orientation");
    }
    Ok((dup, desc.ModeDesc.Width, desc.ModeDesc.Height))
}

/// Best-effort creation of the 2-slot DXGI keyed-mutex shared texture ring for zero-copy NVENC.
/// Returns `None` if a virtual or software adapter does not support shared keyed-mutex textures,
/// leaving CPU (`x264`) capture unaffected.
fn try_make_gpu_ring(
    adapter: IDXGIAdapter,
    device: &ID3D11Device,
    ctx: ID3D11DeviceContext,
    width: u32,
    height: u32,
) -> Option<GpuSurface> {
    let gpu_desc = D3D11_TEXTURE2D_DESC {
        Width: width,
        Height: height,
        MipLevels: 1,
        ArraySize: 1,
        Format: DXGI_FORMAT_B8G8R8A8_UNORM,
        SampleDesc: DXGI_SAMPLE_DESC {
            Count: 1,
            Quality: 0,
        },
        Usage: D3D11_USAGE_DEFAULT,
        BindFlags: (D3D11_BIND_RENDER_TARGET.0 | D3D11_BIND_SHADER_RESOURCE.0) as u32,
        CPUAccessFlags: 0,
        MiscFlags: D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX.0 as u32,
    };
    let make_shared = || -> Result<(ID3D11Texture2D, IDXGIKeyedMutex, usize), String> {
        let mut tex = None;
        // SAFETY: `device` is live and `gpu_desc` describes a valid shared GPU-resident BGRA texture.
        unsafe { device.CreateTexture2D(&gpu_desc, None, Some(&mut tex)) }
            .map_err(|e| format!("CreateTexture2D (gpu_frame): {e}"))?;
        let tex = tex.ok_or("no gpu_frame texture")?;
        let res: IDXGIResource = super::cast(&tex)?;
        // SAFETY: `tex` was created with `D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX`.
        let handle =
            unsafe { res.GetSharedHandle() }.map_err(|e| format!("GetSharedHandle: {e}"))?;
        let mutex: IDXGIKeyedMutex = super::cast(&tex)?;
        Ok((tex, mutex, handle.0 as usize))
    };
    match (make_shared(), make_shared()) {
        (Ok((f0, m0, h0)), Ok((f1, m1, h1))) => Some(GpuSurface {
            adapter,
            shared_handles: [h0, h1],
            frames: [f0, f1],
            mutexes: [m0, m1],
            latest_slot: Arc::new(AtomicUsize::new(0)),
            encoding_slot: Arc::new(AtomicUsize::new(usize::MAX)),
            local_lock: Arc::new(Mutex::new(())),
            ctx,
            width,
            height,
        }),
        (Err(e), _) | (_, Err(e)) => {
            log::debug!("shared GPU texture ring unavailable ({e}); CPU capture only");
            None
        }
    }
}

fn open_dup() -> Result<Dup, String> {
    let out = super::output().ok_or("no display attached to the desktop")?;
    let mut device: Option<ID3D11Device> = None;
    let mut ctx: Option<ID3D11DeviceContext> = None;
    // SAFETY: `out.adapter` is a valid DXGI adapter; pointers receive created COM objects.
    unsafe {
        D3D11CreateDevice(
            &out.adapter,
            D3D_DRIVER_TYPE_UNKNOWN,
            HMODULE::default(),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut ctx),
        )
    }
    .map_err(|e| format!("D3D11CreateDevice: {e}"))?;
    let (device, ctx) = (device.ok_or("no D3D11 device")?, ctx.ok_or("no context")?);
    if let Ok(mt) = super::cast::<_, ID3D11Multithread>(&ctx) {
        // SAFETY: Enables D3D11 context synchronization for `snapshot()` staging reads.
        unsafe {
            let _ = mt.SetMultithreadProtected(true);
        }
    }
    if let Ok(dxgi_dev) = super::cast::<_, IDXGIDevice>(&device) {
        // Prioritize desktop capture ahead of heavy 3D queues (best effort; ignored if unprivileged).
        // SAFETY: `dxgi_dev` is a live `IDXGIDevice`; priority 7 is the highest valid WDDM level.
        unsafe {
            let _ = dxgi_dev.SetGPUThreadPriority(7);
        }
    }
    let adapter: IDXGIAdapter = super::cast(&out.adapter)?;
    let (dup, width, height) = open_output_dup(&device)?;
    let gpu = try_make_gpu_ring(adapter, &device, ctx.clone(), width, height);

    let staging_desc = D3D11_TEXTURE2D_DESC {
        Width: width,
        Height: height,
        MipLevels: 1,
        ArraySize: 1,
        Format: DXGI_FORMAT_B8G8R8A8_UNORM,
        SampleDesc: DXGI_SAMPLE_DESC {
            Count: 1,
            Quality: 0,
        },
        Usage: D3D11_USAGE_STAGING,
        BindFlags: 0,
        CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
        MiscFlags: 0,
    };
    let mut staging = None;
    // SAFETY: `device` is live and `staging_desc` describes a valid CPU-readable staging texture.
    unsafe { device.CreateTexture2D(&staging_desc, None, Some(&mut staging)) }
        .map_err(|e| format!("CreateTexture2D: {e}"))?;

    Ok(Dup {
        device,
        ctx,
        dup: Some(dup),
        gpu,
        staging: staging.ok_or("no staging texture")?,
        width,
        height,
        moves_buf: Vec::new(),
        dirty_buf: Vec::new(),
        rects_buf: Vec::new(),
    })
}

/// Changed rectangles of the frame just acquired, clipped to the screen, reusing `d`'s buffers.
fn fill_frame_rects(
    dup: &IDXGIOutputDuplication,
    width: u32,
    height: u32,
    info: &DXGI_OUTDUPL_FRAME_INFO,
    moves: &mut Vec<DXGI_OUTDUPL_MOVE_RECT>,
    dirty: &mut Vec<RECT>,
    out: &mut Vec<(u32, u32, u32, u32)>,
) {
    out.clear();
    let (w, h) = (width as i32, height as i32);
    let mut push = |r: RECT| {
        let (x0, y0) = (r.left.clamp(0, w), r.top.clamp(0, h));
        let (x1, y1) = (r.right.clamp(0, w), r.bottom.clamp(0, h));
        if x1 > x0 && y1 > y0 {
            out.push((x0 as u32, y0 as u32, x1 as u32, y1 as u32));
        }
    };
    let size = info.TotalMetadataBufferSize as usize;
    if size == 0 {
        return;
    }
    // Moved areas: the destination changed (the image already shows the move).
    let need_moves = size / 24 + 1;
    if moves.len() < need_moves {
        moves.resize(need_moves, DXGI_OUTDUPL_MOVE_RECT::default());
    }
    let mut need = 0u32;
    let bytes = (moves.len() * std::mem::size_of::<DXGI_OUTDUPL_MOVE_RECT>()) as u32;
    // SAFETY: `moves` has `bytes` capacity matching `GetFrameMoveRects`.
    if unsafe { dup.GetFrameMoveRects(bytes, moves.as_mut_ptr(), &mut need) }.is_ok() {
        let n = need as usize / std::mem::size_of::<DXGI_OUTDUPL_MOVE_RECT>();
        for m in &moves[..n] {
            push(m.DestinationRect);
        }
    }
    let need_dirty = size / 16 + 1;
    if dirty.len() < need_dirty {
        dirty.resize(need_dirty, RECT::default());
    }
    let bytes = (dirty.len() * std::mem::size_of::<RECT>()) as u32;
    // SAFETY: `dirty` has `bytes` capacity matching `GetFrameDirtyRects`.
    if unsafe { dup.GetFrameDirtyRects(bytes, dirty.as_mut_ptr(), &mut need) }.is_ok() {
        let n = need as usize / std::mem::size_of::<RECT>();
        for &r in &dirty[..n] {
            push(r);
        }
    }
}

/// Copies `rects` of the acquired desktop image into the GPU ring (when GPU encoding is active
/// or initializing) and/or into CPU `shared.buf` (in `x264` mode).
fn copy_rects(
    d: &Dup,
    image: &IDXGIResource,
    rects: &[(u32, u32, u32, u32)],
    shared: &Mutex<Shared>,
    gpu_only: bool,
    full_frame: bool,
) -> Result<(), String> {
    let tex: ID3D11Texture2D = super::cast(image)?;

    if let Some(gpu) = &d.gpu {
        // Populate the GPU ring while NVENC is active, and on the very first frame so NVENC
        // immediately has valid desktop pixels if enabled after `Capturer::new`.
        if gpu_only || full_frame {
            let latest = gpu.latest_slot.load(Ordering::Acquire);
            let encoding = gpu.encoding_slot.load(Ordering::Acquire);
            let candidate = 1 - latest;
            let slot = if candidate == encoding {
                latest
            } else {
                candidate
            };
            let _local = gpu.local_lock.lock();
            // SAFETY: `gpu.mutexes[slot]` guards cross-device access to `gpu.frames[slot]`;
            // `_local` prevents same-device concurrent `AcquireSync` with `Capturer::snapshot()`.
            unsafe {
                gpu.mutexes[slot]
                    .AcquireSync(0, 1000)
                    .map_err(|e| format!("AcquireSync (capture): {e}"))?;
            }
            let _guard = KeyedMutexGuard(&gpu.mutexes[slot]);
            // SAFETY: `tex` and `gpu.frames[slot]` share `d.device` and `B8G8R8A8_UNORM`.
            unsafe {
                d.ctx.CopyResource(&gpu.frames[slot], &tex);
                d.ctx.Flush();
            }
            drop(_guard);
            drop(_local);
            if gpu_only {
                let mut s = shared.lock();
                s.rects.extend_from_slice(rects);
                s.frames += 1;
                drop(s);
                gpu.latest_slot.store(slot, Ordering::Release);
                return Ok(());
            }
            gpu.latest_slot.store(slot, Ordering::Release);
        }
    }

    if gpu_only {
        let mut s = shared.lock();
        s.rects.extend_from_slice(rects);
        s.frames += 1;
        return Ok(());
    }

    // CPU (`x264`) mode: stage changed rectangles into CPU memory.
    // SAFETY: `d.staging` has `D3D11_CPU_ACCESS_READ` and the same dimensions/format as `tex`.
    unsafe {
        if full_frame || rects.len() > 32 {
            d.ctx.CopyResource(&d.staging, &tex);
        } else {
            for &(x0, y0, x1, y1) in rects {
                let b = D3D11_BOX {
                    left: x0,
                    top: y0,
                    front: 0,
                    right: x1,
                    bottom: y1,
                    back: 1,
                };
                d.ctx
                    .CopySubresourceRegion(&d.staging, 0, x0, y0, 0, &tex, 0, Some(&b));
            }
        }
        let mut m = D3D11_MAPPED_SUBRESOURCE::default();
        d.ctx
            .Map(&d.staging, 0, D3D11_MAP_READ, 0, Some(&mut m))
            .map_err(|e| format!("Map: {e}"))?;
        let pitch = m.RowPitch as usize;
        let src = m.pData as *const u8;
        let row = d.width as usize * 4;
        let need_buf = row * d.height as usize;
        {
            let mut s = shared.lock();
            if s.buf.len() != need_buf {
                s.buf.resize(need_buf, 0);
            }
            for &(x0, y0, x1, y1) in rects {
                let (a, len) = (x0 as usize * 4, (x1 - x0) as usize * 4);
                for y in y0 as usize..y1 as usize {
                    std::ptr::copy_nonoverlapping(
                        src.add(y * pitch + a),
                        s.buf.as_mut_ptr().add(y * row + a),
                        len,
                    );
                }
            }
            s.rects.extend_from_slice(rects);
            s.frames += 1;
        }
        d.ctx.Unmap(&d.staging, 0);
    }
    Ok(())
}

/// Attempts to reopen Desktop Duplication on the existing D3D11 device so NVENC stays alive
/// across desktop switches (UAC prompt, lock screen). Returns `false` if the pipeline must
/// rebuild (resolution change or lost D3D11 device).
fn reopen_same_device(d: &mut Dup, stop: &AtomicBool) -> bool {
    d.dup = None;
    // SAFETY: `d.device` is live.
    if unsafe { d.device.GetDeviceRemovedReason() }.is_err() {
        return false;
    }
    loop {
        if stop.load(Ordering::Relaxed) {
            return false;
        }
        super::follow_input_desktop();
        match open_output_dup(&d.device) {
            Ok((dup, w, h)) => {
                if (w, h) != (d.width, d.height) {
                    drop(dup);
                    return false;
                }
                d.dup = Some(dup);
                return true;
            }
            Err(e) => {
                log::debug!("reopening capture: {e}");
                // SAFETY: Check whether the D3D11 device was removed while waiting.
                if unsafe { d.device.GetDeviceRemovedReason() }.is_err() {
                    return false;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
    }
}

/// Takes desktop images until `stop`; reopens duplication when Windows takes it away
/// (desktop switch, UAC prompt, mode change).
fn capture_thread(
    mut d: Dup,
    shared: Arc<Mutex<Shared>>,
    gpu_only: Arc<AtomicBool>,
    wake: Arc<Wake>,
    stop: Arc<AtomicBool>,
) {
    let debug = std::env::var("VOXL_DEBUG_DAMAGE").is_ok();
    let full = [(0, 0, d.width, d.height)];
    let mut first = true;
    let mut was_gpu_only = gpu_only.load(Ordering::Relaxed);
    let mut last_gpu_frame: Option<Instant> = None;
    // Pace DXGI acquisition slightly below a 60 fps slot (~70 Hz) in GPU mode so high-FPS
    // full-screen apps coalesce inside DWM instead of triggering redundant VRAM copies.
    const GPU_PACE: Duration = Duration::from_millis(14);

    while !stop.load(Ordering::Relaxed) {
        let is_gpu_only = gpu_only.load(Ordering::Relaxed);
        if was_gpu_only && !is_gpu_only {
            first = true;
        }
        was_gpu_only = is_gpu_only;

        if is_gpu_only && !first {
            if let Some(prev) = last_gpu_frame {
                let el = prev.elapsed();
                if el < GPU_PACE {
                    std::thread::sleep(GPU_PACE - el);
                }
            }
        }

        let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
        let mut image: Option<IDXGIResource> = None;
        let acquire_res = {
            let Some(dup) = d.dup.as_ref() else {
                if !reopen_same_device(&mut d, &stop) {
                    if !stop.load(Ordering::Relaxed) {
                        shared.lock().rebuild = true;
                        wake.signal();
                    }
                    break;
                }
                first = true;
                continue;
            };
            // SAFETY: `dup` is a live `IDXGIOutputDuplication`.
            unsafe { dup.AcquireNextFrame(100, &mut info, &mut image) }
        };
        match acquire_res {
            Ok(()) => {}
            Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => continue,
            Err(e) => {
                // Access lost (desktop switch, UAC, mode change): try reopening duplication on
                // the same D3D11 device so NVENC stays alive, or signal a full pipeline rebuild.
                log::info!("desktop duplication interrupted ({e}); reopening");
                drop(image);
                if !reopen_same_device(&mut d, &stop) {
                    if !stop.load(Ordering::Relaxed) {
                        shared.lock().rebuild = true;
                        wake.signal();
                    }
                    break;
                }
                first = true;
                continue;
            }
        }
        // Only the pointer moved: no new desktop image.
        if info.LastPresentTime == 0 && !first {
            if let Some(dup) = d.dup.as_ref() {
                // SAFETY: Matches the successful `AcquireNextFrame` above.
                let _ = unsafe { dup.ReleaseFrame() };
            }
            continue;
        }
        let has_rects = if first {
            true
        } else {
            if let Some(dup) = d.dup.as_ref() {
                fill_frame_rects(
                    dup,
                    d.width,
                    d.height,
                    &info,
                    &mut d.moves_buf,
                    &mut d.dirty_buf,
                    &mut d.rects_buf,
                );
            } else {
                d.rects_buf.clear();
            }
            !d.rects_buf.is_empty()
        };
        let rects: &[(u32, u32, u32, u32)] = if first { &full } else { &d.rects_buf };
        if debug {
            log::info!("frame dirty {rects:?}");
        }
        let res = match &image {
            Some(img) if has_rects => copy_rects(&d, img, rects, &shared, is_gpu_only, first),
            _ => Ok(()),
        };
        drop(image);
        if let Some(dup) = d.dup.as_ref() {
            // SAFETY: Matches the successful `AcquireNextFrame` above.
            let _ = unsafe { dup.ReleaseFrame() };
        }
        match res {
            Ok(()) if has_rects => {
                first = false;
                if is_gpu_only {
                    last_gpu_frame = Some(Instant::now());
                }
                wake.signal();
            }
            Ok(()) => {}
            Err(e) => log::warn!("capture: {e}"),
        }
    }
    // Release duplication before dropping the D3D11 device that owns it.
    d.dup = None;
    drop(d.device);
}

struct InitInfo {
    width: u32,
    height: u32,
    gpu: Option<GpuSurface>,
    device: ID3D11Device,
}

// SAFETY: `InitInfo` transfers COM handles across the startup channel once.
unsafe impl Send for InitInfo {}

impl Capturer {
    pub fn new(_display: Option<&str>) -> Result<Self, String> {
        let wake = Arc::new(Wake::new().map_err(|e| e.to_string())?);
        let stop = Arc::new(AtomicBool::new(false));
        let gpu_only = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(Mutex::new(Shared {
            buf: Vec::new(),
            rects: Vec::new(),
            frames: 0,
            rebuild: false,
        }));
        // D3D objects stay on the thread that made them; it reports the size and GPU handles back.
        let (tx, rx) = std::sync::mpsc::channel::<Result<InitInfo, String>>();
        let thread = {
            let (shared, gpu_only, wake, stop) =
                (shared.clone(), gpu_only.clone(), wake.clone(), stop.clone());
            std::thread::Builder::new()
                .name("capture".into())
                .spawn(move || {
                    super::follow_input_desktop();
                    match open_dup() {
                        Ok(d) => {
                            let info = InitInfo {
                                width: d.width,
                                height: d.height,
                                gpu: d.gpu.clone(),
                                device: d.device.clone(),
                            };
                            let _ = tx.send(Ok(info));
                            capture_thread(d, shared, gpu_only, wake, stop);
                        }
                        Err(e) => {
                            let _ = tx.send(Err(e));
                        }
                    }
                })
                .map_err(|e| e.to_string())?
        };
        let init = rx
            .recv_timeout(Duration::from_secs(10))
            .map_err(|_| "timed out starting capture".to_string())??;
        let (width, height) = (init.width, init.height);
        let r = super::output().map(|o| o.rect()).unwrap_or_default();
        let geometry = Geometry {
            left: r.left,
            top: r.top,
            width,
            height,
        };
        *super::GEOMETRY.lock() = Some(geometry);
        // Encoders want even sizes; the odd last row or column is left out.
        let (width, height) = (width & !1, height & !1);
        let mut me = Capturer {
            width,
            height,
            geometry,
            shared,
            gpu: init.gpu,
            snapshot_staging: None,
            device: init.device,
            gpu_only,
            wake,
            // Allocated lazily on first CPU-mode grab or snapshot.
            frame: Vec::new(),
            damaged: true,
            damaged_at: None,
            acc: None,
            mb_dirty: vec![0; (width as usize).div_ceil(16) * (height as usize).div_ceil(16)],
            mb_cols: (width as usize).div_ceil(16),
            changes: Vec::new(),
            stop,
            thread: Some(thread),
            last_check: Instant::now(),
            rebuild: false,
        };
        // Duplication opens with a full frame; have it before anything is converted.
        let t = Instant::now();
        while me.shared.lock().frames == 0 && t.elapsed() < Duration::from_secs(3) {
            std::thread::sleep(Duration::from_millis(5));
        }
        if me.shared.lock().frames == 0 {
            log::warn!("no frame from desktop duplication yet");
        }
        me.pump()?;
        me.grab(me.full())?;
        log::info!("capturing with DXGI Desktop Duplication at {width}x{height}");
        Ok(me)
    }

    /// Returns the shared 2-slot GPU texture ring for zero-copy NVENC, if supported by the adapter.
    pub fn gpu_surface(&self) -> Option<GpuSurface> {
        self.gpu.clone()
    }

    /// Enables or disables GPU-only mode (skips CPU staging readbacks and frees CPU buffers).
    pub fn set_gpu_only(&mut self, on: bool) {
        self.gpu_only.store(on, Ordering::Relaxed);
        if on {
            self.frame = Vec::new();
            self.shared.lock().buf = Vec::new();
        }
    }

    pub fn fd(&self) -> Waitable<'_> {
        self.wake.waitable()
    }

    /// Take changed areas that arrived since the last call.
    pub fn pump(&mut self) -> Result<(), String> {
        self.wake.drain();
        let rects = {
            let mut s = self.shared.lock();
            if s.rebuild {
                self.rebuild = true;
            }
            std::mem::take(&mut s.rects)
        };
        self.add_damage(rects);
        if self.last_check.elapsed() >= Duration::from_secs(1) {
            self.last_check = Instant::now();
            // The display moved on the virtual desktop (another display arranged).
            if let Some(r) = super::output().map(|o| o.rect()) {
                let (w, h) = ((r.right - r.left) as u32, (r.bottom - r.top) as u32);
                if (w, h) != (self.geometry.width, self.geometry.height) {
                    log::info!("display changed; restarting capture");
                    self.rebuild = true;
                } else if (r.left, r.top) != (self.geometry.left, self.geometry.top) {
                    self.geometry.left = r.left;
                    self.geometry.top = r.top;
                    *super::GEOMETRY.lock() = Some(self.geometry);
                }
            }
        }
        Ok(())
    }

    /// Record changed areas: rows and blocks for the encoder, `changes` for /wait.
    fn add_damage(&mut self, rects: Vec<(u32, u32, u32, u32)>) {
        let gpu_only = self.gpu_only.load(Ordering::Relaxed);
        for (x0, y0, x1, y1) in rects {
            let (x1, y1) = (x1.min(self.width), y1.min(self.height));
            if x1 <= x0 || y1 <= y0 {
                continue;
            }
            DAMAGE_EVENTS.fetch_add(1, Ordering::Relaxed);
            if !gpu_only {
                let (c0, c1) = (x0 as usize / 16, (x1 as usize).div_ceil(16));
                for row in (y0 as usize / 16)..(y1 as usize).div_ceil(16) {
                    self.mb_dirty[row * self.mb_cols + c0..row * self.mb_cols + c1].fill(1);
                }
            }
            self.acc = Some(match self.acc {
                Some((a, b)) => (a.min(y0), b.max(y1)),
                None => (y0, y1),
            });
            self.changes.push((x0, y0, x1, y1));
            self.damaged = true;
            self.damaged_at.get_or_insert_with(Instant::now);
        }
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

    /// Copy rows [y0, y1) of the newest desktop image into the frame conversions read.
    pub fn grab(&mut self, band: Band) -> Result<(), String> {
        if self.gpu_only.load(Ordering::Relaxed) {
            return Ok(());
        }
        let row = self.geometry.width as usize * 4;
        let need = row * self.geometry.height as usize;
        if self.frame.len() != need {
            self.frame.resize(need, 0);
        }
        let (a, b) = (band.y0 as usize * row, band.y1 as usize * row);
        let s = self.shared.lock();
        if s.buf.len() >= b && self.frame.len() >= b {
            self.frame[a..b].copy_from_slice(&s.buf[a..b]);
        }
        Ok(())
    }

    /// Convert rows [y0, y1) of the current frame into `dst`.
    pub fn convert(&self, dst: &mut crate::convert::I420, y0: usize, y1: usize, threads: usize) {
        if self.gpu_only.load(Ordering::Relaxed) {
            return;
        }
        let stride = self.geometry.width as usize * 4;
        crate::convert::convert_band(
            &self.frame,
            stride,
            dst,
            y0,
            y1.min(self.height as usize),
            threads,
        );
    }

    /// The current frame as packed BGRX (`width * 4` bytes per row), for screenshots.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, String> {
        if self.gpu_only.load(Ordering::Relaxed) {
            if let Some(gpu) = self.gpu.clone() {
                let (row, h) = (self.width as usize * 4, self.height as usize);
                let mut out = Vec::with_capacity(row * h);
                let slot = gpu.latest_slot.load(Ordering::Acquire);
                let rects = std::mem::take(&mut self.shared.lock().rects);
                self.add_damage(rects);
                let staging = match &self.snapshot_staging {
                    Some(s) => s,
                    None => {
                        let desc = D3D11_TEXTURE2D_DESC {
                            Width: self.geometry.width,
                            Height: self.geometry.height,
                            MipLevels: 1,
                            ArraySize: 1,
                            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                            SampleDesc: DXGI_SAMPLE_DESC {
                                Count: 1,
                                Quality: 0,
                            },
                            Usage: D3D11_USAGE_STAGING,
                            BindFlags: 0,
                            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                            MiscFlags: 0,
                        };
                        let mut tex = None;
                        // SAFETY: `self.device` is live and `desc` describes a CPU-readable staging texture.
                        unsafe { self.device.CreateTexture2D(&desc, None, Some(&mut tex)) }
                            .map_err(|e| format!("CreateTexture2D (snapshot): {e}"))?;
                        self.snapshot_staging
                            .insert(tex.ok_or("no snapshot staging texture")?)
                    }
                };
                {
                    let _local = gpu.local_lock.lock();
                    // SAFETY: `gpu.mutexes[slot]` guards cross-device access to `gpu.frames[slot]`;
                    // `_local` serializes same-device `AcquireSync` with `capture_thread`.
                    unsafe {
                        gpu.mutexes[slot]
                            .AcquireSync(0, 1000)
                            .map_err(|e| format!("AcquireSync (snapshot): {e}"))?;
                    }
                    let _guard = KeyedMutexGuard(&gpu.mutexes[slot]);
                    // SAFETY: `staging` and `gpu.frames[slot]` share the capture device.
                    unsafe {
                        gpu.ctx.CopyResource(staging, &gpu.frames[slot]);
                        gpu.ctx.Flush();
                    }
                }
                // SAFETY: `staging` is exclusive to `Capturer` and holds the completed snapshot copy.
                unsafe {
                    let mut m = D3D11_MAPPED_SUBRESOURCE::default();
                    gpu.ctx
                        .Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut m))
                        .map_err(|e| format!("Map (snapshot): {e}"))?;
                    let pitch = m.RowPitch as usize;
                    let src = m.pData as *const u8;
                    for y in 0..h {
                        out.extend_from_slice(std::slice::from_raw_parts(src.add(y * pitch), row));
                    }
                    gpu.ctx.Unmap(staging, 0);
                }
                return Ok(out);
            }
        }

        // The capture thread updates the image and its changed areas together under this
        // lock, so taking both under it leaves `changes` holding the damage for exactly
        // these pixels.
        let need = self.geometry.width as usize * self.geometry.height as usize * 4;
        if self.frame.len() != need {
            self.frame.resize(need, 0);
        }
        let rects = {
            let mut s = self.shared.lock();
            let n = s.buf.len().min(self.frame.len());
            self.frame[..n].copy_from_slice(&s.buf[..n]);
            std::mem::take(&mut s.rects)
        };
        self.add_damage(rects);
        let (row, h) = (self.width as usize * 4, self.height as usize);
        let stride = self.geometry.width as usize * 4;
        let mut out = Vec::with_capacity(row * h);
        for line in self.frame.chunks_exact(stride).take(h) {
            out.extend_from_slice(&line[..row]);
        }
        Ok(out)
    }

    /// The current frame as BGRX (BGRA, alpha unused) and its stride.
    pub fn bgrx(&self) -> Option<(&[u8], usize)> {
        if self.gpu_only.load(Ordering::Relaxed) {
            None
        } else {
            Some((&self.frame, self.geometry.width as usize * 4))
        }
    }

    /// The display changed or duplication ended: capture must be set up again.
    pub fn needs_rebuild(&self) -> bool {
        self.rebuild
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
