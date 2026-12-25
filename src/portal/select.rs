//! Which desktop a portal build streams (--backend x11, portal or auto; VOXL_BACKEND).
//! `auto`, the default, picks the portal only on a Wayland session when nothing points
//! voxl at an X11 display of its own (`resolve`), so Xvfb sandboxes keep X11. A build
//! without the portal feature doesn't read --backend and always streams X11.

use std::collections::HashMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Choice {
    Auto,
    X11,
    Portal,
}

/// What --backend, else VOXL_BACKEND, asks for (default auto).
fn choice(a: &HashMap<String, String>) -> Result<Choice, String> {
    let given = a
        .get("backend")
        .cloned()
        .or_else(|| std::env::var("VOXL_BACKEND").ok())
        .filter(|v| !v.trim().is_empty());
    match given
        .as_deref()
        .map(|v| v.trim().to_ascii_lowercase())
        .as_deref()
    {
        None | Some("auto") => Ok(Choice::Auto),
        Some("x11") => Ok(Choice::X11),
        Some("portal") => Ok(Choice::Portal),
        Some(other) => Err(format!("--backend {other}: expected x11, portal or auto")),
    }
}

/// The parts of the environment `auto` looks at.
struct Env {
    /// $DISPLAY, else --display: the X11 display voxl would use.
    display: Option<String>,
    /// --display was given.
    display_flag: bool,
    display_env: Option<String>,
    /// $DISPLAY's server is XWayland (part of the Wayland session). Only looked up on a
    /// Wayland session.
    display_is_xwayland: bool,
    wayland_display: Option<String>,
    session_type: Option<String>,
}

impl Env {
    fn from_process(a: &HashMap<String, String>, display: Option<String>) -> Self {
        let var = |k| std::env::var(k).ok().filter(|v: &String| !v.is_empty());
        let mut env = Env {
            display,
            display_flag: a.get("display").is_some_and(|d| !d.is_empty()),
            display_env: var("DISPLAY"),
            display_is_xwayland: false,
            wayland_display: var("WAYLAND_DISPLAY"),
            session_type: var("XDG_SESSION_TYPE"),
        };
        env.display_is_xwayland =
            env.wayland_session() && env.display_env.as_deref().is_some_and(is_xwayland);
        env
    }

    fn wayland_session(&self) -> bool {
        self.wayland_display.is_some() || self.session_type.as_deref() == Some("wayland")
    }
}

/// Whether the local X server for `display` is XWayland: an Xwayland process serving
/// that display number, or a lock file owned by XWayland or by the Wayland compositor
/// that starts it on demand (KWin's lock files belong to kwin_wayland_wrapper). Xvfb,
/// Xvnc and Xorg are not.
fn is_xwayland(display: &str) -> bool {
    let Some(n) = display_number(display) else {
        return false;
    };
    let comm = |pid: &str| {
        std::fs::read_to_string(format!("/proc/{pid}/comm"))
            .map(|s| s.trim().to_string())
            .unwrap_or_default()
    };
    if let Some(pid) = crate::capture_x11::xserver_pid(display) {
        let c = comm(&pid.to_string());
        if c == "Xwayland" || c.contains("wayland") || c == "gnome-shell" {
            return true;
        }
        if c.starts_with("Xvfb") || c.starts_with("Xvnc") || c.starts_with("Xorg") {
            return false;
        }
    }
    let want = format!(":{n}");
    let Ok(dir) = std::fs::read_dir("/proc") else {
        return false;
    };
    dir.flatten().any(|e| {
        let pid = e.file_name();
        let pid = pid.to_string_lossy();
        pid.bytes().all(|b| b.is_ascii_digit())
            && comm(&pid) == "Xwayland"
            && std::fs::read(format!("/proc/{pid}/cmdline"))
                .is_ok_and(|c| c.split(|&b| b == 0).any(|a| a == want.as_bytes()))
    })
}

/// The display number of a local display (":1", ":1.0", "unix:1").
fn display_number(display: &str) -> Option<u32> {
    let (host, rest) = display.rsplit_once(':')?;
    if !(host.is_empty() || host == "unix") {
        return None;
    }
    rest.split('.').next()?.parse().ok()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    X11,
    Portal,
}

