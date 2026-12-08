//! The ScreenCast stream's PipeWire consumer, on a thread of its own: connects with the
//! fd from OpenPipeWireRemote, negotiates BGRx/BGRA in shared memory, and feeds the
//! frame queue (capture.rs) and the cursor shape (desktop::publish_cursor).
//!
//! Notes from KWin (6.8), which this was written against:
//! - Offering formats without a modifier gets shared memory (MemFd) buffers; offering
//!   modifiers leads to DMA-BUF, which would need mapping or a GPU copy.
//! - Every buffer carries SPA_META_VideoDamage (the first one the whole frame).
//! - With cursor mode METADATA, a pointer move without other changes comes as a buffer
//!   with SPA_META_Cursor and its data chunk flagged CORRUPTED: no pixels to copy.
//! - The stream runs at up to the monitor's refresh rate unless the format caps it:
//!   VideoMaxFramerate is set to --framerate.
//!
//! `spawn` returns the stream's control channel (`super::Control`, one channel so the
//! requests apply in order):
//! - Pause and resume (pw_stream_set_active): paused while nothing needs frames, resumed
//!   on demand; capture.rs decides. The first frame copied after a resume is marked
//!   `resumed`, since its damage doesn't cover what changed while it was paused.
//! - A size (--enable-resize's virtual output, screen.rs): the format is offered again
//!   with only that size, the stream renegotiates (at once, or on resume if paused) and
//!   frames of the new size follow (`param_changed` logs the new format).
//!
//! pipewire-rs can't read the damage array or the cursor bitmap (`find_meta` returns
//! the fixed-size part only), so buffers are read through pipewire-sys.

use super::capture::{Frame, FrameQueue, Rect};
use super::{Control, StreamStatus};
use crate::hub::Hub;
use pipewire as pw;
use pw::spa;
use pw::spa::pod::{ChoiceValue, Object, Pod, Property, PropertyFlags, Value};
use pw::spa::sys as spa_sys;
use pw::spa::utils::{Choice, ChoiceEnum, ChoiceFlags, Fraction, Id, Rectangle};
use std::cell::Cell;
use std::os::fd::OwnedFd;
use std::rc::Rc;
use std::sync::Arc;

pub fn spawn(
    fd: OwnedFd,
    node_id: u32,
    cfg: &super::Config,
    frames: Arc<FrameQueue>,
    hub: Arc<Hub>,
    status: Arc<StreamStatus>,
) -> Result<pw::channel::Sender<Control>, String> {
    let fps = cfg.fps.max(1);
    let cursor = !cfg.embed_cursor;
    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
    let (active_tx, active_rx) = pw::channel::channel::<Control>();
    std::thread::Builder::new()
        .name("pipewire".into())
        .spawn(move || {
            let q = frames.clone();
            if let Err(e) = run(
                fd, node_id, fps, cursor, frames, hub, status, active_rx, &ready_tx,
            ) {
                let _ = ready_tx.send(Err(e.clone()));
                q.end(format!("portal: PipeWire: {e}"));
            }
        })
        .map_err(|e| e.to_string())?;
    match ready_rx.recv() {
        Ok(r) => r.map(|()| active_tx),
        Err(_) => Err("portal: the PipeWire thread ended".into()),
    }
}

/// Size, hotspot and RGBA pixels of a cursor.
type CursorShape = (u32, u32, (u32, u32), Vec<u8>);

struct State {
    frames: Arc<FrameQueue>,
    hub: Arc<Hub>,
    status: Arc<StreamStatus>,
    info: spa::param::video::VideoInfoRaw,
    have_format: bool,
    cursor: bool,
    cursor_serial: u32,
    /// The last cursor shape sent (size, hotspot, pixels), so a repeat isn't resent.
    last_cursor: Option<CursorShape>,
    streaming: bool,
    /// The stream was resumed and no frame has been copied since.
    resumed: Rc<Cell<bool>>,
    /// A picture was dropped since the last one pushed.
    lost: bool,
}

fn serialize(obj: Object) -> Vec<u8> {
    pw::spa::pod::serialize::PodSerializer::serialize(
        std::io::Cursor::new(Vec::new()),
        &Value::Object(obj),
    )
    .expect("pod serialize")
    .0
    .into_inner()
}

