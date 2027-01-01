//! Dynamic resolution on macOS: switches the captured display to the mode that best
//! fits the viewer's window. Displays only offer fixed modes, so the desktop takes
//! one of the largest that fit, the one closest to the window's shape, rather than the
//! exact size. The change is made for this process only: macOS restores the user's mode
//! when voxl exits, even on a crash.

use super::ffi::*;
use parking_lot::Mutex;
use std::time::{Duration, Instant};

/// Smallest desktop a client may ask for.
pub const MIN: (u32, u32) = (640, 480);

/// Streamed sizes of the selectable modes, for `fit`.
static SIZES: Mutex<Vec<(u32, u32)>> = Mutex::new(Vec::new());

/// The size the desktop would take for a request of `w`x`h` pixels (see `best_mode`).
pub fn fit(w: u32, h: u32, max: (u32, u32)) -> (u32, u32) {
    best_mode((w, h), &SIZES.lock()).unwrap_or(max)
}

/// Of the modes that fit `window`, the one that fills it best: the largest can have
/// another shape and leave wide borders. Only modes with at least 3/4 of the largest
/// one's pixels count, so that a better shape doesn't cost much desktop space. The
/// smallest mode if none fits.
fn best_mode(window: (u32, u32), sizes: &[(u32, u32)]) -> Option<(u32, u32)> {
    let area = |s: &(u32, u32)| s.0 as u64 * s.1 as u64;
    let fitting = || sizes.iter().filter(|s| s.0 <= window.0 && s.1 <= window.1);
    let Some(largest) = fitting().map(area).max() else {
        return sizes.iter().min_by_key(|s| area(s)).copied();
    };
    // The share of the window the picture fills once scaled up to its width or height.
    let filled = |s: &(u32, u32)| {
        let a = window.0 as f64 * s.1 as f64;
        let b = window.1 as f64 * s.0 as f64;
        a.min(b) / a.max(b)
    };
    let candidates = || fitting().filter(|s| area(s) * 4 >= largest * 3);
    let best = candidates().map(filled).fold(0.0, f64::max);
    // Modes within one percentage point fill it equally well: take the largest.
    candidates()
        .filter(|s| filled(s) >= best - 0.01)
        .max_by_key(|s| area(s))
        .copied()
}

struct Mode {
    mode: CGDisplayModeRef,
    points: (usize, usize),
    size: (u32, u32),
}

pub struct Screen {
    display: u32,
    original: Mode,
    resized: bool,
    modes: Vec<Mode>,
    max: (u32, u32),
    current: (u32, u32),
}

unsafe impl Send for Screen {}

impl Screen {
    pub fn open(_display: Option<&str>) -> Result<Self, String> {
        let display = super::display();
        let mut modes: Vec<Mode> = Vec::new();
        let original;
        unsafe {
            let cur = CGDisplayCopyDisplayMode(display);
            if cur.is_null() {
                return Err("no display mode".into());
            }
            let hidpi = CGDisplayModeGetPixelWidth(cur) > CGDisplayModeGetWidth(cur);
            let current = (CGDisplayModeGetWidth(cur), CGDisplayModeGetHeight(cur));
            let rate = CGDisplayModeGetRefreshRate(cur);
            original = Mode {
                mode: cur,
                points: current,
                size: super::size_for(current.0 as f64, current.1 as f64),
            };
            let key = kCGDisplayShowDuplicateLowResolutionModes;
            let opts = objc2_core_foundation::CFDictionary::from_slices(
                &[&*(key as *const objc2_core_foundation::CFString)],
                &[objc2_core_foundation::CFBoolean::new(true)],
            );
            let all = CGDisplayCopyAllDisplayModes(display, &*opts as *const _ as CFDictionaryRef);
            if all.is_null() {
                return Err("no display modes".into());
            }
            for i in 0..CFArrayGetCount(all) {
                let m = CFArrayGetValueAtIndex(all, i) as CGDisplayModeRef;
                let (w, h) = (CGDisplayModeGetWidth(m), CGDisplayModeGetHeight(m));
                // Same kind of mode as now (Retina or not, same refresh), usable as a desktop.
                if !CGDisplayModeIsUsableForDesktopGUI(m)
                    || (CGDisplayModeGetPixelWidth(m) > w) != hidpi
                    || (CGDisplayModeGetRefreshRate(m) - rate).abs() > 0.5
                    || modes.iter().any(|x| x.points == (w, h))
                {
                    continue;
                }
                // Modes past the pixel budget would cost more to encode than the
                // current one (which always stays available).
                let size = super::size_for(w as f64, h as f64);
                let area = size.0 as f64 * size.1 as f64;
                if size.0 < MIN.0
                    || size.1 < MIN.1
                    || (area > super::max_pixels() * 1.02 && (w, h) != current)
                {
                    continue;
                }
                CFRetain(m as CFTypeRef);
                modes.push(Mode {
                    mode: m,
                    points: (w, h),
                    size,
                });
            }
            CFRelease(all);
        }
        if modes.len() < 2 {
            return Err("the display offers no other modes".into());
        }
        modes.sort_by_key(|m| m.size.0 as u64 * m.size.1 as u64);
        *SIZES.lock() = modes.iter().map(|m| m.size).collect();
        let max = modes.last().unwrap().size;
        log::info!(
            "display modes: {}",
            modes
                .iter()
                .map(|m| format!("{}x{}", m.points.0, m.points.1))
                .collect::<Vec<_>>()
                .join(", ")
        );
        Ok(Screen {
            display,
            original,
            resized: false,
            modes,
            max,
            current: super::capture_size(display),
        })
    }