/// The backend to use, and a note worth logging about the choice.
///
/// `auto` picks the portal on a Wayland session when nothing points voxl at an X11
/// display of its own: no --display, and $DISPLAY unset or served by XWayland (which
/// shows X11 windows only). An Xvfb sandbox ($DISPLAY or --display) keeps X11.
fn resolve(choice: Choice, env: &Env) -> (Kind, Option<String>) {
    match choice {
        Choice::X11 => (Kind::X11, None),
        Choice::Portal => (Kind::Portal, None),
        Choice::Auto => {
            if !env.wayland_session() {
                return (Kind::X11, None);
            }
            let own_x11 =
                env.display_flag || (env.display_env.is_some() && !env.display_is_xwayland);
            if !own_x11 {
                return (
                    Kind::Portal,
                    Some(
                        "this is a Wayland session: streaming it through the XDG desktop \
                         portal (--backend x11 streams the X11 display instead)"
                            .into(),
                    ),
                );
            }
            let d = env.display.as_deref().unwrap_or("unset");
            (
                Kind::X11,
                Some(format!(
                    "this is a Wayland session; streaming the X11 display {d} as asked. \
                     --backend portal streams the Wayland desktop"
                )),
            )
        }
    }
}

/// Whether to stream through the portal rather than the X11 display `display` ($DISPLAY,
/// else --display).
pub fn wanted(a: &HashMap<String, String>, display: Option<String>) -> Result<bool, String> {
    let (kind, note) = resolve(choice(a)?, &Env::from_process(a, display));
    if let Some(n) = note {
        log::info!("{n}");
    }
    Ok(kind == Kind::Portal)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_flag() {
        let a = |v: &str| HashMap::from([("backend".to_string(), v.to_string())]);
        assert_eq!(choice(&a("x11")), Ok(Choice::X11));
        assert_eq!(choice(&a("Portal")), Ok(Choice::Portal));
        assert_eq!(choice(&a("auto")), Ok(Choice::Auto));
        assert!(choice(&a("wayland")).is_err());
    }

    /// A session: `display` is $DISPLAY (and what voxl would use), `xwayland` whether
    /// its server is XWayland, `wayland` $WAYLAND_DISPLAY.
    fn env(display: Option<&str>, xwayland: bool, wayland: Option<&str>) -> Env {
        Env {
            display: display.map(Into::into),
            display_flag: false,
            display_env: display.map(Into::into),
            display_is_xwayland: xwayland,
            wayland_display: wayland.map(Into::into),
            session_type: None,
        }
    }

    #[test]
    fn auto_picks_the_portal_on_wayland_only() {
        // An Xvfb sandbox: X11, nothing to say.
        assert_eq!(
            resolve(Choice::Auto, &env(Some(":1"), false, None)),
            (Kind::X11, None)
        );
        // A Wayland desktop whose $DISPLAY is XWayland, or with no $DISPLAY: portal.
        let (kind, note) = resolve(Choice::Auto, &env(Some(":0"), true, Some("wayland-1")));
        assert_eq!(kind, Kind::Portal);
        assert!(note.unwrap().contains("--backend x11"));
        assert_eq!(
            resolve(Choice::Auto, &env(None, false, Some("wayland-1"))).0,
            Kind::Portal
        );
        let mut e = env(None, false, None);
        e.session_type = Some("wayland".into());
        assert_eq!(resolve(Choice::Auto, &e).0, Kind::Portal);
        // $DISPLAY on a Wayland session pointing at a server that isn't XWayland
        // (an Xvfb started inside a Wayland desktop): X11.
        let (kind, note) = resolve(Choice::Auto, &env(Some(":5"), false, Some("wayland-1")));
        assert_eq!(kind, Kind::X11);
        assert!(note.unwrap().contains("--backend portal"));
        // --display: X11, even when $DISPLAY is XWayland's.
        let mut e = env(Some(":0"), true, Some("wayland-1"));
        e.display_flag = true;
        assert_eq!(resolve(Choice::Auto, &e).0, Kind::X11);
    }

    #[test]
    fn explicit_choice_wins() {
        assert_eq!(
            resolve(Choice::Portal, &env(Some(":1"), false, None)).0,
            Kind::Portal
        );
        assert_eq!(
            resolve(Choice::X11, &env(None, false, Some("w"))).0,
            Kind::X11
        );
    }

    #[test]
    fn display_numbers() {
        assert_eq!(display_number(":0"), Some(0));
        assert_eq!(display_number(":12.0"), Some(12));
        assert_eq!(display_number("unix:3"), Some(3));
        assert_eq!(display_number("remote:1"), None);
        assert!(!is_xwayland("remote:1"));
    }
}