fn prop(key: u32, value: Value) -> Property {
    Property {
        key,
        flags: PropertyFlags::empty(),
        value,
    }
}

/// What we accept: BGRx or BGRA (what convert.rs reads), any size (or exactly `size`),
/// at most `fps`. No VideoModifier, so the compositor picks shared memory.
fn format_pod(fps: u32, size: Option<(u32, u32)>) -> Vec<u8> {
    use spa::param::format::{FormatProperties, MediaSubtype, MediaType};
    use spa::param::video::VideoFormat;
    let fmts = vec![
        Id(VideoFormat::BGRx.as_raw()),
        Id(VideoFormat::BGRA.as_raw()),
    ];
    serialize(Object {
        type_: spa_sys::SPA_TYPE_OBJECT_Format,
        id: spa_sys::SPA_PARAM_EnumFormat,
        properties: vec![
            prop(
                FormatProperties::MediaType.as_raw(),
                Value::Id(Id(MediaType::Video.as_raw())),
            ),
            prop(
                FormatProperties::MediaSubtype.as_raw(),
                Value::Id(Id(MediaSubtype::Raw.as_raw())),
            ),
            prop(
                FormatProperties::VideoFormat.as_raw(),
                Value::Choice(ChoiceValue::Id(Choice(
                    ChoiceFlags::empty(),
                    ChoiceEnum::Enum {
                        default: fmts[0],
                        alternatives: fmts,
                    },
                ))),
            ),
            prop(
                FormatProperties::VideoSize.as_raw(),
                if let Some((width, height)) = size {
                    Value::Rectangle(Rectangle { width, height })
                } else {
                    Value::Choice(ChoiceValue::Rectangle(Choice(
                        ChoiceFlags::empty(),
                        ChoiceEnum::Range {
                            default: Rectangle {
                                width: 1920,
                                height: 1080,
                            },
                            min: Rectangle {
                                width: 1,
                                height: 1,
                            },
                            max: Rectangle {
                                width: 16384,
                                height: 16384,
                            },
                        },
                    )))
                },
            ),
            prop(
                FormatProperties::VideoFramerate.as_raw(),
                Value::Choice(ChoiceValue::Fraction(Choice(
                    ChoiceFlags::empty(),
                    ChoiceEnum::Range {
                        default: Fraction { num: 0, denom: 1 },
                        min: Fraction { num: 0, denom: 1 },
                        max: Fraction { num: fps, denom: 1 },
                    },
                ))),
            ),
            prop(
                FormatProperties::VideoMaxFramerate.as_raw(),
                Value::Choice(ChoiceValue::Fraction(Choice(
                    ChoiceFlags::empty(),
                    ChoiceEnum::Range {
                        default: Fraction { num: fps, denom: 1 },
                        min: Fraction { num: 1, denom: 1 },
                        max: Fraction { num: fps, denom: 1 },
                    },
                ))),
            ),
        ],
    })
}

fn meta_pod(meta_type: u32, default: i32, min: i32, max: i32) -> Vec<u8> {
    serialize(Object {
        type_: spa_sys::SPA_TYPE_OBJECT_ParamMeta,
        id: spa_sys::SPA_PARAM_Meta,
        properties: vec![
            prop(spa_sys::SPA_PARAM_META_type, Value::Id(Id(meta_type))),
            prop(
                spa_sys::SPA_PARAM_META_size,
                if min == max {
                    Value::Int(default)
                } else {
                    Value::Choice(ChoiceValue::Int(Choice(
                        ChoiceFlags::empty(),
                        ChoiceEnum::Range { default, min, max },
                    )))
                },
            ),
        ],
    })
}

fn buffers_pod() -> Vec<u8> {
    let mask = (1i32 << spa_sys::SPA_DATA_MemFd) | (1i32 << spa_sys::SPA_DATA_MemPtr);
    serialize(Object {
        type_: spa_sys::SPA_TYPE_OBJECT_ParamBuffers,
        id: spa_sys::SPA_PARAM_Buffers,
        properties: vec![
            prop(
                spa_sys::SPA_PARAM_BUFFERS_buffers,
                Value::Choice(ChoiceValue::Int(Choice(
                    ChoiceFlags::empty(),
                    ChoiceEnum::Range {
                        default: 8,
                        min: 2,
                        max: 16,
                    },
                ))),
            ),
            prop(
                spa_sys::SPA_PARAM_BUFFERS_dataType,
                Value::Choice(ChoiceValue::Int(Choice(
                    ChoiceFlags::empty(),
                    ChoiceEnum::Flags {
                        default: mask,
                        flags: vec![mask],
                    },
                ))),
            ),
        ],
    })
}