    pub fn max(&self) -> (u32, u32) {
        self.max
    }

    pub fn fit(&self, w: u32, h: u32) -> (u32, u32) {
        fit(w, h, self.max)
    }

    pub fn resize(&mut self, w: u32, h: u32) -> Result<(), String> {
        let want = self.fit(w, h);
        self.current = super::capture_size(self.display);
        if want == self.current {
            return Ok(());
        }
        let m = self
            .modes
            .iter()
            .find(|m| m.size == want)
            .ok_or("no such mode")?;
        set_mode(self.display, m)?;
        self.resized = true;
        self.current = want;
        log::info!(
            "display set to {}x{} points ({}x{} streamed)",
            m.points.0,
            m.points.1,
            want.0,
            want.1
        );
        Ok(())
    }

    pub fn restore(&mut self) -> Result<(), String> {
        if self.resized {
            set_mode(self.display, &self.original)?;
            self.current = self.original.size;
            self.resized = false;
        }
        Ok(())
    }
}

fn set_mode(display: u32, m: &Mode) -> Result<(), String> {
    unsafe {
        let mut cfg: CGDisplayConfigRef = std::ptr::null_mut();
        if CGBeginDisplayConfiguration(&mut cfg) != 0 {
            return Err("CGBeginDisplayConfiguration failed".into());
        }
        let e = CGConfigureDisplayWithDisplayMode(cfg, display, m.mode, std::ptr::null());
        if e != 0 {
            CGCancelDisplayConfiguration(cfg);
            return Err(format!("CGConfigureDisplayWithDisplayMode: {e}"));
        }
        let e = CGCompleteDisplayConfiguration(cfg, kCGConfigureForAppOnly);
        if e != 0 {
            return Err(format!("CGCompleteDisplayConfiguration: {e}"));
        }
    }
    // Capture restarts right after; let the new geometry settle first.
    let t = Instant::now();
    while t.elapsed() < Duration::from_secs(2) {
        let b = unsafe { CGDisplayBounds(display) };
        if (b.size.width as usize, b.size.height as usize) == m.points {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Ok(())
}

impl Drop for Mode {
    fn drop(&mut self) {
        unsafe { CGDisplayModeRelease(self.mode) };
    }
}

#[cfg(test)]
mod tests {
    use super::best_mode;

    /// A display with modes of several shapes.
    const MIXED: [(u32, u32); 5] = [
        (2560, 1080),
        (3024, 1898),
        (3072, 2200),
        (3616, 1876),
        (4096, 1728),
    ];
    /// An ordinary 16:9 display, with one small 4:3 mode.
    const WIDE: [(u32, u32); 5] = [
        (1024, 768),
        (1280, 720),
        (1600, 900),
        (1920, 1080),
        (2560, 1440),
    ];

    #[test]
    fn a_mode_shaped_like_the_window_beats_a_slightly_larger_one() {
        assert_eq!(best_mode((4716, 2980), &MIXED), Some((3024, 1898)));
        assert_eq!(best_mode((5580, 2896), &MIXED), Some((3616, 1876)));
        assert_eq!(best_mode((4096, 1728), &MIXED), Some((4096, 1728)));
    }

    #[test]
    fn a_better_shape_does_not_shrink_the_desktop_much() {
        // 1024x768 would fill this window, with a third of the pixels.
        assert_eq!(best_mode((2048, 1536), &WIDE), Some((1920, 1080)));
    }

    #[test]
    fn a_few_pixels_of_rounding_do_not_pick_a_smaller_mode() {
        let sizes = [(1600, 900), (1602, 1000), (1760, 992)];
        assert_eq!(best_mode((1920, 1080), &sizes), Some((1760, 992)));
    }

    #[test]
    fn the_smallest_mode_when_none_fits() {
        assert_eq!(best_mode((800, 600), &WIDE), Some((1024, 768)));
        assert_eq!(best_mode((800, 600), &[]), None);
    }
}
