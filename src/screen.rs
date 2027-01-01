//! Dynamic resolution: resizes the X screen with RandR so the desktop matches the
//! viewer's window instead of being scaled down into it.
//!
//! Xvfb only offers the mode it started with, and that size is its maximum, so start
//! it at the largest size to allow. Each new size gets a mode of its own, named
//! `voxl-WxH`. The server keeps such modes after the client that made them disconnects,
//! so a mode can outlive the voxl that created it: they are reused by name and cleaned
//! up at start. Xvfb keeps the same `-shmem` framebuffer (and stride) across sizes; the
//! screen is its top-left.

use x11rb::connection::Connection;
use x11rb::protocol::randr::{self, ConnectionExt as _};
use x11rb::protocol::xproto::ConnectionExt as _;
use x11rb::rust_connection::RustConnection;

/// Smallest desktop a client may ask for.
pub const MIN: (u32, u32) = (640, 480);

/// A size the screen can take: within [MIN, max], width a multiple of 8 and height
/// even (4:2:0 video), rounding down. Where the screen's maximum is below MIN (an
/// Xvfb started at 800x450), that side stays at the maximum.
pub fn fit(w: u32, h: u32, max: (u32, u32)) -> (u32, u32) {
    // clamp panics when min > max, and with panic = "abort" any viewer's resize
    // request would take the whole server down.
    (
        w.clamp(MIN.0.min(max.0), max.0) & !7,
        h.clamp(MIN.1.min(max.1), max.1) & !1,
    )
}

/// Name prefix of the modes voxl creates.
const MODE_PREFIX: &[u8] = b"voxl-";

/// The modes of a GetScreenResources reply, each with its name (the reply packs the
/// names back to back, `name_len` bytes each).
fn named_modes<'a>(
    modes: &'a [randr::ModeInfo],
    names: &'a [u8],
) -> Vec<(&'a randr::ModeInfo, &'a [u8])> {
    let mut at = 0;
    modes
        .iter()
        .map(|m| {
            let end = (at + m.name_len as usize).min(names.len());
            let name = &names[at.min(end)..end];
            at = end;
            (m, name)
        })
        .collect()
}

pub struct Screen {
    conn: RustConnection,
    root: u32,
    output: randr::Output,
    crtc: randr::Crtc,
    max: (u32, u32),
    current: (u32, u32),
    /// The server's own mode at the maximum size; never destroyed. None if voxl
    /// starts on one of its own modes and the server offers none at that size.
    initial_mode: Option<randr::Mode>,
    /// Mode we created for the current size, destroyed when the size changes again.
    custom_mode: Option<randr::Mode>,
    /// Millimetres per pixel, kept constant so the DPI doesn't change with the size.
    mm_per_px: (f64, f64),
}

fn err(e: impl std::fmt::Display) -> String {
    format!("RandR: {e}")
}

impl Screen {
    pub fn open(display: Option<&str>) -> Result<Self, String> {
        let (conn, n) = RustConnection::connect(display).map_err(err)?;
        let s = &conn.setup().roots[n];
        let (root, w, h) = (s.root, s.width_in_pixels as u32, s.height_in_pixels as u32);
        let mm_per_px = (
            s.width_in_millimeters as f64 / w as f64,
            s.height_in_millimeters as f64 / h as f64,
        );
        conn.randr_query_version(1, 3)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let res = conn
            .randr_get_screen_resources(root)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let (&output, &crtc) = res
            .outputs
            .first()
            .zip(res.crtcs.first())
            .ok_or("RandR: no output")?;
        let crtc_info = conn
            .randr_get_crtc_info(crtc, res.config_timestamp)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let range = conn
            .randr_get_screen_size_range(root)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let max = (range.max_width as u32, range.max_height as u32);
        let modes = named_modes(&res.modes, &res.names);
        let ours = |name: &[u8]| name.starts_with(MODE_PREFIX);
        let current_is_ours = modes
            .iter()
            .any(|(m, name)| m.id == crtc_info.mode && ours(name));
        let initial_mode = modes
            .iter()
            .find(|(m, name)| !ours(name) && (u32::from(m.width), u32::from(m.height)) == max)
            .map(|(m, _)| m.id)
            .or((!current_is_ours).then_some(crtc_info.mode));
        // Remove modes an earlier voxl left behind: a stale `voxl-WxH` would make
        // creating that size fail. The one on screen now is adopted instead.
        let mut stale = 0;
        for (m, name) in &modes {
            if ours(name) && m.id != crtc_info.mode {
                if let Ok(c) = conn.randr_delete_output_mode(output, m.id) {
                    c.ignore_error();
                }
                if let Ok(c) = conn.randr_destroy_mode(m.id) {
                    c.ignore_error();
                }
                stale += 1;
            }
        }
        if stale > 0 {
            conn.flush().map_err(err)?;
            log::info!("removed {stale} desktop modes left by an earlier run");
        }
        Ok(Screen {
            conn,
            root,
            output,
            crtc,
            max,
            current: (w, h),
            initial_mode,
            custom_mode: current_is_ours.then_some(crtc_info.mode),
            mm_per_px,
        })
    }