#[allow(clippy::too_many_arguments)]
fn run(
    fd: OwnedFd,
    node_id: u32,
    fps: u32,
    cursor: bool,
    frames: Arc<FrameQueue>,
    hub: Arc<Hub>,
    status: Arc<StreamStatus>,
    active: pw::channel::Receiver<Control>,
    ready: &std::sync::mpsc::Sender<Result<(), String>>,
) -> Result<(), String> {
    pw::init();
    let mainloop = pw::main_loop::MainLoopRc::new(None).map_err(|e| format!("main loop: {e}"))?;
    let context =
        pw::context::ContextRc::new(&mainloop, None).map_err(|e| format!("context: {e}"))?;
    let core = context
        .connect_fd_rc(fd, None)
        .map_err(|e| format!("connect: {e}"))?;
    let _core_listener = core
        .add_listener_local()
        .error({
            let frames = frames.clone();
            move |id, _seq, res, msg| {
                // id 0 is the core itself: the connection is gone.
                log::error!("portal: PipeWire error on object {id}: {msg} ({res})");
                if id == 0 {
                    frames.end(format!("portal: PipeWire connection failed: {msg}"));
                }
            }
        })
        .register();

    let stream = pw::stream::StreamRc::new(
        core.clone(),
        "voxl",
        pw::properties::properties! {
            *pw::keys::MEDIA_TYPE => "Video",
            *pw::keys::MEDIA_CATEGORY => "Capture",
            *pw::keys::MEDIA_ROLE => "Screen",
        },
    )
    .map_err(|e| format!("stream: {e}"))?;

    let resumed = Rc::new(Cell::new(false));
    let state = State {
        resumed: resumed.clone(),
        frames: frames.clone(),
        hub,
        status: status.clone(),
        info: Default::default(),
        have_format: false,
        cursor,
        cursor_serial: 0,
        last_cursor: None,
        streaming: false,
        lost: false,
    };
    let _listener = stream
        .add_local_listener_with_user_data(state)
        .state_changed(|_, st, old, new| {
            log::debug!("portal: stream {old:?} -> {new:?}");
            match new {
                pw::stream::StreamState::Error(e) => {
                    log::error!("portal: the screen cast stream failed: {e}");
                    st.frames
                        .end(format!("portal: the screen cast stream failed: {e}"));
                }
                pw::stream::StreamState::Unconnected if st.streaming => {
                    log::error!("portal: the screen cast stream was disconnected");
                    st.frames
                        .end("portal: the screen cast stream was disconnected".into());
                }
                pw::stream::StreamState::Streaming => st.streaming = true,
                _ => {}
            }
        })
        .param_changed(|stream, st, id, param| {
            let Some(param) = param else { return };
            if id != spa::param::ParamType::Format.as_raw() {
                return;
            }
            if st.info.parse(param).is_err() {
                log::warn!("portal: can't parse the stream format");
                return;
            }
            st.have_format = true;
            let i = st.info;
            st.status.negotiated(i.size().width, i.size().height);
            log::info!(
                "portal: stream format {:?} {}x{}, at most {:.1} fps",
                i.format(),
                i.size().width,
                i.size().height,
                i.max_framerate().num as f64 / i.max_framerate().denom.max(1) as f64
            );
            let header = std::mem::size_of::<spa_sys::spa_meta_header>() as i32;
            let pods = [
                buffers_pod(),
                meta_pod(spa_sys::SPA_META_Header, header, header, header),
                meta_pod(
                    spa_sys::SPA_META_VideoDamage,
                    DAMAGE_MAX as i32,
                    REGION as i32,
                    DAMAGE_MAX as i32,
                ),
                meta_pod(
                    spa_sys::SPA_META_Cursor,
                    (CURSOR_HEADER + 64 * 64 * 4) as i32,
                    CURSOR_HEADER as i32,
                    CURSOR_MAX as i32,
                ),
            ];
            let mut params: Vec<&Pod> = pods.iter().filter_map(|p| Pod::from_bytes(p)).collect();
            if let Err(e) = stream.update_params(&mut params) {
                log::warn!("portal: stream buffer parameters: {e}");
            }
        })
        // On the loop's thread, with the stream's buffers as PipeWire hands them out.
        .process(|stream, st| unsafe { process(stream, st) })
        .register()
        .map_err(|e| format!("listener: {e}"))?;

    let fmt = format_pod(fps, None);
    let mut params = [Pod::from_bytes(&fmt).ok_or("format pod")?];
    stream
        .connect(
            spa::utils::Direction::Input,
            Some(node_id),
            pw::stream::StreamFlags::AUTOCONNECT | pw::stream::StreamFlags::MAP_BUFFERS,
            &mut params,
        )
        .map_err(|e| format!("stream connect: {e}"))?;
    let _switch = active.attach(mainloop.loop_(), {
        let stream = stream.clone();
        move |ctl| {
            let on = match ctl {
                Control::Active(on) => on,
                Control::Size(w, h) => {
                    log::info!("portal: asking the compositor for {w}x{h} frames");
                    let fmt = format_pod(fps, Some((w, h)));
                    let Some(pod) = Pod::from_bytes(&fmt) else {
                        return;
                    };
                    // On failure the old format stays; screen.rs asks again on the next
                    // resize, as the negotiated size (`StreamStatus`) didn't change.
                    if let Err(e) = stream.update_params(&mut [pod]) {
                        log::warn!("portal: can't renegotiate the stream size: {e}");
                    }
                    return;
                }
            };
            if let Err(e) = stream.set_active(on) {
                log::warn!(
                    "portal: can't {} the stream: {e}",
                    if on { "resume" } else { "pause" }
                );
                status.active_failed(on);
                return;
            }
            if on {
                resumed.set(true);
            }
        }
    });
    let _ = ready.send(Ok(()));
    mainloop.run();
    Ok(())
}

