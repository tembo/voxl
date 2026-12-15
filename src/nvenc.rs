//! Thin safe wrapper around NVIDIA's NVENC H.264 encoder over Direct3D 11 (`nvEncodeAPI64.dll`).
//!
//! Uses a dedicated `ID3D11Device` on the capture adapter so DXGI `AcquireNextFrame` never
//! stalls NVENC behind `ID3D11Multithread`. Two DXGI keyed-mutex shared textures from
//! `win::capture::GpuSurface` are registered directly with NVENC (zero extra VRAM copy per
//! frame), falling back to a local copy texture for multi-stripe crops or drivers that decline
//! direct shared registration.

#![cfg(windows)]
#![allow(
    non_camel_case_types,
    non_upper_case_globals,
    non_snake_case,
    dead_code
)]

#[allow(
    unknown_lints,
    unnecessary_transmutes,
    non_camel_case_types,
    non_upper_case_globals,
    non_snake_case,
    dead_code,
    unused_imports,
    clippy::all
)]
mod ffi {
    include!(concat!(env!("OUT_DIR"), "/nvenc.rs"));
}

use crate::encoder::{vbv_buffer_kbit, Encoded, EncoderConfig};
use crate::win::capture::GpuSurface;
use std::ffi::{c_char, c_void, CStr};
use std::ptr;
use std::sync::atomic::Ordering;
use windows::core::Interface;
use windows::Win32::Foundation::{HANDLE, HMODULE};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Multithread, ID3D11Texture2D,
    D3D11_BIND_RENDER_TARGET, D3D11_BOX, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_SDK_VERSION,
    D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{IDXGIDevice, IDXGIKeyedMutex};

extern "system" {
    fn LoadLibraryA(lp_lib_file_name: *const c_char) -> *mut c_void;
    fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const c_char) -> *mut c_void;
    fn FreeLibrary(h_lib_module: *mut c_void) -> i32;
    fn CreateEventA(
        lp_event_attributes: *mut c_void,
        b_manual_reset: i32,
        b_initial_state: i32,
        lp_name: *const c_char,
    ) -> *mut c_void;
    fn WaitForSingleObject(h_handle: *mut c_void, dw_milliseconds: u32) -> u32;
    fn CloseHandle(h_object: *mut c_void) -> i32;
}

const WAIT_OBJECT_0: u32 = 0;

const NV_ENC_CODEC_H264_GUID: ffi::GUID = ffi::GUID {
    Data1: 0x6bc82762,
    Data2: 0x4e63,
    Data3: 0x4ca4,
    Data4: [0xaa, 0x85, 0x1e, 0x50, 0xf3, 0x21, 0xf6, 0xbf],
};

const NV_ENC_H264_PROFILE_HIGH_GUID: ffi::GUID = ffi::GUID {
    Data1: 0xe7cbc309,
    Data2: 0x4f7a,
    Data3: 0x4b89,
    Data4: [0xaf, 0x2a, 0xd5, 0x37, 0xc9, 0x2b, 0xe3, 0x10],
};

const NV_ENC_PRESET_P1_GUID: ffi::GUID = ffi::GUID {
    Data1: 0xfc0a8d3e,
    Data2: 0x45f8,
    Data3: 0x4cf8,
    Data4: [0x80, 0xc7, 0x29, 0x88, 0x71, 0x59, 0x0e, 0xbf],
};

const NV_ENC_PRESET_P2_GUID: ffi::GUID = ffi::GUID {
    Data1: 0xf581cfb8,
    Data2: 0x88d6,
    Data3: 0x4381,
    Data4: [0x93, 0xf0, 0xdf, 0x13, 0xf9, 0xc2, 0x7d, 0xab],
};

const NV_ENC_PRESET_P3_GUID: ffi::GUID = ffi::GUID {
    Data1: 0x36850110,
    Data2: 0x3a07,
    Data3: 0x441f,
    Data4: [0x94, 0xd5, 0x36, 0x70, 0x63, 0x1f, 0x91, 0xf6],
};

const NV_ENC_PRESET_P4_GUID: ffi::GUID = ffi::GUID {
    Data1: 0x90a7b826,
    Data2: 0xdf06,
    Data3: 0x4862,
    Data4: [0xb9, 0xd2, 0xcd, 0x6d, 0x73, 0xa0, 0x86, 0x81],
};

const NV_ENC_PRESET_P5_GUID: ffi::GUID = ffi::GUID {
    Data1: 0x21c6e6b4,
    Data2: 0x297a,
    Data3: 0x4cba,
    Data4: [0x99, 0x8f, 0xb6, 0xcb, 0xde, 0x72, 0xad, 0xe3],
};

const NV_ENC_PRESET_P6_GUID: ffi::GUID = ffi::GUID {
    Data1: 0x8e75c279,
    Data2: 0x6299,
    Data3: 0x4ab6,
    Data4: [0x83, 0x02, 0x0b, 0x21, 0x5a, 0x33, 0x5c, 0xf5],
};

const NV_ENC_PRESET_P7_GUID: ffi::GUID = ffi::GUID {
    Data1: 0x84848c12,
    Data2: 0x6f71,
    Data3: 0x4c13,
    Data4: [0x93, 0x1b, 0x53, 0xe2, 0x83, 0xf5, 0x79, 0x74],
};

const NVENCAPI_VERSION: u32 = ffi::NVENCAPI_MAJOR_VERSION | (ffi::NVENCAPI_MINOR_VERSION << 24);

const fn struct_ver(ver: u32) -> u32 {
    NVENCAPI_VERSION | (ver << 16) | (0x7 << 28)
}

const fn struct_ver_ex(ver: u32) -> u32 {
    struct_ver(ver) | (1u32 << 31)
}

const VER_FUNCTION_LIST: u32 = struct_ver(2);
const VER_OPEN_SESSION_EX: u32 = struct_ver(1);
const VER_PRESET_CONFIG: u32 = struct_ver_ex(4);
const VER_CONFIG: u32 = struct_ver_ex(8);
const VER_INIT_PARAMS: u32 = struct_ver_ex(6);
const VER_RECONFIG_PARAMS: u32 = struct_ver_ex(1);
const VER_REGISTER_RESOURCE: u32 = struct_ver(4);
const VER_MAP_INPUT_RESOURCE: u32 = struct_ver(4);
const VER_CREATE_BITSTREAM: u32 = struct_ver(1);
const VER_EVENT_PARAMS: u32 = struct_ver(1);
const VER_PIC_PARAMS: u32 = struct_ver_ex(6);
const VER_LOCK_BITSTREAM: u32 = struct_ver_ex(1);

