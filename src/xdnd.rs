//! One-shot X11 drag source, separate from clipboard and cursor tracking.
use nix::poll::{poll, PollFd, PollFlags};
use std::os::fd::AsFd;
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;
use std::time::{Duration, Instant};
use x11rb::connection::Connection;
use x11rb::protocol::xproto::{
    self, AtomEnum, ClientMessageEvent, ConnectionExt as _, EventMask, MapState, PropMode,
    WindowClass, CLIENT_MESSAGE_EVENT,
};
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;

struct Atoms {
    xdnd_aware: u32,
    xdnd_proxy: u32,
    xdnd_selection: u32,
    xdnd_enter: u32,
    xdnd_position: u32,
    xdnd_status: u32,
    xdnd_drop: u32,
    xdnd_leave: u32,
    xdnd_finished: u32,
    xdnd_action_copy: u32,
}

fn file_uris(paths: &[PathBuf]) -> String {
    use std::fmt::Write;
    let mut uris = String::new();
    for path in paths {
        uris.push_str("file://");
        for &b in path.as_os_str().as_bytes() {
            if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
                uris.push(b as char);
            } else {
                let _ = write!(uris, "%{b:02X}");
            }
        }
        uris.push_str("\r\n");
    }
    uris
}

// Ghostty's GTK file-list handler can acknowledge a drop without writing to the PTY.
// Offer quoted arguments via its text drop handler, without injecting any keystrokes.
fn terminal_path_arguments(paths: &[std::path::PathBuf]) -> Option<String> {
    let mut args = Vec::with_capacity(paths.len());
    for path in paths {
        let s = path.to_str()?;
        if s.chars().any(char::is_control) {
            return None;
        }
        args.push(format!("'{}'", s.replace('\'', "'\\''")));
    }
    Some(args.join(" "))
}

fn ghostty_target(conn: &RustConnection, window: u32) -> bool {
    conn.get_property(false, window, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 128)
        .ok()
        .and_then(|cookie| cookie.reply().ok())
        .is_some_and(|prop| {
            prop.value.split(|b| *b == 0).any(|s| {
                s.eq_ignore_ascii_case(b"com.mitchellh.ghostty")
                    || s.eq_ignore_ascii_case(b"ghostty")
            })
        })
}

fn xdnd_aware_version(conn: &RustConnection, win: u32, atoms: &Atoms) -> Option<(u32, u32)> {
    let aware = conn
        .get_property(false, win, atoms.xdnd_aware, AtomEnum::ANY, 0, 1)
        .ok()?
        .reply()
        .ok()?;
    let ver = aware.value32()?.next()?;
    if ver < 3 {
        return None;
    }
    let ver = ver.min(5);
    let proxy = conn
        .get_property(false, win, atoms.xdnd_proxy, AtomEnum::WINDOW, 0, 1)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().and_then(|mut v| v.next()))
        .filter(|&p| p != 0)
        .and_then(|p| {
            let back = conn
                .get_property(false, p, atoms.xdnd_proxy, AtomEnum::WINDOW, 0, 1)
                .ok()?
                .reply()
                .ok()?
                .value32()?
                .next()?;
            (back == p).then_some(p)
        })
        .unwrap_or(win);
    Some((proxy, ver))
}

fn find_xdnd_target(
    conn: &RustConnection,
    parent: u32,
    x: i32,
    y: i32,
    atoms: &Atoms,
) -> Option<(u32, u32, u32)> {
    let tree = conn.query_tree(parent).ok()?.reply().ok()?;
    for &child in tree.children.iter().rev() {
        let Ok(Ok(attrs)) = conn.get_window_attributes(child).map(|c| c.reply()) else {
            continue;
        };
        if attrs.map_state != MapState::VIEWABLE || attrs.class == WindowClass::INPUT_ONLY {
            continue;
        }
        let Ok(Ok(geom)) = conn.get_geometry(child).map(|c| c.reply()) else {
            continue;
        };
        let gx = geom.x as i32;
        let gy = geom.y as i32;
        let bw = geom.border_width as i32;
        let gw = geom.width as i32 + bw * 2;
        let gh = geom.height as i32 + bw * 2;
        if x < gx || y < gy || x >= gx + gw || y >= gy + gh {
            continue;
        }
        let local_x = x - gx - bw;
        let local_y = y - gy - bw;
        if let Some(deeper) = find_xdnd_target(conn, child, local_x, local_y, atoms) {
            return Some(deeper);
        }
        if let Some((proxy, ver)) = xdnd_aware_version(conn, child, atoms) {
            return Some((child, proxy, ver));
        }
        return None;
    }
    None
}