/// Metadata sizes asked for in `param_changed`; a block claiming more is not read.
const REGION: usize = std::mem::size_of::<spa_sys::spa_meta_region>();
const DAMAGE_MAX: usize = REGION * 16;
const CURSOR_HEADER: usize = std::mem::size_of::<spa_sys::spa_meta_cursor>()
    + std::mem::size_of::<spa_sys::spa_meta_bitmap>();
const CURSOR_MAX: usize = CURSOR_HEADER + 256 * 256 * 4;
/// Largest cursor bitmap published to clients.
const CURSOR_SIDE_MAX: u32 = 1024;

/// What one buffer carried.
#[derive(Default)]
struct Meta {
    /// None: the buffer has no damage metadata (everything changed).
    damage: Option<Vec<Rect>>,
    /// The chunk holds a complete picture (not a cursor-only update).
    pixels: bool,
}

/// Takes every buffer waiting, copies the newest picture, merges the damage of all of
/// them, and gives the buffers back. The helpers below read buffers dequeued here, which
/// stay valid until they are queued again.
unsafe fn process(stream: &pw::stream::Stream, st: &mut State) {
    let raw = stream.as_raw_ptr();
    let mut taken = Vec::new();
    loop {
        let b = pw::sys::pw_stream_dequeue_buffer(raw);
        if b.is_null() {
            break;
        }
        taken.push(b);
    }
    let mut damage: Option<Vec<Rect>> = Some(Vec::new());
    let mut newest = None;
    for &b in &taken {
        let m = read_buffer(st, b);
        if m.pixels {
            damage = match (damage, m.damage) {
                (Some(mut a), Some(d)) => {
                    a.extend(d);
                    Some(a)
                }
                _ => None,
            };
            newest = Some(b);
        }
    }
    if let Some(b) = newest {
        if !copy_frame(st, b, damage) {
            // The picture was dropped, and with it the damage of every buffer merged into
            // it: the next frame must count as changing everywhere.
            st.lost = true;
        }
    }
    for b in taken {
        pw::sys::pw_stream_queue_buffer(raw, b);
    }
}