type CreateInstanceFn =
    unsafe extern "C" fn(*mut ffi::NV_ENCODE_API_FUNCTION_LIST) -> ffi::NVENCSTATUS;
type GetMaxVersionFn = unsafe extern "C" fn(*mut u32) -> ffi::NVENCSTATUS;

struct NvencLibrary {
    module: *mut c_void,
    fns: Box<ffi::NV_ENCODE_API_FUNCTION_LIST>,
    max_version: Option<(u32, u32)>,
}

impl NvencLibrary {
    fn load() -> Result<Self, String> {
        // SAFETY: `LoadLibraryA` is called with a static NUL-terminated ASCII DLL name.
        let module = unsafe { LoadLibraryA(c"nvEncodeAPI64.dll".as_ptr()) };
        if module.is_null() {
            return Err("nvEncodeAPI64.dll not found (NVIDIA driver unavailable)".into());
        }
        // SAFETY: `module` is a valid non-null HMODULE returned by `LoadLibraryA`.
        let max_version = unsafe {
            let sym = GetProcAddress(module, c"NvEncodeAPIGetMaxSupportedVersion".as_ptr());
            if sym.is_null() {
                None
            } else {
                let func: GetMaxVersionFn = std::mem::transmute(sym);
                let mut v = 0u32;
                if func(&mut v) == ffi::_NVENCSTATUS_NV_ENC_SUCCESS {
                    Some((v >> 4, v & 0xf))
                } else {
                    None
                }
            }
        };
        // SAFETY: `module` is valid; symbol signature matches NVIDIA `nvEncodeAPI.h`.
        let create_sym = unsafe { GetProcAddress(module, c"NvEncodeAPICreateInstance".as_ptr()) };
        if create_sym.is_null() {
            // SAFETY: `module` is valid and will not be used again.
            unsafe {
                FreeLibrary(module);
            }
            return Err("NvEncodeAPICreateInstance missing in nvEncodeAPI64.dll".into());
        }
        let mut fns = Box::new(ffi::NV_ENCODE_API_FUNCTION_LIST {
            version: VER_FUNCTION_LIST,
            ..Default::default()
        });
        // SAFETY: `create_sym` is the exported `NvEncodeAPICreateInstance` entry point,
        // and `fns` has its `version` set to `NV_ENCODE_API_FUNCTION_LIST_VER`.
        let status = unsafe {
            let create: CreateInstanceFn = std::mem::transmute(create_sym);
            create(&mut *fns)
        };
        if status != ffi::_NVENCSTATUS_NV_ENC_SUCCESS {
            // SAFETY: `module` is valid and owned here.
            unsafe {
                FreeLibrary(module);
            }
            return Err(format!(
                "NvEncodeAPICreateInstance failed (status {status}, max_version {max_version:?})"
            ));
        }
        Ok(NvencLibrary {
            module,
            fns,
            max_version,
        })
    }
}

impl Drop for NvencLibrary {
    fn drop(&mut self) {
        if !self.module.is_null() {
            // SAFETY: `self.module` was returned by `LoadLibraryA` and is freed only after
            // all NVENC encoder handles using it have been destroyed.
            unsafe {
                FreeLibrary(self.module);
            }
            self.module = ptr::null_mut();
        }
    }
}

enum InputBinding {
    /// Both 2-slot DXGI shared ring textures are registered directly with NVENC so each frame
    /// encodes straight from the captured VRAM slot without an extra `CopyResource` or `Flush`.
    Direct([ffi::NV_ENC_REGISTERED_PTR; 2]),
    /// Fallback for multi-stripe crops or drivers disallowing direct registration on shared textures.
    Copy {
        tex: ID3D11Texture2D,
        registered: ffi::NV_ENC_REGISTERED_PTR,
    },
}

pub struct NvencEncoder {
    encoder: *mut c_void,
    input: InputBinding,
    bitstream: ffi::NV_ENC_OUTPUT_PTR,
    completion_event: *mut c_void,
    init_params: Box<ffi::NV_ENC_INITIALIZE_PARAMS>,
    encode_cfg: Box<ffi::NV_ENC_CONFIG>,
    shared_frames: [ID3D11Texture2D; 2],
    shared_mutexes: [IDXGIKeyedMutex; 2],
    enc_ctx: ID3D11DeviceContext,
    enc_device: ID3D11Device,
    /// Keeps both capture-side shared textures alive for the lifetime of `shared_frames`.
    _owner_surface: GpuSurface,
    pts: i64,
    fps: u32,
    width: u32,
    height: u32,
    applied_cq: u8,
    applied_cq_lsb: u8,
    applied_max_bps: u32,
    applied_vbv_bits: u32,
    pub preset_label: &'static str,
    pub tuning_label: &'static str,
    // Declared last so `FreeLibrary` runs strictly after `Drop::drop` destroys the encoder
    // and after `enc_device` is released.
    lib: NvencLibrary,
}

// SAFETY: `NvencEncoder` owns its NVENC session, isolated `ID3D11Device`, registered textures,
// and bitstream buffer exclusively, and is moved once to its dedicated stripe worker thread.
// Cross-device reads of `shared_frames` are synchronized via `IDXGIKeyedMutex`.
unsafe impl Send for NvencEncoder {}

pub fn map_preset(name: &str) -> (&'static str, ffi::GUID) {
    match name.trim().to_ascii_lowercase().as_str() {
        "p1" | "ultrafast" | "superfast" => ("p1", NV_ENC_PRESET_P1_GUID),
        "p2" => ("p2", NV_ENC_PRESET_P2_GUID),
        "p3" | "veryfast" | "faster" => ("p3", NV_ENC_PRESET_P3_GUID),
        "p4" | "fast" | "medium" => ("p4", NV_ENC_PRESET_P4_GUID),
        "p5" | "slow" => ("p5", NV_ENC_PRESET_P5_GUID),
        "p6" | "slower" => ("p6", NV_ENC_PRESET_P6_GUID),
        "p7" | "veryslow" | "placebo" => ("p7", NV_ENC_PRESET_P7_GUID),
        _ => ("p1", NV_ENC_PRESET_P1_GUID),
    }
}

