//! The compositor's keymap (an XKB keymap the libei keyboard hands over), read with
//! libxkbcommon to find the key and modifiers that type a keysym.

use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_void};

#[allow(non_camel_case_types)]
type xkb_keysym_t = u32;

#[cfg(test)]
#[repr(C)]
struct RuleNames {
    rules: *const c_char,
    model: *const c_char,
    layout: *const c_char,
    variant: *const c_char,
    options: *const c_char,
}

#[link(name = "xkbcommon")]
extern "C" {
    fn xkb_context_new(flags: c_int) -> *mut c_void;
    fn xkb_context_unref(ctx: *mut c_void);
    fn xkb_keymap_new_from_buffer(
        ctx: *mut c_void,
        buffer: *const c_char,
        length: usize,
        format: c_int,
        flags: c_int,
    ) -> *mut c_void;
    #[cfg(test)]
    fn xkb_keymap_new_from_names(
        ctx: *mut c_void,
        names: *const RuleNames,
        flags: c_int,
    ) -> *mut c_void;
    fn xkb_keymap_unref(km: *mut c_void);
    fn xkb_keymap_min_keycode(km: *mut c_void) -> u32;
    fn xkb_keymap_max_keycode(km: *mut c_void) -> u32;
    fn xkb_keymap_num_layouts_for_key(km: *mut c_void, key: u32) -> u32;
    fn xkb_keymap_num_levels_for_key(km: *mut c_void, key: u32, layout: u32) -> u32;
    fn xkb_keymap_key_get_syms_by_level(
        km: *mut c_void,
        key: u32,
        layout: u32,
        level: u32,
        syms: *mut *const xkb_keysym_t,
    ) -> c_int;
    fn xkb_state_new(km: *mut c_void) -> *mut c_void;
    fn xkb_state_unref(state: *mut c_void);
    fn xkb_state_update_key(state: *mut c_void, key: u32, direction: c_int) -> c_int;
    fn xkb_state_serialize_mods(state: *mut c_void, components: c_int) -> u32;
    fn xkb_state_update_mask(
        state: *mut c_void,
        depressed: u32,
        latched: u32,
        locked: u32,
        depressed_layout: u32,
        latched_layout: u32,
        locked_layout: u32,
    ) -> c_int;
    fn xkb_state_key_get_one_sym(state: *mut c_void, key: u32) -> xkb_keysym_t;
    fn xkb_keysym_to_utf32(keysym: xkb_keysym_t) -> u32;
}

const XKB_KEYMAP_FORMAT_TEXT_V1: c_int = 1;
const XKB_KEY_DOWN: c_int = 1;
const XKB_STATE_MODS_DEPRESSED: c_int = 1;
/// XKB keycodes are evdev codes + 8.
const EVDEV_OFFSET: u32 = 8;
const MAX_X11_KEYCODE: u32 = 255;

pub const SHIFT_L: u32 = 0xffe1;
pub const ISO_LEVEL3_SHIFT: u32 = 0xfe03;

/// How to type a keysym: the evdev code, and whether Shift and AltGr (level 3) must be
/// down while it's pressed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Typed {
    pub code: u32,
    pub shift: bool,
    pub level3: bool,
}

pub struct Keymap {
    ctx: *mut c_void,
    km: *mut c_void,
    state: *mut c_void,
    /// keysym (and the Unicode keysym of its character) -> XKB keycodes with it.
    lookup: HashMap<u32, Vec<u32>>,
    shift: Option<(u32, u32)>,
    level3: Option<(u32, u32)>,
    /// Locked modifiers (Caps Lock, Num Lock) and the active layout, from the compositor.
    locked: u32,
    group: u32,
}

impl Drop for Keymap {
    fn drop(&mut self) {
        unsafe {
            xkb_state_unref(self.state);
            xkb_keymap_unref(self.km);
            xkb_context_unref(self.ctx);
        }
    }
}

/// A keysym as the character it types, if it types one: Unicode keysyms
/// (0x01000000 + code point) and legacy ones (Cyrillic_a, eacute) compare equal.
fn canonical(sym: u32) -> u32 {
    let cp = unsafe { xkb_keysym_to_utf32(sym) };
    if cp >= 0x20 && cp != 0x7f {
        0x0100_0000 + cp
    } else {
        sym
    }
}