/// A metadata block's bytes; None if the buffer has none, or one bigger than was asked
/// for (`max`).
unsafe fn meta_bytes<'a>(sb: *mut spa_sys::spa_buffer, kind: u32, max: usize) -> Option<&'a [u8]> {
    let m = spa_sys::spa_buffer_find_meta(sb, kind);
    if m.is_null() || (*m).data.is_null() {
        return None;
    }
    let size = (*m).size as usize;
    if size > max {
        log::debug!("portal: metadata {kind} of {size} bytes (asked for at most {max}); ignored");
        return None;
    }
    Some(std::slice::from_raw_parts((*m).data as *const u8, size))
}

/// The buffer's first data plane and its chunk, if it has them.
unsafe fn plane<'a>(
    sb: *mut spa_sys::spa_buffer,
) -> Option<(&'a spa_sys::spa_data, &'a spa_sys::spa_chunk)> {
    if sb.is_null() || (*sb).n_datas == 0 || (*sb).datas.is_null() {
        return None;
    }
    let d = &*(*sb).datas;
    if d.chunk.is_null() {
        return None;
    }
    Some((d, &*d.chunk))
}

/// Reads a buffer's metadata, publishing a new cursor shape.
unsafe fn read_buffer(st: &mut State, pwb: *mut pw::sys::pw_buffer) -> Meta {
    let sb = (*pwb).buffer;
    let Some((_, chunk)) = plane(sb) else {
        return Meta::default();
    };
    if st.cursor {
        if let Some(c) = meta_bytes(sb, spa_sys::SPA_META_Cursor, CURSOR_MAX).and_then(parse_cursor)
        {
            publish_cursor(st, c);
        }
    }
    let h = spa_sys::spa_buffer_find_meta_data(
        sb,
        spa_sys::SPA_META_Header,
        std::mem::size_of::<spa_sys::spa_meta_header>(),
    ) as *const spa_sys::spa_meta_header;
    if !h.is_null() && (*h).flags & spa_sys::SPA_META_HEADER_FLAG_CORRUPTED != 0 {
        return Meta::default();
    }
    if chunk.size == 0 || chunk.flags & spa_sys::SPA_CHUNK_FLAG_CORRUPTED as i32 != 0 {
        // A cursor-only update (metadata cursor mode): no new pixels.
        return Meta::default();
    }
    let damage = meta_bytes(sb, spa_sys::SPA_META_VideoDamage, DAMAGE_MAX).map(parse_damage);
    Meta {
        damage,
        pixels: true,
    }
}

/// A `T` read from `block` at `off`, if it lies wholly inside it.
fn read_at<T: Copy>(block: &[u8], off: usize) -> Option<T> {
    let end = off.checked_add(std::mem::size_of::<T>())?;
    let bytes = block.get(off..end)?;
    // In bounds (just checked); the block has no alignment guarantee.
    Some(unsafe { std::ptr::read_unaligned(bytes.as_ptr().cast::<T>()) })
}

/// SPA_META_VideoDamage: an array of regions, ending at the first empty one or the end
/// of the block.
fn parse_damage(block: &[u8]) -> Vec<Rect> {
    (0..block.len() / REGION)
        .map_while(|k| read_at::<spa_sys::spa_meta_region>(block, k * REGION))
        .take_while(|r| r.region.size.width != 0 && r.region.size.height != 0)
        .map(|r| Rect {
            x: r.region.position.x,
            y: r.region.position.y,
            w: r.region.size.width,
            h: r.region.size.height,
        })
        .collect()
}

/// Where a frame's pixels are in a buffer's memory: `(offset, stride, bytes to copy)`,
/// the bytes being at least every row of `h` rows of `w` BGRx pixels. Err if the chunk
/// doesn't hold a whole frame (its valid bytes, `size` from `offset`, are what count,
/// not the size of the memory).
fn frame_layout(
    w: u32,
    h: u32,
    maxsize: u32,
    offset: u32,
    size: u32,
    stride: i32,
) -> Result<(usize, usize, usize), String> {
    if w == 0 || h == 0 || maxsize == 0 {
        return Err(format!("empty frame or buffer ({w}x{h}, {maxsize} bytes)"));
    }
    let row = (w as usize).checked_mul(4).ok_or("frame too wide")?;
    let stride = match stride {
        0 => row,
        s if s > 0 && s as usize >= row => s as usize,
        s => return Err(format!("stride {s} for rows of {row} bytes")),
    };
    let need = stride
        .checked_mul(h as usize - 1)
        .and_then(|n| n.checked_add(row))
        .ok_or("frame too big")?;
    let len = stride.checked_mul(h as usize).ok_or("frame too big")?;
    // As spa_chunk says: the offset is taken modulo the memory's size, and the valid
    // size clamped to what is left of it.
    let offset = (offset % maxsize) as usize;
    let valid = (size as usize).min(maxsize as usize - offset);
    if valid < need {
        return Err(format!(
            "short buffer ({valid} bytes for {w}x{h}, stride {stride})"
        ));
    }
    Ok((offset, stride, valid.min(len)))
}