    pub fn max(&self) -> (u32, u32) {
        self.max
    }

    pub fn fit(&self, w: u32, h: u32) -> (u32, u32) {
        fit(w, h, self.max)
    }

    pub fn resize(&mut self, w: u32, h: u32) -> Result<(), String> {
        let (w, h) = self.fit(w, h);
        let geometry = self
            .conn
            .get_geometry(self.root)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        self.current = (u32::from(geometry.width), u32::from(geometry.height));
        if (w, h) == self.current {
            return Ok(());
        }
        let c = &self.conn;
        let res = c
            .randr_get_screen_resources(self.root)
            .map_err(err)?
            .reply()
            .map_err(err)?;
        let name = format!("voxl-{w}x{h}");
        let existing = named_modes(&res.modes, &res.names)
            .into_iter()
            .find(|(m, n)| {
                *n == name.as_bytes() && (u32::from(m.width), u32::from(m.height)) == (w, h)
            })
            .map(|(m, _)| m.id);
        let mode = if let Some(initial) = self.initial_mode.filter(|_| (w, h) == self.max) {
            initial
        } else if let Some(mode) = existing {
            // Made by an earlier run or another client: creating it again would fail.
            c.randr_add_output_mode(self.output, mode)
                .map_err(err)?
                .check()
                .map_err(err)?;
            mode
        } else {
            let info = randr::ModeInfo {
                id: 0,
                width: w as u16,
                height: h as u16,
                dot_clock: w * h * 60,
                hsync_start: w as u16 + 1,
                hsync_end: w as u16 + 2,
                htotal: w as u16 + 3,
                hskew: 0,
                vsync_start: h as u16 + 1,
                vsync_end: h as u16 + 2,
                vtotal: h as u16 + 3,
                name_len: name.len() as u16,
                mode_flags: randr::ModeFlag::from(0u32),
            };
            let mode = c
                .randr_create_mode(self.root, info, name.as_bytes())
                .map_err(err)?
                .reply()
                .map_err(err)?
                .mode;
            c.randr_add_output_mode(self.output, mode)
                .map_err(err)?
                .check()
                .map_err(err)?;
            mode
        };
        let mm = |px: u32, per: f64| ((px as f64 * per).round() as u32).max(1);
        let set_size = |w: u32, h: u32| {
            c.randr_set_screen_size(
                self.root,
                w as u16,
                h as u16,
                mm(w, self.mm_per_px.0),
                mm(h, self.mm_per_px.1),
            )
            .map_err(err)?
            .check()
            .map_err(err)
        };
        // The screen must contain the CRTC at every step: grow it first, switch the
        // mode, then shrink it to the final size.
        let (cw, ch) = self.current;
        set_size(w.max(cw), h.max(ch))?;
        let switched = (|| {
            let reply = c
                .randr_set_crtc_config(
                    self.crtc,
                    x11rb::CURRENT_TIME,
                    res.config_timestamp,
                    0,
                    0,
                    mode,
                    randr::Rotation::ROTATE0,
                    &[self.output],
                )
                .map_err(err)?
                .reply()
                .map_err(err)?;
            if reply.status != randr::SetConfig::SUCCESS {
                return Err(format!("RandR: set mode {w}x{h}: {:?}", reply.status));
            }
            set_size(w, h)
        })();
        if let Err(e) = switched {
            // Don't leave the screen at the grown size around the old mode.
            let _ = set_size(cw, ch);
            return Err(e);
        }
        if let Some(old) = self.custom_mode.take().filter(|&old| old != mode) {
            let _ = c.randr_delete_output_mode(self.output, old);
            let _ = c.randr_destroy_mode(old);
        }
        if Some(mode) != self.initial_mode {
            self.custom_mode = Some(mode);
        }
        c.flush().map_err(err)?;
        self.current = (w, h);
        log::info!("desktop resized to {w}x{h}");
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_modes_splits_the_packed_names() {
        let mode = |id, name_len| randr::ModeInfo {
            id,
            name_len,
            ..Default::default()
        };
        let modes = [mode(1, 9), mode(2, 13), mode(3, 0)];
        let names = b"3840x2400voxl-1696x960";
        let got: Vec<_> = named_modes(&modes, names)
            .into_iter()
            .map(|(m, n)| (m.id, n))
            .collect();
        assert_eq!(
            got,
            [
                (1, &b"3840x2400"[..]),
                (2, &b"voxl-1696x960"[..]),
                (3, &b""[..])
            ]
        );
        // A short names buffer must not panic.
        assert_eq!(named_modes(&modes, b"3840")[1].1, b"");
    }

    #[test]
    fn fit_stays_within_min_and_max() {
        let max = (2560, 1600);
        assert_eq!(fit(1921, 1081, max), (1920, 1080));
        assert_eq!(fit(100, 100, max), MIN);
        assert_eq!(fit(9999, 9999, max), max);
    }

    #[test]
    fn fit_handles_a_screen_smaller_than_min() {
        assert_eq!(fit(1920, 1080, (800, 450)), (800, 450));
        assert_eq!(fit(100, 100, (800, 450)), (640, 450));
        assert_eq!(fit(1920, 1080, (600, 400)), (600, 400));
    }
}