/// Converts x264-style CRF (0..51) to NVENC's 8.8 fixed-point `targetQuality` + `targetQualityLSB`.
/// Value 0 in NVENC means automatic, so non-zero CRF is clamped to [1.0, 51.0].
pub fn crf_to_cq(crf: f32) -> (u8, u8) {
    let clamped = crf.clamp(1.0, 51.0);
    let whole = clamped.floor() as u8;
    let frac = ((clamped - f32::from(whole)) * 256.0)
        .round()
        .clamp(0.0, 255.0) as u8;
    (whole, frac)
}

fn rate_params_bits(max_kbps: u32, buf_kbit: u32, fps: u32) -> (u32, u32) {
    if max_kbps == 0 {
        return (0, 0);
    }
    let max_bps = max_kbps.saturating_mul(1000);
    // Give NVENC a 250 ms VBV burst window so keyframes stay sharp natively without calling
    // `nvEncReconfigureEncoder` twice around every IDR.
    let burst_bits = max_bps / 4;
    let min_frame_bits = max_bps / fps.max(1);
    let vbv_bits = buf_kbit
        .saturating_mul(1000)
        .max(burst_bits)
        .max(min_frame_bits)
        .max(64_000);
    (max_bps, vbv_bits)
}

fn check_nvenc(
    lib: &NvencLibrary,
    encoder: *mut c_void,
    op: &str,
    status: ffi::NVENCSTATUS,
) -> Result<(), String> {
    if status == ffi::_NVENCSTATUS_NV_ENC_SUCCESS {
        return Ok(());
    }
    let detail = if !encoder.is_null() {
        lib.fns.nvEncGetLastErrorString.and_then(|f| {
            // SAFETY: `encoder` is a live NVENC handle; returned pointer is a static/session C string.
            let p = unsafe { f(encoder) };
            (!p.is_null()).then(|| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
        })
    } else {
        None
    };
    match detail {
        Some(d) if !d.is_empty() => Err(format!("{op} failed (status {status}): {d}")),
        _ => Err(format!("{op} failed (status {status})")),
    }
}

impl NvencEncoder {
    pub fn new(surface: GpuSurface, cfg: &EncoderConfig) -> Result<Self, String> {
        let lib = NvencLibrary::load()?;
        let (preset_label, preset_guid) = map_preset(&cfg.preset);

        // Dedicated D3D11 device on the same GPU adapter so DXGI `AcquireNextFrame` on the
        // capture device never holds `ID3D11Multithread` across NVENC calls.
        let mut enc_device: Option<ID3D11Device> = None;
        let mut enc_ctx: Option<ID3D11DeviceContext> = None;
        // SAFETY: `surface.adapter` is the live DXGI adapter owning the capture texture.
        unsafe {
            D3D11CreateDevice(
                &surface.adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut enc_device),
                None,
                Some(&mut enc_ctx),
            )
        }
        .map_err(|e| format!("D3D11CreateDevice (NVENC): {e}"))?;
        let (enc_device, enc_ctx) = (
            enc_device.ok_or("no NVENC D3D11 device")?,
            enc_ctx.ok_or("no NVENC D3D11 context")?,
        );
        if let Ok(mt) = enc_ctx.cast::<ID3D11Multithread>() {
            // Required by NVENC async mode for NVIDIA's internal worker thread.
            // SAFETY: `mt` belongs to our isolated `enc_device`.
            unsafe {
                let _ = mt.SetMultithreadProtected(true);
            }
        }
        if let Ok(dxgi_dev) = enc_device.cast::<IDXGIDevice>() {
            // Prioritize NVENC ahead of heavy 3D queues (best effort; ignored if unprivileged).
            // SAFETY: `dxgi_dev` is a live `IDXGIDevice`; priority 7 is the highest valid WDDM level.
            unsafe {
                let _ = dxgi_dev.SetGPUThreadPriority(7);
            }
        }
        let open_shared = |h: usize| -> Result<(ID3D11Texture2D, IDXGIKeyedMutex), String> {
            let mut tex: Option<ID3D11Texture2D> = None;
            // SAFETY: `h` is a live DXGI keyed-mutex handle kept alive by `surface.frames` on
            // the same GPU adapter.
            unsafe { enc_device.OpenSharedResource(HANDLE(h as *mut c_void), &mut tex) }
                .map_err(|e| format!("OpenSharedResource (NVENC): {e}"))?;
            let tex = tex.ok_or("OpenSharedResource returned null texture")?;
            let mutex: IDXGIKeyedMutex = tex
                .cast()
                .map_err(|e| format!("IDXGIKeyedMutex (NVENC): {e}"))?;
            Ok((tex, mutex))
        };
        let (sf0, sm0) = open_shared(surface.shared_handles[0])?;
        let (sf1, sm1) = open_shared(surface.shared_handles[1])?;
        let shared_frames = [sf0, sf1];
        let shared_mutexes = [sm0, sm1];

        let mut open_params = ffi::NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS {
            version: VER_OPEN_SESSION_EX,
            deviceType: ffi::_NV_ENC_DEVICE_TYPE_NV_ENC_DEVICE_TYPE_DIRECTX,
            device: enc_device.as_raw(),
            apiVersion: NVENCAPI_VERSION,
            ..Default::default()
        };
        let open_fn = lib
            .fns
            .nvEncOpenEncodeSessionEx
            .ok_or("nvEncOpenEncodeSessionEx missing")?;
        let mut encoder: *mut c_void = ptr::null_mut();
        // SAFETY: `enc_device` is a valid `ID3D11Device` kept alive inside `NvencEncoder`.
        let st = unsafe { open_fn(&mut open_params, &mut encoder) };
        if st != ffi::_NVENCSTATUS_NV_ENC_SUCCESS || encoder.is_null() {
            return Err(format!(
                "nvEncOpenEncodeSessionEx failed (status {st}, driver max {:?})",
                lib.max_version
            ));
        }

        match Self::init_session(
            lib,
            encoder,
            enc_device,
            enc_ctx,
            shared_frames,
            shared_mutexes,
            surface,
            cfg,
            preset_label,
            preset_guid,
        ) {
            Ok(enc) => Ok(enc),
            Err((err, lib, encoder, enc_device)) => {
                if let Some(destroy) = lib.fns.nvEncDestroyEncoder {
                    // SAFETY: `encoder` was successfully opened, has no registered buffers left,
                    // and both `enc_device` and `lib` remain alive for `nvEncDestroyEncoder`.
                    unsafe {
                        let _ = destroy(encoder);
                    }
                }
                drop(enc_device);
                drop(lib);
                Err(err)
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn init_session(
        lib: NvencLibrary,
        encoder: *mut c_void,
        enc_device: ID3D11Device,
        enc_ctx: ID3D11DeviceContext,
        shared_frames: [ID3D11Texture2D; 2],
        shared_mutexes: [IDXGIKeyedMutex; 2],
        surface: GpuSurface,
        cfg: &EncoderConfig,
        preset_label: &'static str,
        preset_guid: ffi::GUID,
    ) -> Result<Self, (String, NvencLibrary, *mut c_void, ID3D11Device)> {
        let get_preset_ex = match lib.fns.nvEncGetEncodePresetConfigEx {
            Some(f) => f,
            None => {
                return Err((
                    "nvEncGetEncodePresetConfigEx missing".into(),
                    lib,
                    encoder,
                    enc_device,
                ))
            }
        };
        let init_fn = match lib.fns.nvEncInitializeEncoder {
            Some(f) => f,
            None => {
                return Err((
                    "nvEncInitializeEncoder missing".into(),
                    lib,
                    encoder,
                    enc_device,
                ))
            }
        };

        let (cq, cq_lsb) = crf_to_cq(cfg.crf);
        let init_buf_kbit = vbv_buffer_kbit(cfg.max_kbps, cfg.fps);
        let (max_bps, vbv_bits) = rate_params_bits(cfg.max_kbps, init_buf_kbit, cfg.fps);

        let tunings = [
            (
                "ultra-low-latency",
                ffi::NV_ENC_TUNING_INFO_NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,
            ),
            (
                "low-latency",
                ffi::NV_ENC_TUNING_INFO_NV_ENC_TUNING_INFO_LOW_LATENCY,
            ),
        ];

        let mut initialized: Option<(
            &'static str,
            Box<ffi::NV_ENC_INITIALIZE_PARAMS>,
            Box<ffi::NV_ENC_CONFIG>,
        )> = None;
        let mut last_err = String::new();

        for (tuning_label, tuning_info) in tunings {
            let mut preset_cfg = ffi::NV_ENC_PRESET_CONFIG {
                version: VER_PRESET_CONFIG,
                presetCfg: ffi::NV_ENC_CONFIG {
                    version: VER_CONFIG,
                    ..Default::default()
                },
                ..Default::default()
            };
            // SAFETY: `encoder` is open and both `version` fields match NVENC 12.1.
            let st = unsafe {
                get_preset_ex(
                    encoder,
                    NV_ENC_CODEC_H264_GUID,
                    preset_guid,
                    tuning_info,
                    &mut preset_cfg,
                )
            };
            if let Err(e) = check_nvenc(&lib, encoder, "nvEncGetEncodePresetConfigEx", st) {
                last_err = e;
                continue;
            }

            let mut encode_cfg = Box::new(preset_cfg.presetCfg);
            encode_cfg.version = VER_CONFIG;
            encode_cfg.profileGUID = NV_ENC_H264_PROFILE_HIGH_GUID;
            encode_cfg.gopLength = ffi::NVENC_INFINITE_GOPLENGTH;
            encode_cfg.frameIntervalP = 1; // I/P only (no B-frames / zero reorder latency).

            // Target-quality VBR with VBV ceiling matches voxl's x264 CRF + VBV model.
            let rc = &mut encode_cfg.rcParams;
            rc.rateControlMode = ffi::_NV_ENC_PARAMS_RC_MODE_NV_ENC_PARAMS_RC_VBR;
            rc.averageBitRate = 0;
            rc.maxBitRate = max_bps;
            rc.vbvBufferSize = vbv_bits;
            rc.vbvInitialDelay = vbv_bits;
            rc.targetQuality = cq;
            rc.targetQualityLSB = cq_lsb;
            rc.set_zeroReorderDelay(1);
            rc.set_enableLookahead(0);
            rc.lookaheadDepth = 0;
            rc.multiPass = ffi::_NV_ENC_MULTI_PASS_NV_ENC_MULTI_PASS_DISABLED;
            rc.set_enableAQ(0);
            rc.set_enableTemporalAQ(0);

            // SAFETY: `encodeGUID` is `NV_ENC_CODEC_H264_GUID`, so `h264Config` is active.
            let h264 = unsafe { &mut encode_cfg.encodeCodecConfig.h264Config };
            h264.idrPeriod = ffi::NVENC_INFINITE_GOPLENGTH;
            h264.chromaFormatIDC = 1; // 4:2:0 for browser WebCodecs compatibility.
            h264.level = ffi::_NV_ENC_LEVEL_NV_ENC_LEVEL_AUTOSELECT as u32;
            h264.entropyCodingMode =
                ffi::_NV_ENC_H264_ENTROPY_CODING_MODE_NV_ENC_H264_ENTROPY_CODING_MODE_CABAC;
            h264.set_repeatSPSPPS(1);
            h264.set_disableSPSPPS(0);
            h264.set_outputAUD(0);
            h264.set_outputBufferingPeriodSEI(0);
            h264.set_outputPictureTimingSEI(0);
            h264.sliceMode = 0;
            h264.sliceModeData = 0;

            let vui = &mut h264.h264VUIParameters;
            vui.videoSignalTypePresentFlag = 1;
            vui.videoFormat = ffi::_NV_ENC_VUI_VIDEO_FORMAT_NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED;
            vui.videoFullRangeFlag = 0;
            vui.colourDescriptionPresentFlag = 1;
            vui.colourPrimaries = ffi::_NV_ENC_VUI_COLOR_PRIMARIES_NV_ENC_VUI_COLOR_PRIMARIES_BT709;
            // Transfer 13 = IEC 61966-2-1 (sRGB), matching DXGI BGRA desktop capture and x264.
            vui.transferCharacteristics = 13 as ffi::NV_ENC_VUI_TRANSFER_CHARACTERISTIC;
            vui.colourMatrix = ffi::_NV_ENC_VUI_MATRIX_COEFFS_NV_ENC_VUI_MATRIX_COEFFS_BT709;

            let mut init_params = Box::new(ffi::NV_ENC_INITIALIZE_PARAMS {
                version: VER_INIT_PARAMS,
                encodeGUID: NV_ENC_CODEC_H264_GUID,
                presetGUID: preset_guid,
                encodeWidth: cfg.width,
                encodeHeight: cfg.height,
                darWidth: cfg.width,
                darHeight: cfg.height,
                frameRateNum: cfg.fps.max(1),
                frameRateDen: 1,
                // Async completion event lets `WaitForSingleObject` sleep instead of
                // busy-spinning inside `nvEncLockBitstream` while the GPU finishes the frame.
                enableEncodeAsync: 1,
                enablePTD: 1,
                encodeConfig: &mut *encode_cfg,
                maxEncodeWidth: cfg.width,
                maxEncodeHeight: cfg.height,
                tuningInfo: tuning_info,
                ..Default::default()
            });

            // SAFETY: `init_params.encodeConfig` points to live boxed `encode_cfg`.
            let st = unsafe { init_fn(encoder, &mut *init_params) };
            match check_nvenc(&lib, encoder, "nvEncInitializeEncoder", st) {
                Ok(()) => {
                    initialized = Some((tuning_label, init_params, encode_cfg));
                    break;
                }
                Err(e) => {
                    log::debug!("NVENC init with tuning {tuning_label} failed: {e}");
                    last_err = e;
                }
            }
        }

        let Some((tuning_label, init_params, encode_cfg)) = initialized else {
            return Err((last_err, lib, encoder, enc_device));
        };

        let reg_fn = match lib.fns.nvEncRegisterResource {
            Some(f) => f,
            None => {
                return Err((
                    "nvEncRegisterResource missing".into(),
                    lib,
                    encoder,
                    enc_device,
                ))
            }
        };
        let register_tex = |tex: &ID3D11Texture2D| -> Result<ffi::NV_ENC_REGISTERED_PTR, String> {
            let mut reg = ffi::NV_ENC_REGISTER_RESOURCE {
                version: VER_REGISTER_RESOURCE,
                resourceType: ffi::_NV_ENC_INPUT_RESOURCE_TYPE_NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX,
                width: cfg.width,
                height: cfg.height,
                pitch: 0,
                subResourceIndex: 0,
                resourceToRegister: tex.as_raw(),
                bufferFormat: ffi::_NV_ENC_BUFFER_FORMAT_NV_ENC_BUFFER_FORMAT_ARGB,
                bufferUsage: ffi::_NV_ENC_BUFFER_USAGE_NV_ENC_INPUT_IMAGE,
                ..Default::default()
            };
            // SAFETY: `tex` belongs to `enc_device`, the same `ID3D11Device` that opened `encoder`.
            let st = unsafe { reg_fn(encoder, &mut reg) };
            check_nvenc(&lib, encoder, "nvEncRegisterResource", st)?;
            Ok(reg.registeredResource)
        };
        let unregister_all = |binding: &InputBinding| {
            if let Some(unreg) = lib.fns.nvEncUnregisterResource {
                match binding {
                    InputBinding::Direct([r0, r1]) => unsafe {
                        if !r0.is_null() {
                            let _ = unreg(encoder, *r0);
                        }
                        if !r1.is_null() {
                            let _ = unreg(encoder, *r1);
                        }
                    },
                    InputBinding::Copy { registered, .. } => unsafe {
                        if !registered.is_null() {
                            let _ = unreg(encoder, *registered);
                        }
                    },
                }
            }
        };

        // Prefer direct registration of both 2-slot shared ring textures (zero per-frame
        // `CopyResource` / `Flush` on the NVENC device). Fall back cleanly to a local copy
        // texture if multi-stripe cropping is active or the driver declines direct register.
        let mut input: Option<InputBinding> = None;
        if cfg.width == surface.width && cfg.height == surface.height {
            match register_tex(&shared_frames[0]) {
                Ok(r0) => match register_tex(&shared_frames[1]) {
                    Ok(r1) => input = Some(InputBinding::Direct([r0, r1])),
                    Err(e) => {
                        log::debug!(
                            "NVENC direct shared-ring reg[1] declined ({e}); using copy path"
                        );
                        if let Some(unreg) = lib.fns.nvEncUnregisterResource {
                            // SAFETY: `r0` was registered on `encoder` above.
                            unsafe {
                                let _ = unreg(encoder, r0);
                            }
                        }
                    }
                },
                Err(e) => {
                    log::debug!("NVENC direct shared-ring reg[0] declined ({e}); using copy path");
                }
            }
        }
        let input = match input {
            Some(b) => b,
            None => {
                let tdesc = D3D11_TEXTURE2D_DESC {
                    Width: cfg.width,
                    Height: cfg.height,
                    MipLevels: 1,
                    ArraySize: 1,
                    Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                    SampleDesc: DXGI_SAMPLE_DESC {
                        Count: 1,
                        Quality: 0,
                    },
                    Usage: D3D11_USAGE_DEFAULT,
                    BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32,
                    CPUAccessFlags: 0,
                    MiscFlags: 0,
                };
                let mut tex: Option<ID3D11Texture2D> = None;
                // SAFETY: `enc_device` is our isolated NVENC D3D11 device; `tdesc` is valid.
                if let Err(e) = unsafe { enc_device.CreateTexture2D(&tdesc, None, Some(&mut tex)) }
                {
                    return Err((
                        format!("CreateTexture2D (NVENC input): {e}"),
                        lib,
                        encoder,
                        enc_device,
                    ));
                }
                let Some(tex) = tex else {
                    return Err((
                        "CreateTexture2D returned null texture".into(),
                        lib,
                        encoder,
                        enc_device,
                    ));
                };
                let registered = match register_tex(&tex) {
                    Ok(r) => r,
                    Err(e) => return Err((e, lib, encoder, enc_device)),
                };
                InputBinding::Copy { tex, registered }
            }
        };

        let mut bs = ffi::NV_ENC_CREATE_BITSTREAM_BUFFER {
            version: VER_CREATE_BITSTREAM,
            ..Default::default()
        };
        let bs_fn = match lib.fns.nvEncCreateBitstreamBuffer {
            Some(f) => f,
            None => {
                unregister_all(&input);
                return Err((
                    "nvEncCreateBitstreamBuffer missing".into(),
                    lib,
                    encoder,
                    enc_device,
                ));
            }
        };
        // SAFETY: `encoder` is initialized and `bs.version` is set.
        let st = unsafe { bs_fn(encoder, &mut bs) };
        if let Err(e) = check_nvenc(&lib, encoder, "nvEncCreateBitstreamBuffer", st) {
            unregister_all(&input);
            return Err((e, lib, encoder, enc_device));
        }

        // SAFETY: Auto-reset, initially non-signaled anonymous Win32 event for async NVENC waits.
        let completion_event = unsafe { CreateEventA(ptr::null_mut(), 0, 0, ptr::null()) };
        if completion_event.is_null() {
            if let Some(destroy_bs) = lib.fns.nvEncDestroyBitstreamBuffer {
                // SAFETY: `bs.bitstreamBuffer` was created above.
                unsafe {
                    let _ = destroy_bs(encoder, bs.bitstreamBuffer);
                }
            }
            unregister_all(&input);
            return Err(("CreateEventA failed".into(), lib, encoder, enc_device));
        }
        let mut ev_params = ffi::NV_ENC_EVENT_PARAMS {
            version: VER_EVENT_PARAMS,
            completionEvent: completion_event,
            ..Default::default()
        };
        let reg_ev_res = match lib.fns.nvEncRegisterAsyncEvent {
            Some(f) => {
                // SAFETY: `encoder` is initialized with `enableEncodeAsync = 1` and `completion_event` is valid.
                let st = unsafe { f(encoder, &mut ev_params) };
                check_nvenc(&lib, encoder, "nvEncRegisterAsyncEvent", st)
            }
            None => Err("nvEncRegisterAsyncEvent missing".into()),
        };
        if let Err(e) = reg_ev_res {
            // SAFETY: `completion_event` was created above and failed registration.
            unsafe {
                CloseHandle(completion_event);
            }
            if let Some(destroy_bs) = lib.fns.nvEncDestroyBitstreamBuffer {
                // SAFETY: `bs.bitstreamBuffer` was created above.
                unsafe {
                    let _ = destroy_bs(encoder, bs.bitstreamBuffer);
                }
            }
            unregister_all(&input);
            return Err((e, lib, encoder, enc_device));
        }

        let mode_label = match input {
            InputBinding::Direct(_) => "2slot-direct",
            InputBinding::Copy { .. } => "2slot-copy",
        };
        log::info!(
            "NVENC ready: {}x{} @ {} fps, H.264 High, preset {}, tuning {}, async-event, isolated-d3d11, {} (driver NVENC {:?})",
            cfg.width,
            cfg.height,
            cfg.fps,
            preset_label,
            tuning_label,
            mode_label,
            lib.max_version
        );

        Ok(NvencEncoder {
            encoder,
            input,
            bitstream: bs.bitstreamBuffer,
            completion_event,
            init_params,
            encode_cfg,
            shared_frames,
            shared_mutexes,
            enc_ctx,
            enc_device,
            _owner_surface: surface,
            pts: 0,
            fps: cfg.fps.max(1),
            width: cfg.width,
            height: cfg.height,
            applied_cq: cq,
            applied_cq_lsb: cq_lsb,
            applied_max_bps: max_bps,
            applied_vbv_bits: vbv_bits,
            preset_label,
            tuning_label,
            lib,
        })
    }

    pub fn set_rate(&mut self, crf: f32, max_kbps: u32) {
        self.set_rate_buf(crf, max_kbps, vbv_buffer_kbit(max_kbps, self.fps));
    }

    pub fn set_rate_buf(&mut self, crf: f32, max_kbps: u32, buf_kbit: u32) {
        let (cq, cq_lsb) = crf_to_cq(crf);
        let (max_bps, vbv_bits) = rate_params_bits(max_kbps, buf_kbit, self.fps);
        if cq == self.applied_cq
            && cq_lsb == self.applied_cq_lsb
            && max_bps == self.applied_max_bps
            && vbv_bits == self.applied_vbv_bits
        {
            return;
        }
        let Some(reconfig_fn) = self.lib.fns.nvEncReconfigureEncoder else {
            return;
        };
        let rc = &mut self.encode_cfg.rcParams;
        rc.targetQuality = cq;
        rc.targetQualityLSB = cq_lsb;
        rc.maxBitRate = max_bps;
        rc.vbvBufferSize = vbv_bits;
        rc.vbvInitialDelay = vbv_bits;
        self.init_params.encodeConfig = &mut *self.encode_cfg;

        let mut params = ffi::NV_ENC_RECONFIGURE_PARAMS {
            version: VER_RECONFIG_PARAMS,
            reInitEncodeParams: *self.init_params,
            ..Default::default()
        };
        // SAFETY: `self.encoder` is initialized and `reInitEncodeParams.encodeConfig` points to
        // live `self.encode_cfg`.
        let st = unsafe { reconfig_fn(self.encoder, &mut params) };
        if let Err(e) = check_nvenc(&self.lib, self.encoder, "nvEncReconfigureEncoder", st) {
            log::debug!("{e}");
            return;
        }
        self.applied_cq = cq;
        self.applied_cq_lsb = cq_lsb;
        self.applied_max_bps = max_bps;
        self.applied_vbv_bits = vbv_bits;
    }

    /// Encodes stripe rows `[stripe_y .. stripe_y + height)` directly from the latest GPU ring
    /// slot and appends Annex-B H.264 NAL units to `out`.
    pub fn encode_gpu(
        &mut self,
        stripe_y: u32,
        ts_ms: i64,
        force_idr: bool,
        out: &mut Vec<u8>,
    ) -> Result<Encoded, String> {
        let map_fn = self
            .lib
            .fns
            .nvEncMapInputResource
            .ok_or("nvEncMapInputResource missing")?;
        let unmap_fn = self
            .lib
            .fns
            .nvEncUnmapInputResource
            .ok_or("nvEncUnmapInputResource missing")?;
        let encode_fn = self
            .lib
            .fns
            .nvEncEncodePicture
            .ok_or("nvEncEncodePicture missing")?;
        let lock_fn = self
            .lib
            .fns
            .nvEncLockBitstream
            .ok_or("nvEncLockBitstream missing")?;
        let unlock_fn = self
            .lib
            .fns
            .nvEncUnlockBitstream
            .ok_or("nvEncUnlockBitstream missing")?;

        struct EncodingSlotGuard<'a>(&'a std::sync::atomic::AtomicUsize);
        impl Drop for EncodingSlotGuard<'_> {
            fn drop(&mut self) {
                self.0.store(usize::MAX, Ordering::Release);
            }
        }
        struct KeyedMutexGuard<'a>(&'a IDXGIKeyedMutex);
        impl Drop for KeyedMutexGuard<'_> {
            fn drop(&mut self) {
                // SAFETY: Matches a successful `AcquireSync(0, ...)` on `self.0`.
                unsafe {
                    let _ = self.0.ReleaseSync(0);
                }
            }
        }

        // 1. Acquire the newest ring slot and prevent capture from overwriting it while NVENC
        //    reads it. Drop order guarantees: Unmap -> ReleaseSync -> encoding_slot cleared.
        let slot = self._owner_surface.latest_slot.load(Ordering::Acquire);
        self._owner_surface
            .encoding_slot
            .store(slot, Ordering::Release);
        let _slot_guard = EncodingSlotGuard(&self._owner_surface.encoding_slot);

        let (_direct_mutex, registered_ptr) = match &self.input {
            InputBinding::Direct(regs) => {
                // SAFETY: `self.shared_mutexes[slot]` guards cross-device access to `shared_frames[slot]`.
                unsafe {
                    self.shared_mutexes[slot]
                        .AcquireSync(0, 1000)
                        .map_err(|e| format!("AcquireSync (NVENC direct): {e}"))?;
                }
                (
                    Some(KeyedMutexGuard(&self.shared_mutexes[slot])),
                    regs[slot],
                )
            }
            InputBinding::Copy { tex, registered } => {
                // SAFETY: `self.shared_mutexes[slot]` guards cross-device access to `shared_frames[slot]`.
                unsafe {
                    self.shared_mutexes[slot]
                        .AcquireSync(0, 1000)
                        .map_err(|e| format!("AcquireSync (NVENC copy): {e}"))?;
                }
                let _copy_guard = KeyedMutexGuard(&self.shared_mutexes[slot]);
                // SAFETY: Both textures live on `self.enc_device` (same format `B8G8R8A8_UNORM`).
                unsafe {
                    if stripe_y == 0
                        && self.width == self._owner_surface.width
                        && self.height == self._owner_surface.height
                    {
                        self.enc_ctx.CopyResource(tex, &self.shared_frames[slot]);
                    } else {
                        let src_box = D3D11_BOX {
                            left: 0,
                            top: stripe_y,
                            front: 0,
                            right: self.width,
                            bottom: stripe_y + self.height,
                            back: 1,
                        };
                        self.enc_ctx.CopySubresourceRegion(
                            tex,
                            0,
                            0,
                            0,
                            0,
                            &self.shared_frames[slot],
                            0,
                            Some(&src_box),
                        );
                    }
                    self.enc_ctx.Flush();
                }
                (None, *registered)
            }
        };

        // 2. Map the registered D3D11 resource for NVENC.
        let mut map = ffi::NV_ENC_MAP_INPUT_RESOURCE {
            version: VER_MAP_INPUT_RESOURCE,
            registeredResource: registered_ptr,
            ..Default::default()
        };
        // SAFETY: `registered_ptr` is a valid registered D3D11 texture for `self.encoder`.
        let st = unsafe { map_fn(self.encoder, &mut map) };
        check_nvenc(&self.lib, self.encoder, "nvEncMapInputResource", st)?;
        let mapped = map.mappedResource;

        // RAII guard ensures `nvEncUnmapInputResource` runs even on early error return.
        struct UnmapGuard {
            encoder: *mut c_void,
            mapped: ffi::NV_ENC_INPUT_PTR,
            unmap_fn: unsafe extern "C" fn(*mut c_void, ffi::NV_ENC_INPUT_PTR) -> ffi::NVENCSTATUS,
        }
        impl Drop for UnmapGuard {
            fn drop(&mut self) {
                // SAFETY: `self.mapped` was returned by `nvEncMapInputResource` on `self.encoder`.
                unsafe {
                    let _ = (self.unmap_fn)(self.encoder, self.mapped);
                }
            }
        }
        let _unmap = UnmapGuard {
            encoder: self.encoder,
            mapped,
            unmap_fn,
        };

        // 3. Submit picture to NVENC hardware.
        self.pts = ts_ms.max(self.pts + 1);
        let flags = if force_idr {
            (ffi::_NV_ENC_PIC_FLAGS_NV_ENC_PIC_FLAG_FORCEIDR
                | ffi::_NV_ENC_PIC_FLAGS_NV_ENC_PIC_FLAG_OUTPUT_SPSPPS) as u32
        } else {
            0
        };
        let mut pic = ffi::NV_ENC_PIC_PARAMS {
            version: VER_PIC_PARAMS,
            inputWidth: self.width,
            inputHeight: self.height,
            inputPitch: self.width,
            encodePicFlags: flags,
            inputTimeStamp: self.pts as u64,
            inputBuffer: mapped,
            outputBitstream: self.bitstream,
            completionEvent: self.completion_event,
            bufferFmt: ffi::_NV_ENC_BUFFER_FORMAT_NV_ENC_BUFFER_FORMAT_ARGB,
            pictureStruct: ffi::_NV_ENC_PIC_STRUCT_NV_ENC_PIC_STRUCT_FRAME,
            ..Default::default()
        };
        // SAFETY: `mapped`, `self.bitstream`, and `self.completion_event` belong to `self.encoder`.
        let st = unsafe { encode_fn(self.encoder, &mut pic) };
        check_nvenc(&self.lib, self.encoder, "nvEncEncodePicture", st)?;

        // 4. Sleep in the kernel until NVENC signals completion (avoids CPU spin-waiting).
        // SAFETY: `self.completion_event` is a registered Win32 event handle.
        let wait = unsafe { WaitForSingleObject(self.completion_event, 2000) };
        if wait != WAIT_OBJECT_0 {
            return Err(format!("WaitForSingleObject(NVENC) returned {wait:#x}"));
        }

        // 5. Lock the completed output bitstream, copy Annex-B bytes into `out`, and unlock.
        let mut lock = ffi::NV_ENC_LOCK_BITSTREAM {
            version: VER_LOCK_BITSTREAM,
            outputBitstream: self.bitstream,
            ..Default::default()
        };
        // SAFETY: `self.completion_event` signaled completion for `self.bitstream`.
        let st = unsafe { lock_fn(self.encoder, &mut lock) };
        check_nvenc(&self.lib, self.encoder, "nvEncLockBitstream", st)?;

        if lock.bitstreamSizeInBytes > 0 && !lock.bitstreamBufferPtr.is_null() {
            // SAFETY: NVENC guarantees `bitstreamBufferPtr` is valid for `bitstreamSizeInBytes`
            // bytes until `nvEncUnlockBitstream` is called.
            let bytes = unsafe {
                std::slice::from_raw_parts(
                    lock.bitstreamBufferPtr as *const u8,
                    lock.bitstreamSizeInBytes as usize,
                )
            };
            out.extend_from_slice(bytes);
        }

        // SAFETY: `self.bitstream` was locked by `nvEncLockBitstream` above.
        let ust = unsafe { unlock_fn(self.encoder, self.bitstream) };
        check_nvenc(&self.lib, self.encoder, "nvEncUnlockBitstream", ust)?;

        let keyframe = lock.pictureType == ffi::_NV_ENC_PIC_TYPE_NV_ENC_PIC_TYPE_IDR
            || lock.pictureType == ffi::_NV_ENC_PIC_TYPE_NV_ENC_PIC_TYPE_I;
        Ok(Encoded {
            keyframe,
            // Return `None` so x264's `MotionQuality` heuristic stays a no-op for NVENC.
            qp: None,
            crf_avg: lock.frameAvgQP as f32,
        })
    }
}