impl Keymap {
    /// Parses a keymap in XKB text format (trailing NULs allowed).
    pub fn from_text(text: &[u8]) -> Result<Self, String> {
        let end = text.iter().rposition(|&b| b != 0).map_or(0, |i| i + 1);
        unsafe {
            let ctx = xkb_context_new(0);
            if ctx.is_null() {
                return Err("xkb context".into());
            }
            let km = xkb_keymap_new_from_buffer(
                ctx,
                text.as_ptr().cast(),
                end,
                XKB_KEYMAP_FORMAT_TEXT_V1,
                0,
            );
            Self::wrap(ctx, km)
        }
    }

    /// A keymap from RMLVO names (tests; needs xkeyboard-config installed).
    #[cfg(test)]
    pub fn from_names(layout: &str, variant: &str) -> Result<Self, String> {
        use std::ffi::CString;
        let (l, v) = (
            CString::new(layout).unwrap(),
            CString::new(variant).unwrap(),
        );
        let names = RuleNames {
            rules: std::ptr::null(),
            model: std::ptr::null(),
            layout: l.as_ptr(),
            variant: v.as_ptr(),
            options: std::ptr::null(),
        };
        unsafe {
            let ctx = xkb_context_new(0);
            if ctx.is_null() {
                return Err("xkb context".into());
            }
            let km = xkb_keymap_new_from_names(ctx, &names, 0);
            Self::wrap(ctx, km)
        }
    }

    unsafe fn wrap(ctx: *mut c_void, km: *mut c_void) -> Result<Self, String> {
        if km.is_null() {
            xkb_context_unref(ctx);
            return Err("can't compile the keymap".into());
        }
        let state = xkb_state_new(km);
        if state.is_null() {
            xkb_keymap_unref(km);
            xkb_context_unref(ctx);
            return Err("can't make a keyboard state for the keymap".into());
        }
        let mut me = Keymap {
            ctx,
            km,
            state,
            lookup: HashMap::new(),
            shift: None,
            level3: None,
            locked: 0,
            group: 0,
        };
        // Keycodes above 255 (KEY_NUMERIC_1 and the like, which some keymaps give
        // digits) don't exist for X11 clients: XWayland drops them. Below 8 there is no
        // evdev code to send.
        let (min, max) = (
            xkb_keymap_min_keycode(km).max(EVDEV_OFFSET),
            xkb_keymap_max_keycode(km).min(MAX_X11_KEYCODE),
        );
        for kc in min..=max {
            for layout in 0..xkb_keymap_num_layouts_for_key(km, kc) {
                for level in 0..xkb_keymap_num_levels_for_key(km, kc, layout) {
                    let mut syms: *const xkb_keysym_t = std::ptr::null();
                    let n = xkb_keymap_key_get_syms_by_level(km, kc, layout, level, &mut syms);
                    if syms.is_null() {
                        continue;
                    }
                    for i in 0..n.max(0) as usize {
                        let s = *syms.add(i);
                        for key in [s, canonical(s)] {
                            let v = me.lookup.entry(key).or_default();
                            if !v.contains(&kc) {
                                v.push(kc);
                            }
                        }
                    }
                }
            }
        }
        me.shift = me.modifier_key(SHIFT_L);
        me.level3 = me.modifier_key(ISO_LEVEL3_SHIFT);
        Ok(me)
    }

    /// The key that types `sym` with no modifiers, and the modifier mask pressing it sets.
    fn modifier_key(&self, sym: u32) -> Option<(u32, u32)> {
        let kc = *self.lookup.get(&sym)?.iter().find(|&&kc| {
            unsafe { xkb_state_update_mask(self.state, 0, 0, 0, 0, 0, 0) };
            unsafe { xkb_state_key_get_one_sym(self.state, kc) == sym }
        })?;
        unsafe {
            let s = xkb_state_new(self.km);
            if s.is_null() {
                return None;
            }
            xkb_state_update_key(s, kc, XKB_KEY_DOWN);
            let mask = xkb_state_serialize_mods(s, XKB_STATE_MODS_DEPRESSED);
            xkb_state_unref(s);
            (mask != 0).then_some((kc, mask))
        }
    }

    /// The compositor's locked modifiers and layout (libei keyboard modifiers event).
    pub fn set_locked(&mut self, locked: u32, group: u32) {
        self.locked = locked;
        self.group = group;
    }

    /// The evdev code of the key that types `sym` by itself (Shift_L, ISO_Level3_Shift).
    pub fn modifier_code(&self, sym: u32) -> Option<u32> {
        match sym {
            SHIFT_L => self.shift.and_then(|(kc, _)| kc.checked_sub(EVDEV_OFFSET)),
            ISO_LEVEL3_SHIFT => self.level3.and_then(|(kc, _)| kc.checked_sub(EVDEV_OFFSET)),
            _ => None,
        }
    }