/// Copies the picture out; false if it was dropped.
unsafe fn copy_frame(
    st: &mut State,
    pwb: *mut pw::sys::pw_buffer,
    damage: Option<Vec<Rect>>,
) -> bool {
    if !st.have_format {
        return false;
    }
    let Some((d, chunk)) = plane((*pwb).buffer) else {
        return false;
    };
    if d.data.is_null() {
        // Not mappable (DMA-BUF): nothing we can read.
        return false;
    }
    let (w, h) = (st.info.size().width, st.info.size().height);
    let (offset, stride, n) =
        match frame_layout(w, h, d.maxsize, chunk.offset, chunk.size, chunk.stride) {
            Ok(l) => l,
            Err(e) => {
                log::warn!("portal: {e}; frame dropped");
                return false;
            }
        };
    let src = std::slice::from_raw_parts((d.data as *const u8).add(offset), n);
    let mut data = st.frames.buffer(stride * h as usize);
    data[..n].copy_from_slice(src);
    st.frames.push(Frame {
        width: w,
        height: h,
        stride,
        data,
        // After a dropped frame, its damage is lost: everything counts as changed.
        damage: damage.filter(|_| !std::mem::take(&mut st.lost)),
        resumed: st.resumed.replace(false),
    });
    true
}

/// A cursor shape from SPA_META_Cursor: size, hotspot and straight-alpha RGBA.
fn parse_cursor(block: &[u8]) -> Option<CursorShape> {
    let c: spa_sys::spa_meta_cursor = read_at(block, 0)?;
    let at = c.bitmap_offset as usize;
    if c.id == 0 || at < std::mem::size_of::<spa_sys::spa_meta_cursor>() {
        return None;
    }
    let bm: spa_sys::spa_meta_bitmap = read_at(block, at)?;
    let (bw, bh) = (bm.size.width, bm.size.height);
    if bm.format == 0
        || bw == 0
        || bh == 0
        || bw > CURSOR_SIDE_MAX
        || bh > CURSOR_SIDE_MAX
        // An offset of 0 means no image (an invisible cursor); otherwise the pixels
        // follow the bitmap header.
        || (bm.offset as usize) < std::mem::size_of::<spa_sys::spa_meta_bitmap>()
    {
        return None;
    }
    let Some(order) = rgba_order(bm.format) else {
        log::debug!("portal: cursor bitmap format {} not handled", bm.format);
        return None;
    };
    let row = bw as usize * 4;
    let stride = match bm.stride {
        0 => row,
        s if s > 0 && s as usize >= row => s as usize,
        _ => return None,
    };
    let start = at.checked_add(bm.offset as usize)?;
    let need = stride.checked_mul(bh as usize - 1)?.checked_add(row)?;
    let px = block.get(start..start.checked_add(need)?)?;
    let mut rgba = Vec::with_capacity(row * bh as usize);
    for y in 0..bh as usize {
        for p in px[y * stride..][..row].chunks_exact(4) {
            rgba.extend_from_slice(&[p[order[0]], p[order[1]], p[order[2]], p[order[3]]]);
        }
    }
    unpremultiply(&mut rgba);
    let hot = (
        c.hotspot.x.clamp(0, bw as i32 - 1) as u32,
        c.hotspot.y.clamp(0, bh as i32 - 1) as u32,
    );
    Some((bw, bh, hot, rgba))
}