fn send_xdnd_msg(
    conn: &RustConnection,
    target: u32,
    proxy: u32,
    message_type: u32,
    data: [u32; 5],
) -> bool {
    let ev = ClientMessageEvent {
        response_type: CLIENT_MESSAGE_EVENT,
        format: 32,
        sequence: 0,
        window: target,
        type_: message_type,
        data: data.into(),
    };
    conn.send_event(false, proxy, EventMask::NO_EVENT, ev)
        .is_ok()
        && conn.flush().is_ok()
}

/// Each drop owns a fresh X selection and source window; disconnect cleans up both.
pub fn drop_files(display: Option<&str>, paths: &[PathBuf], x: i32, y: i32) -> Option<bool> {
    let (conn, screen) = RustConnection::connect(display).ok()?;
    let root = conn.setup().roots[screen].root;
    let atom = |name: &str| {
        Some(
            conn.intern_atom(false, name.as_bytes())
                .ok()?
                .reply()
                .ok()?
                .atom,
        )
    };
    let atoms = Atoms {
        xdnd_aware: atom("XdndAware")?,
        xdnd_proxy: atom("XdndProxy")?,
        xdnd_selection: atom("XdndSelection")?,
        xdnd_enter: atom("XdndEnter")?,
        xdnd_position: atom("XdndPosition")?,
        xdnd_status: atom("XdndStatus")?,
        xdnd_drop: atom("XdndDrop")?,
        xdnd_leave: atom("XdndLeave")?,
        xdnd_finished: atom("XdndFinished")?,
        xdnd_action_copy: atom("XdndActionCopy")?,
    };
    log::debug!("Looking up XDnd target at {x},{y}");
    let (target, proxy, version) = find_xdnd_target(&conn, root, x, y, &atoms)?;
    log::debug!("XDnd target={target} proxy={proxy} version={version} at {x},{y}");
    // GTK uses the pointer location to select a drop widget inside the window.
    conn.warp_pointer(x11rb::NONE, root, 0, 0, 0, 0, x as i16, y as i16)
        .ok()?
        .check()
        .ok()?;
    let (types, payload) = if ghostty_target(&conn, target) {
        (
            [
                atom("text/plain;charset=utf-8")?,
                atom("UTF8_STRING")?,
                atom("text/plain")?,
            ],
            terminal_path_arguments(paths)?,
        )
    } else {
        ([atom("text/uri-list")?, 0, 0], file_uris(paths))
    };
    let source = conn.generate_id().ok()?;
    conn.create_window(
        0,
        source,
        root,
        0,
        0,
        1,
        1,
        0,
        WindowClass::INPUT_ONLY,
        0,
        &xproto::CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE),
    )
    .ok()?
    .check()
    .ok()?;
    // Get a server timestamp from a property event for toolkits that require one.
    conn.change_property8(
        PropMode::REPLACE,
        source,
        atoms.xdnd_selection,
        AtomEnum::STRING,
        &[],
    )
    .ok()?
    .check()
    .ok()?;
    let deadline = Instant::now() + Duration::from_millis(150);
    let time = 'timestamp: loop {
        if Instant::now() >= deadline {
            return None;
        }
        match conn.poll_for_event().ok()? {
            Some(Event::PropertyNotify(e)) if e.window == source => break 'timestamp e.time,
            Some(_) => {}
            None => wait_for_event(&conn),
        }
    };
    conn.set_selection_owner(source, atoms.xdnd_selection, time)
        .ok()?
        .check()
        .ok()?;
    send_xdnd_msg(
        &conn,
        target,
        proxy,
        atoms.xdnd_enter,
        [source, version << 24, types[0], types[1], types[2]],
    )
    .then_some(())?;
    let coords = (x as u32) << 16 | (y as u32 & 0xffff);
    let position = [source, 0, coords, time, atoms.xdnd_action_copy];
    let targets_atom = atom("TARGETS")?;
    let wait = |message, timeout| {
        let deadline = Instant::now() + Duration::from_millis(timeout);
        while Instant::now() < deadline {
            match conn.poll_for_event().ok()? {
                Some(Event::ClientMessage(e)) if e.type_ == message && e.window == source => {
                    let data = e.data.as_data32();
                    log::debug!("XDnd reply {message}: {data:?}");
                    if data[0] == target || data[0] == proxy {
                        return Some(data[1] & 1 != 0);
                    }
                }
                Some(Event::SelectionRequest(e)) if e.selection == atoms.xdnd_selection => {
                    log::debug!("XDnd selection request target={}", e.target);
                    let prop = if e.property == 0 {
                        e.target
                    } else {
                        e.property
                    };
                    let ok = if e.target == targets_atom {
                        let offered = types.into_iter().filter(|&t| t != 0).collect::<Vec<_>>();
                        conn.change_property32(
                            PropMode::REPLACE,
                            e.requestor,
                            prop,
                            AtomEnum::ATOM,
                            &offered,
                        )
                        .is_ok()
                    } else {
                        e.target != 0
                            && types.contains(&e.target)
                            && conn
                                .change_property8(
                                    PropMode::REPLACE,
                                    e.requestor,
                                    prop,
                                    e.target,
                                    payload.as_bytes(),
                                )
                                .is_ok()
                    };
                    let _ = conn.send_event(
                        false,
                        e.requestor,
                        EventMask::NO_EVENT,
                        xproto::SelectionNotifyEvent {
                            response_type: xproto::SELECTION_NOTIFY_EVENT,
                            sequence: 0,
                            time: e.time,
                            requestor: e.requestor,
                            selection: e.selection,
                            target: e.target,
                            property: if ok { prop } else { 0 },
                        },
                    );
                    conn.flush().ok()?;
                }
                Some(_) => {}
                None => wait_for_event(&conn),
            }
        }
        None
    };
    // Chromium/Electron can reject the first position while evaluating dragover.
    for _ in 0..5 {
        if !send_xdnd_msg(&conn, target, proxy, atoms.xdnd_position, position) {
            break;
        }
        if wait(atoms.xdnd_status, 100) == Some(true) {
            send_xdnd_msg(
                &conn,
                target,
                proxy,
                atoms.xdnd_drop,
                [source, 0, time, 0, 0],
            )
            .then_some(())?;
            return wait(atoms.xdnd_finished, 1500).map(|accepted| version < 5 || accepted);
        }
    }
    let _ = send_xdnd_msg(&conn, target, proxy, atoms.xdnd_leave, [source, 0, 0, 0, 0]);
    Some(false)
}

fn wait_for_event(conn: &RustConnection) {
    let _ = poll(
        &mut [PollFd::new(conn.stream().as_fd(), PollFlags::POLLIN)],
        15u16,
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_file_uri_bytes() {
        use std::ffi::OsStr;
        assert_eq!(
            file_uris(&[
                PathBuf::from(OsStr::from_bytes(b"/uploads/A #%.png")),
                PathBuf::from(OsStr::from_bytes(b"/uploads/\xff.txt"))
            ]),
            "file:///uploads/A%20%23%25.png\r\nfile:///uploads/%FF.txt\r\n"
        );
    }

    #[test]
    fn quotes_terminal_arguments_and_refuses_control_characters() {
        assert_eq!(
            terminal_path_arguments(&["/uploads/Jane's $shot".into()]).as_deref(),
            Some("'/uploads/Jane'\\''s $shot'")
        );
        assert_eq!(
            terminal_path_arguments(&["/uploads/line\nbreak".into()]),
            None
        );
    }
}