impl Drop for NvencEncoder {
    fn drop(&mut self) {
        if !self.encoder.is_null() {
            if !self.completion_event.is_null() {
                if let Some(f) = self.lib.fns.nvEncUnregisterAsyncEvent {
                    let mut ev = ffi::NV_ENC_EVENT_PARAMS {
                        version: VER_EVENT_PARAMS,
                        completionEvent: self.completion_event,
                        ..Default::default()
                    };
                    // SAFETY: `self.completion_event` was registered on `self.encoder`.
                    unsafe {
                        let _ = f(self.encoder, &mut ev);
                    }
                }
            }
            if !self.bitstream.is_null() {
                if let Some(f) = self.lib.fns.nvEncDestroyBitstreamBuffer {
                    // SAFETY: `self.bitstream` is owned by `self` and not currently locked.
                    unsafe {
                        let _ = f(self.encoder, self.bitstream);
                    }
                }
                self.bitstream = ptr::null_mut();
            }
            if let Some(f) = self.lib.fns.nvEncUnregisterResource {
                match &mut self.input {
                    InputBinding::Direct(regs) => {
                        for r in regs.iter_mut() {
                            if !r.is_null() {
                                // SAFETY: `*r` is owned by `self` and not currently mapped.
                                unsafe {
                                    let _ = f(self.encoder, *r);
                                }
                                *r = ptr::null_mut();
                            }
                        }
                    }
                    InputBinding::Copy { registered, .. } => {
                        if !registered.is_null() {
                            // SAFETY: `*registered` is owned by `self` and not currently mapped.
                            unsafe {
                                let _ = f(self.encoder, *registered);
                            }
                            *registered = ptr::null_mut();
                        }
                    }
                }
            }
            if let Some(f) = self.lib.fns.nvEncDestroyEncoder {
                // SAFETY: All buffers/resources created on `self.encoder` are released above,
                // and `self.enc_device` + `self.lib` remain alive until after `Drop::drop`.
                unsafe {
                    let _ = f(self.encoder);
                }
            }
            self.encoder = ptr::null_mut();
        }
        if !self.completion_event.is_null() {
            // SAFETY: `self.completion_event` was unregistered above and is owned by `self`.
            unsafe {
                CloseHandle(self.completion_event);
            }
            self.completion_event = ptr::null_mut();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preset_mapping_covers_x264_and_nvenc_names() {
        assert_eq!(map_preset("ultrafast").0, "p1");
        assert_eq!(map_preset("p2").0, "p2");
        assert_eq!(map_preset("P4").0, "p4");
        assert_eq!(map_preset("veryslow").0, "p7");
        assert_eq!(map_preset("unknown").0, "p1");
    }

    #[test]
    fn crf_to_cq_clamps_and_encodes_fraction() {
        assert_eq!(crf_to_cq(0.0), (1, 0));
        assert_eq!(crf_to_cq(24.0), (24, 0));
        assert_eq!(crf_to_cq(16.5), (16, 128));
        assert_eq!(crf_to_cq(80.0), (51, 0));
    }

    #[test]
    fn rate_params_bits_respects_burst_window_and_uncapped() {
        assert_eq!(rate_params_bits(0, 0, 60), (0, 0));
        let (max_bps, vbv_bits) = rate_params_bits(16_000, 333, 60);
        assert_eq!(max_bps, 16_000_000);
        assert_eq!(vbv_bits, 4_000_000);
    }

    #[test]
    fn struct_versions_match_nvenc_12_1_header() {
        assert_eq!(NVENCAPI_VERSION, 12 | (1 << 24));
        assert_eq!(
            VER_FUNCTION_LIST,
            NVENCAPI_VERSION | (2 << 16) | (0x7 << 28)
        );
        assert_eq!(
            VER_CONFIG,
            NVENCAPI_VERSION | (8 << 16) | (0x7 << 28) | (1u32 << 31)
        );
        assert_eq!(
            VER_INIT_PARAMS,
            NVENCAPI_VERSION | (6 << 16) | (0x7 << 28) | (1u32 << 31)
        );
        assert_eq!(
            VER_PIC_PARAMS,
            NVENCAPI_VERSION | (6 << 16) | (0x7 << 28) | (1u32 << 31)
        );
    }
}