/// Sends a cursor shape to clients, unless it is the one they have.
fn publish_cursor(st: &mut State, c: CursorShape) {
    if st.last_cursor.as_ref() == Some(&c) {
        return;
    }
    let (bw, bh, hot, rgba) = c;
    st.cursor_serial = st.cursor_serial.wrapping_add(1);
    st.last_cursor = Some((bw, bh, hot, rgba.clone()));
    crate::desktop::publish_cursor(
        &st.hub,
        &crate::desktop::Cursor {
            width: bw as u16,
            height: bh as u16,
            xhot: hot.0 as u16,
            yhot: hot.1 as u16,
            serial: st.cursor_serial,
            rgba,
        },
    );
}

/// Byte positions of R, G, B and A in a pixel of this SPA video format.
fn rgba_order(format: u32) -> Option<[usize; 4]> {
    Some(match format {
        spa_sys::SPA_VIDEO_FORMAT_RGBA => [0, 1, 2, 3],
        spa_sys::SPA_VIDEO_FORMAT_BGRA => [2, 1, 0, 3],
        spa_sys::SPA_VIDEO_FORMAT_ARGB => [1, 2, 3, 0],
        spa_sys::SPA_VIDEO_FORMAT_ABGR => [3, 2, 1, 0],
        _ => return None,
    })
}