    fn sym_with(&self, kc: u32, shift: bool, level3: bool) -> Option<u32> {
        let mut mods = 0;
        if shift {
            mods |= self.shift?.1;
        }
        if level3 {
            mods |= self.level3?.1;
        }
        unsafe {
            xkb_state_update_mask(self.state, mods, 0, self.locked, 0, 0, self.group);
            Some(xkb_state_key_get_one_sym(self.state, kc))
        }
    }

    /// How to type `keysym` given which of Shift and AltGr the viewer is holding:
    /// with those as they are if the keymap allows (a Shift-neutral key, or the
    /// symbol on the held level), else with the fewest changes. None if the layout
    /// has no key for it.
    pub fn resolve(&self, keysym: u32, shift_held: bool, level3_held: bool) -> Option<Typed> {
        let want = canonical(keysym);
        let mut cands: Vec<u32> = self.lookup.get(&keysym).cloned().unwrap_or_default();
        for &kc in self.lookup.get(&want).into_iter().flatten() {
            if !cands.contains(&kc) {
                cands.push(kc);
            }
        }
        if cands.is_empty() {
            return None;
        }
        let combos = [
            (shift_held, level3_held),
            (false, level3_held),
            (true, level3_held),
            (shift_held, false),
            (false, false),
            (true, false),
            (shift_held, true),
            (false, true),
            (true, true),
        ];
        for (shift, level3) in combos {
            for &kc in &cands {
                if let Some(s) = self.sym_with(kc, shift, level3) {
                    if s == keysym || (s != 0 && canonical(s) == want) {
                        return Some(Typed {
                            code: kc.checked_sub(EVDEV_OFFSET)?,
                            shift,
                            level3,
                        });
                    }
                }
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn map(layout: &str, variant: &str) -> Option<Keymap> {
        // Without xkeyboard-config (some build sandboxes) there are no keymaps to test.
        Keymap::from_names(layout, variant).ok()
    }

    #[test]
    fn us_layout() {
        let Some(k) = map("us", "") else { return };
        let t = |s, sh| k.resolve(s, sh, false);
        // 'a' is KEY_A (30); 'A' needs Shift unless it's held.
        assert_eq!(
            t(0x61, false),
            Some(Typed {
                code: 30,
                shift: false,
                level3: false
            })
        );
        assert_eq!(
            t(0x41, false),
            Some(Typed {
                code: 30,
                shift: true,
                level3: false
            })
        );
        assert_eq!(
            t(0x41, true),
            Some(Typed {
                code: 30,
                shift: true,
                level3: false
            })
        );
        // Shift held but the symbol is on the plain level: lift it.
        assert_eq!(
            t(0x31, true),
            Some(Typed {
                code: 2,
                shift: false,
                level3: false
            })
        );
        // '!'
        assert_eq!(
            t(0x21, false),
            Some(Typed {
                code: 2,
                shift: true,
                level3: false
            })
        );
        // Space doesn't care about Shift.
        assert_eq!(
            t(0x20, true),
            Some(Typed {
                code: 57,
                shift: true,
                level3: false
            })
        );
        // Unicode keysym for a Latin-1 character.
        assert_eq!(t(0x0100_0061, false).map(|t| t.code), Some(30));
        // Not on a US keyboard.
        assert_eq!(t(0x0100_044f, false), None); // Cyrillic ya
        assert_eq!(k.modifier_code(SHIFT_L), Some(42));
    }

    #[test]
    fn caps_lock_flips_shift() {
        let Some(mut k) = map("us", "") else { return };
        // Lock is the second real modifier.
        k.set_locked(1 << 1, 0);
        assert_eq!(k.resolve(0x61, false, false).map(|t| t.shift), Some(true));
        assert_eq!(k.resolve(0x41, false, false).map(|t| t.shift), Some(false));
    }

    #[test]
    fn altgr_and_legacy_keysyms() {
        if let Some(k) = map("de", "") {
            // '@' is AltGr+Q on a German keyboard.
            assert_eq!(
                k.resolve(0x40, false, false),
                Some(Typed {
                    code: 16,
                    shift: false,
                    level3: true
                })
            );
            assert!(k.modifier_code(ISO_LEVEL3_SHIFT).is_some());
        }
        if let Some(k) = map("ru", "") {
            // The browser sends Cyrillic as Unicode keysyms; the keymap has legacy ones.
            assert!(k.resolve(0x0100_044f, false, false).is_some());
        }
    }
}