/// Compositors hand over premultiplied cursors; clients want straight alpha. A bitmap
/// with a colour brighter than its alpha can't be premultiplied and is left alone.
fn unpremultiply(rgba: &mut [u8]) {
    let premultiplied = rgba
        .chunks_exact(4)
        .all(|p| p[0] <= p[3] && p[1] <= p[3] && p[2] <= p[3]);
    if !premultiplied {
        return;
    }
    for p in rgba.chunks_exact_mut(4) {
        let a = p[3] as u32;
        if a != 0 && a != 255 {
            for c in &mut p[..3] {
                *c = ((*c as u32 * 255 + a / 2) / a).min(255) as u8;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_alpha_is_made_straight() {
        let mut px = vec![64, 0, 32, 128, 255, 255, 255, 255, 0, 0, 0, 0];
        unpremultiply(&mut px);
        assert_eq!(px, vec![128, 0, 64, 128, 255, 255, 255, 255, 0, 0, 0, 0]);
        // Already straight: left alone.
        let mut px = vec![200, 10, 10, 100];
        unpremultiply(&mut px);
        assert_eq!(px, vec![200, 10, 10, 100]);
    }

    fn put<T: Copy>(block: &mut Vec<u8>, off: usize, v: T) {
        let n = std::mem::size_of::<T>();
        if block.len() < off + n {
            block.resize(off + n, 0);
        }
        // `T` is one of the plain repr(C) spa structs.
        let bytes = unsafe { std::slice::from_raw_parts((&v as *const T).cast::<u8>(), n) };
        block[off..off + n].copy_from_slice(bytes);
    }

    const CUR: usize = std::mem::size_of::<spa_sys::spa_meta_cursor>();
    const BM: usize = std::mem::size_of::<spa_sys::spa_meta_bitmap>();

    /// A cursor block: header, bitmap header at `at`, `w`x`h` BGRA pixels after it.
    fn cursor_block(at: u32, w: u32, h: u32, stride: i32, pixels: usize) -> Vec<u8> {
        let mut b = Vec::new();
        put(
            &mut b,
            0,
            spa_sys::spa_meta_cursor {
                id: 1,
                flags: 0,
                position: spa_sys::spa_point { x: 0, y: 0 },
                hotspot: spa_sys::spa_point { x: 1, y: 99 },
                bitmap_offset: at,
            },
        );
        put(
            &mut b,
            at as usize,
            spa_sys::spa_meta_bitmap {
                format: spa_sys::SPA_VIDEO_FORMAT_BGRA,
                size: spa_sys::spa_rectangle {
                    width: w,
                    height: h,
                },
                stride,
                offset: BM as u32,
            },
        );
        b.resize(at as usize + BM + pixels, 0xff);
        b
    }

    #[test]
    fn cursor_metadata_is_bounds_checked() {
        // A good 2x2 cursor.
        let b = cursor_block(CUR as u32, 2, 2, 8, 16);
        let (w, h, hot, rgba) = parse_cursor(&b).unwrap();
        assert_eq!((w, h, hot, rgba.len()), (2, 2, (1, 1), 16));
        // One pixel byte short.
        assert!(parse_cursor(&b[..b.len() - 1]).is_none());
        // The bitmap header past the end of the block, or straddling it.
        let mut far = cursor_block(CUR as u32, 2, 2, 8, 16);
        put(
            &mut far,
            0,
            spa_sys::spa_meta_cursor {
                id: 1,
                flags: 0,
                position: spa_sys::spa_point { x: 0, y: 0 },
                hotspot: spa_sys::spa_point { x: 0, y: 0 },
                bitmap_offset: u32::MAX,
            },
        );
        assert!(parse_cursor(&far).is_none());
        assert!(parse_cursor(&b[..CUR + BM - 1]).is_none());
        // A header shorter than spa_meta_cursor.
        assert!(parse_cursor(&b[..CUR - 1]).is_none());
        // Sizes and strides that would overflow or read past the block.
        assert!(parse_cursor(&cursor_block(CUR as u32, 1024, 1024, i32::MAX, 16)).is_none());
        assert!(parse_cursor(&cursor_block(CUR as u32, 2, 2, -8, 16)).is_none());
        assert!(parse_cursor(&cursor_block(CUR as u32, 2, 2, 4, 16)).is_none());
        assert!(parse_cursor(&cursor_block(CUR as u32, 5000, 2, 0, 16)).is_none());
        // No image (offset 0) is not read as pixels.
        let mut none = cursor_block(CUR as u32, 2, 2, 8, 16);
        put(&mut none, CUR + 16, 0u32);
        assert!(parse_cursor(&none).is_none());
        // An unaligned bitmap header is fine.
        assert!(parse_cursor(&cursor_block(CUR as u32 + 3, 2, 2, 0, 16)).is_some());
    }

    #[test]
    fn damage_metadata_is_bounds_checked() {
        let r = |x: i32, w: u32| spa_sys::spa_meta_region {
            region: spa_sys::spa_region {
                position: spa_sys::spa_point { x, y: 0 },
                size: spa_sys::spa_rectangle {
                    width: w,
                    height: 1,
                },
            },
        };
        let mut b = Vec::new();
        put(&mut b, 0, r(1, 2));
        put(&mut b, REGION, r(5, 6));
        assert_eq!(parse_damage(&b).len(), 2);
        // A block ending inside a region: only whole regions are read.
        assert_eq!(parse_damage(&b[..REGION * 2 - 1]).len(), 1);
        assert!(parse_damage(&b[..3]).is_empty());
        // The list ends at the first empty region.
        put(&mut b, REGION, r(5, 0));
        put(&mut b, REGION * 2, r(9, 9));
        assert_eq!(
            parse_damage(&b),
            vec![Rect {
                x: 1,
                y: 0,
                w: 2,
                h: 1
            }]
        );
    }

    #[test]
    fn frame_layout_checks_the_valid_bytes() {
        // 4x2 BGRx, stride 20: 20 + 16 bytes needed, 40 copied when there.
        assert_eq!(frame_layout(4, 2, 64, 0, 40, 20), Ok((0, 20, 40)));
        assert_eq!(frame_layout(4, 2, 64, 0, 36, 20), Ok((0, 20, 36)));
        // A short chunk in a bigger buffer is dropped, not padded with stale pixels.
        assert!(frame_layout(4, 2, 4096, 0, 35, 20).is_err());
        // The offset is taken modulo the memory, the size clamped to what is left.
        assert_eq!(frame_layout(4, 2, 64, 64 + 8, 40, 20), Ok((8, 20, 40)));
        assert!(frame_layout(4, 2, 64, 30, 40, 20).is_err());
        // Strides: 0 is packed; negative or too small is dropped.
        assert_eq!(frame_layout(4, 2, 64, 0, 32, 0), Ok((0, 16, 32)));
        assert!(frame_layout(4, 2, 64, 0, 64, -16).is_err());
        assert!(frame_layout(4, 2, 64, 0, 64, 12).is_err());
        // Sizes whose arithmetic overflows, and empty ones.
        assert!(frame_layout(16384, 16384, u32::MAX, 0, u32::MAX, i32::MAX).is_err());
        assert!(frame_layout(0, 2, 64, 0, 64, 0).is_err());
        assert!(frame_layout(4, 2, 0, 0, 64, 0).is_err());
    }
}
