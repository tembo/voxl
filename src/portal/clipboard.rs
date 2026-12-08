//! Two-way clipboard sync on a Wayland desktop: the portal backend of desktop.rs.
//!
//! This speaks the ext-data-control-v1 protocol to the compositor on its own Wayland
//! connection rather than going through the Clipboard portal: data control needs no
//! focus and no consent dialog, sees every selection change (Wayland and XWayland apps
//! alike) as it happens, and doesn't depend on the RemoteDesktop session. KWin offers it from Plasma 6.3; wlroots compositors and others do
//! too. Without it, spawn fails and voxl runs without clipboard sync.
//!
//! As desktop_x11.rs does on X11:
//! - Desktop -> viewers (`mode.to_client`): every new CLIPBOARD selection (not the one
//!   there when voxl starts, nor one voxl set) is read without blocking, text if
//!   offered, else a PNG image, and sent to clients by `desktop::publish`.
//! - Viewers -> desktop (`mode.to_server`): `ClipboardHandle::set_blocking` makes voxl
//!   the selection's owner, offering the content under the MIME types apps ask for
//!   (XWayland apps get UTF8_STRING etc. or image/png through KWin's bridge), and
//!   returns once the compositor has applied it (a sync round trip; at most 300 ms, as
//!   on X11). Pastes are answered from the event loop, without blocking it.
//!
//! voxl's own selections carry an extra MIME type, `MARKER`, which is how the watcher
//! tells them from other apps' (X11 compares the owner window). When voxl exits, the
//! compositor drops its selection with the connection, so no paste waits on it.

use crate::desktop::{hash, publish, ClipContent, ClipboardMode, MAX_IMAGE};
use crate::hub::Hub;
use bytes::Bytes;
use nix::errno::Errno;
use nix::fcntl::{fcntl, FcntlArg, OFlag};
use nix::poll::{poll, PollFd, PollFlags};
use nix::unistd::{pipe2, read, write};
use parking_lot::Mutex;
use std::os::fd::{AsFd, OwnedFd};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};
use wayland_client::backend::WaylandError;
use wayland_client::globals::{registry_queue_init, GlobalListContents};
use wayland_client::protocol::{wl_callback, wl_registry, wl_seat};
use wayland_client::{event_created_child, Connection, Dispatch, EventQueue, Proxy, QueueHandle};
use wayland_protocols::ext::data_control::v1::client::{
    ext_data_control_device_v1::{self as device, ExtDataControlDeviceV1},
    ext_data_control_manager_v1::{self as manager, ExtDataControlManagerV1},
    ext_data_control_offer_v1::{self as offer, ExtDataControlOfferV1},
    ext_data_control_source_v1::{self as source, ExtDataControlSourceV1},
};

/// Largest text read from the desktop clipboard.
const MAX_TEXT: usize = 32 << 20;
/// Offered with voxl's own selections, so the watcher skips them.
const MARKER: &str = "application/x-voxl-clipboard";
/// What text from viewers is offered as (wl-copy's list): Wayland apps ask for the
/// first two, XWayland's bridge and some toolkits for the X names.
const TEXT_TYPES: [&str; 5] = [
    "text/plain;charset=utf-8",
    "text/plain",
    "UTF8_STRING",
    "STRING",
    "TEXT",
];
/// A transfer from or to an app that stalls this long is dropped.
const READ_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);

type SetRequest = (ClipContent, mpsc::SyncSender<()>);

/// Sets the desktop's selection and returns once the compositor has applied it, so
/// a paste shortcut injected right afterwards sees the new contents.
#[derive(Clone)]
pub struct ClipboardHandle {
    /// None when viewers may not set the desktop's clipboard (`--enable-clipboard
    /// out` or false).
    tx: Option<mpsc::Sender<SetRequest>>,
    wake_w: Option<Arc<OwnedFd>>,
}

impl ClipboardHandle {
    pub fn set_blocking(&self, content: ClipContent) {
        let (Some(tx), Some(wake_w)) = (&self.tx, &self.wake_w) else {
            return;
        };
        let (done_tx, done_rx) = mpsc::sync_channel(1);
        if tx.send((content, done_tx)).is_ok() {
            let _ = write(&**wake_w, &[1u8]);
            let _ = done_rx.recv_timeout(Duration::from_millis(300));
        }
    }
}

/// The MIME types an offer lists.
#[derive(Default)]
struct OfferData(Mutex<Vec<String>>);

/// What one of voxl's selections serves.
struct SourceData(Bytes);

/// Answers `set_blocking` when the round trip after `set_selection` completes.
struct SyncDone(Mutex<Option<mpsc::SyncSender<()>>>);

/// The desktop's selection, being read.
struct Reading {
    fd: OwnedFd,
    png: bool,
    buf: Vec<u8>,
    deadline: Instant,
}

/// One of voxl's selections, being pasted by an app.
struct Writing {
    fd: OwnedFd,
    data: Bytes,
    pos: usize,
    deadline: Instant,
}

struct State {
    hub: Arc<Hub>,
    to_client: bool,
    to_server: bool,
    conn: Connection,
    qh: QueueHandle<State>,
    manager: Option<ExtDataControlManagerV1>,
    device: Option<ExtDataControlDeviceV1>,
    /// The current selection's offer (destroyed when the next one comes).
    offer: Option<ExtDataControlOfferV1>,
    /// The first selection event describes what was there before voxl; X11 only
    /// reports changes, so it is skipped.
    initial: bool,
    /// voxl's current selection, until another app takes over.
    source: Option<ExtDataControlSourceV1>,
    reading: Option<Reading>,
    writes: Vec<Writing>,
    last_image: Option<u64>,
    /// Set when the compositor ends the data device.
    finished: bool,
}

pub fn spawn(hub: Arc<Hub>, mode: ClipboardMode) -> Result<ClipboardHandle, String> {
    if !mode.to_client && !mode.to_server {
        return Ok(ClipboardHandle {
            tx: None,
            wake_w: None,
        });
    }
    let conn = Connection::connect_to_env()
        .map_err(|e| format!("clipboard: no Wayland compositor to talk to: {e}"))?;
    let (globals, mut queue) = registry_queue_init::<State>(&conn)
        .map_err(|e| format!("clipboard: Wayland registry: {e}"))?;
    let qh = queue.handle();
    let manager: ExtDataControlManagerV1 = globals.bind(&qh, 1..=1, ()).map_err(|e| {
        format!(
            "clipboard: the compositor doesn't offer ext_data_control_manager_v1 \
             (KWin has it from Plasma 6.3): {e}"
        )
    })?;
    let seat: wl_seat::WlSeat = globals
        .bind(&qh, 1..=1, ())
        .map_err(|e| format!("clipboard: no Wayland seat: {e}"))?;
    let device = manager.get_data_device(&seat, &qh, ());
    let mut state = State {
        hub,
        to_client: mode.to_client,
        to_server: mode.to_server,
        conn: conn.clone(),
        qh,
        manager: Some(manager),
        device: Some(device),
        offer: None,
        initial: true,
        source: None,
        reading: None,
        writes: Vec::new(),
        last_image: None,
        finished: false,
    };
    // Takes the initial selection event, and fails here if data control is refused.
    queue
        .roundtrip(&mut state)
        .map_err(|e| format!("clipboard: Wayland data control: {e}"))?;
    state.initial = false;
    if state.finished {
        return Err("clipboard: the compositor ended the data control device".into());
    }
    let (tx, rx) = mpsc::channel::<SetRequest>();
    let (wake_r, wake_w) =
        pipe2(OFlag::O_NONBLOCK | OFlag::O_CLOEXEC).map_err(|e| e.to_string())?;
    let wake_w = Arc::new(wake_w);
    // The worker keeps a write end of its own: the pipe stays open (no POLLHUP)
    // whenever the handles go away, which they do at once without input (--read-only)
    // or when input fails to start, while desktop copies still go to viewers.
    let wake = Wake {
        r: wake_r,
        _w: wake_w.clone(),
    };
    std::thread::Builder::new()
        .name("clipboard".into())
        .spawn(move || run(queue, state, rx, wake))
        .map_err(|e| e.to_string())?;
    Ok(ClipboardHandle {
        tx: mode.to_server.then_some(tx),
        wake_w: Some(wake_w),
    })
}

/// The worker's wake pipe: `set_blocking` writes a byte after queueing a request.
struct Wake {
    r: OwnedFd,
    _w: Arc<OwnedFd>,
}

fn run(mut queue: EventQueue<State>, mut st: State, rx: mpsc::Receiver<SetRequest>, wake: Wake) {
    let wake_r = &wake.r;
    let conn = st.conn.clone();
    loop {
        let mut drain = [0u8; 64];
        while matches!(read(wake_r, &mut drain), Ok(n) if n > 0) {}
        while let Ok((content, done)) = rx.try_recv() {
            st.set(content, done);
        }
        if let Err(e) = queue.dispatch_pending(&mut st) {
            log::error!("clipboard: Wayland connection: {e}");
            return;
        }
        if st.finished {
            log::error!("clipboard: the compositor ended the data control device");
            return;
        }
        let flush_blocked = match conn.flush() {
            Ok(()) => false,
            Err(WaylandError::Io(e)) if e.kind() == std::io::ErrorKind::WouldBlock => true,
            Err(e) => {
                log::error!("clipboard: Wayland connection: {e}");
                return;
            }
        };
        let Some(guard) = queue.prepare_read() else {
            continue;
        };
        let now = Instant::now();
        let next = st
            .reading
            .iter()
            .map(|r| r.deadline)
            .chain(st.writes.iter().map(|w| w.deadline))
            .min()
            .map_or(1000, |d| {
                d.saturating_duration_since(now).as_millis().clamp(1, 1000) as u16
            });
        let (wl_ready, read_ready, write_ready) = {
            let mut wl_flags = PollFlags::POLLIN;
            if flush_blocked {
                wl_flags |= PollFlags::POLLOUT;
            }
            let mut fds = vec![
                PollFd::new(guard.connection_fd(), wl_flags),
                PollFd::new(wake_r.as_fd(), PollFlags::POLLIN),
            ];
            if let Some(r) = &st.reading {
                fds.push(PollFd::new(r.fd.as_fd(), PollFlags::POLLIN));
            }
            for w in &st.writes {
                fds.push(PollFd::new(w.fd.as_fd(), PollFlags::POLLOUT));
            }
            if let Err(e) = poll(&mut fds, next) {
                if e != Errno::EINTR {
                    log::error!("clipboard: poll: {e}");
                    return;
                }
            }
            // Only readable counts for the wake pipe; anything else on it (it can't
            // hang up while this end holds a writer) would make every poll return at
            // once.
            if fds[1]
                .revents()
                .is_some_and(|r| r.intersects(!PollFlags::POLLIN))
            {
                log::error!("clipboard: the wake pipe failed");
                return;
            }
            let ready = |p: &PollFd| p.revents().is_some_and(|r| !r.is_empty());
            let read_ready = st.reading.is_some() && ready(&fds[2]);
            let base = 2 + usize::from(st.reading.is_some());
            let write_ready: Vec<bool> = fds[base..].iter().map(ready).collect();
            (ready(&fds[0]), read_ready, write_ready)
        };
        if wl_ready {
            match guard.read() {
                Ok(_) => {}
                Err(WaylandError::Io(e)) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(e) => {
                    log::error!("clipboard: Wayland connection: {e}");
                    return;
                }
            }
        } else {
            drop(guard);
        }
        if read_ready {
            st.pump_read();
        }
        let mut i = 0;
        st.writes.retain_mut(|w| {
            let ready = write_ready.get(i).copied().unwrap_or(false);
            i += 1;
            !ready || pump_write(w)
        });
        let now = Instant::now();
        if st.reading.as_ref().is_some_and(|r| r.deadline <= now) {
            log::debug!("clipboard: the app owning the selection didn't send it in time");
            st.reading = None;
        }
        st.writes.retain(|w| w.deadline > now);
    }
}

impl State {
    /// A viewer's clipboard becomes the desktop's selection.
    fn set(&mut self, content: ClipContent, done: mpsc::SyncSender<()>) {
        let (Some(manager), Some(device), true) = (&self.manager, &self.device, self.to_server)
        else {
            let _ = done.send(());
            return;
        };
        let (types, data): (&[&str], Bytes) = match content {
            ClipContent::Text(t) => {
                *self.hub.last_clipboard.lock() = Some(t.clone());
                (&TEXT_TYPES, Bytes::from(t.into_bytes()))
            }
            ClipContent::Image(png) => {
                self.last_image = Some(hash(&png));
                (&["image/png"], Bytes::from(png))
            }
        };
        let src = manager.create_data_source(&self.qh, SourceData(data));
        for t in types {
            src.offer(t.to_string());
        }
        src.offer(MARKER.into());
        device.set_selection(Some(&src));
        if let Some(old) = self.source.replace(src) {
            old.destroy();
        }
        // In effect once the compositor answers a sync sent after it.
        self.conn
            .display()
            .sync(&self.qh, SyncDone(Mutex::new(Some(done))));
    }

    /// The desktop has a new selection: read it unless voxl set it.
    fn selection(&mut self, o: Option<ExtDataControlOfferV1>) {
        if let Some(old) = self.offer.take() {
            old.destroy();
        }
        // A newer selection replaces whatever was being read.
        self.reading = None;
        let Some(o) = o else { return };
        let types = o
            .data::<OfferData>()
            .map(|d| d.0.lock().clone())
            .unwrap_or_default();
        if self.to_client && !self.initial && !types.iter().any(|t| t == MARKER) {
            if let Some((mime, png)) = choose(&types) {
                self.receive(&o, mime, png);
            }
        }
        self.offer = Some(o);
    }

    fn receive(&mut self, o: &ExtDataControlOfferV1, mime: &str, png: bool) {
        // Only the end voxl reads is non-blocking; the app writes as it likes.
        let Ok((r, w)) = pipe2(OFlag::O_CLOEXEC) else {
            return;
        };
        if fcntl(&r, FcntlArg::F_SETFL(OFlag::O_NONBLOCK)).is_err() {
            return;
        }
        o.receive(mime.to_string(), w.as_fd());
        let _ = self.conn.flush();
        drop(w);
        self.reading = Some(Reading {
            fd: r,
            png,
            buf: Vec::new(),
            deadline: Instant::now() + READ_TIMEOUT,
        });
    }

    fn pump_read(&mut self) {
        let Some(r) = &mut self.reading else { return };
        let max = if r.png { MAX_IMAGE } else { MAX_TEXT };
        let mut chunk = vec![0u8; 64 << 10];
        loop {
            match read(&r.fd, &mut chunk) {
                Ok(0) => {
                    let r = self.reading.take().unwrap();
                    publish(&self.hub, r.png, r.buf, &mut self.last_image);
                    return;
                }
                Ok(n) => {
                    if r.buf.len() + n > max {
                        log::info!(
                            "clipboard: desktop selection over {} MiB, not sent to viewers",
                            max >> 20
                        );
                        self.reading = None;
                        return;
                    }
                    r.buf.extend_from_slice(&chunk[..n]);
                }
                Err(Errno::EINTR) => {}
                Err(Errno::EAGAIN) => return,
                Err(_) => {
                    self.reading = None;
                    return;
                }
            }
        }
    }
}

/// Writes what the pipe takes; false once the transfer is over.
fn pump_write(w: &mut Writing) -> bool {
    while w.pos < w.data.len() {
        match write(&w.fd, &w.data[w.pos..]) {
            Ok(n) => w.pos += n,
            Err(Errno::EINTR) => {}
            Err(Errno::EAGAIN) => return true,
            // The app stopped reading (EPIPE) or the fd is unusable.
            Err(_) => return false,
        }
    }
    false
}

/// Of what an offer lists, what voxl reads: UTF-8 text, else a PNG, else other text
/// (as on X11: rich text copies carry both, and text wins). The flag means PNG.
fn choose(types: &[String]) -> Option<(&str, bool)> {
    let find = |want: &str| {
        types
            .iter()
            .find(|t| t.eq_ignore_ascii_case(want))
            .map(String::as_str)
    };
    ["text/plain;charset=utf-8", "UTF8_STRING"]
        .into_iter()
        .find_map(|t| find(t).map(|m| (m, false)))
        .or_else(|| find("image/png").map(|m| (m, true)))
        .or_else(|| {
            ["text/plain", "STRING", "TEXT"]
                .into_iter()
                .find_map(|t| find(t).map(|m| (m, false)))
        })
}

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &wl_registry::WlRegistry,
        _: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<wl_seat::WlSeat, ()> for State {
    fn event(
        _: &mut Self,
        _: &wl_seat::WlSeat,
        _: wl_seat::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<ExtDataControlManagerV1, ()> for State {
    fn event(
        _: &mut Self,
        _: &ExtDataControlManagerV1,
        _: manager::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<ExtDataControlDeviceV1, ()> for State {
    fn event(
        st: &mut Self,
        _: &ExtDataControlDeviceV1,
        ev: device::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match ev {
            device::Event::Selection { id } => st.selection(id),
            // Only CLIPBOARD is synced, as on X11.
            device::Event::PrimarySelection { id: Some(o) } => o.destroy(),
            device::Event::Finished => {
                st.finished = true;
                st.reading = None;
                if let Some(o) = st.offer.take() {
                    o.destroy();
                }
                if let Some(s) = st.source.take() {
                    s.destroy();
                }
                if let Some(d) = st.device.take() {
                    d.destroy();
                }
                if let Some(m) = st.manager.take() {
                    m.destroy();
                }
            }
            _ => {}
        }
    }

    event_created_child!(State, ExtDataControlDeviceV1, [
        device::EVT_DATA_OFFER_OPCODE => (ExtDataControlOfferV1, OfferData::default()),
    ]);
}

impl Dispatch<ExtDataControlOfferV1, OfferData> for State {
    fn event(
        _: &mut Self,
        _: &ExtDataControlOfferV1,
        ev: offer::Event,
        data: &OfferData,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let offer::Event::Offer { mime_type } = ev {
            data.0.lock().push(mime_type);
        }
    }
}

impl Dispatch<ExtDataControlSourceV1, SourceData> for State {
    fn event(
        st: &mut Self,
        src: &ExtDataControlSourceV1,
        ev: source::Event,
        data: &SourceData,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match ev {
            source::Event::Send { mime_type, fd } => {
                // The marker is only a tag; closing the fd sends it empty.
                if mime_type == MARKER || fcntl(&fd, FcntlArg::F_SETFL(OFlag::O_NONBLOCK)).is_err()
                {
                    return;
                }
                let mut w = Writing {
                    fd,
                    data: data.0.clone(),
                    pos: 0,
                    deadline: Instant::now() + WRITE_TIMEOUT,
                };
                if pump_write(&mut w) {
                    st.writes.push(w);
                }
            }
            source::Event::Cancelled => {
                // Another app owns the selection now.
                if st.source.as_ref() == Some(src) {
                    st.source = None;
                }
                src.destroy();
            }
            _ => {}
        }
    }
}

impl Dispatch<wl_callback::WlCallback, SyncDone> for State {
    fn event(
        _: &mut Self,
        _: &wl_callback::WlCallback,
        ev: wl_callback::Event,
        data: &SyncDone,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_callback::Event::Done { .. } = ev {
            if let Some(done) = data.0.lock().take() {
                let _ = done.send(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::choose;

    fn types(t: &[&str]) -> Vec<String> {
        t.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn text_wins_over_images_then_other_text() {
        let rich = types(&["text/html", "image/png", "text/plain;charset=utf-8"]);
        assert_eq!(choose(&rich), Some(("text/plain;charset=utf-8", false)));
        let x11 = types(&["TARGETS", "UTF8_STRING", "STRING"]);
        assert_eq!(choose(&x11), Some(("UTF8_STRING", false)));
        let img = types(&["image/png", "text/plain", "image/jpeg"]);
        assert_eq!(choose(&img), Some(("image/png", true)));
        let plain = types(&["text/plain", "STRING"]);
        assert_eq!(choose(&plain), Some(("text/plain", false)));
        let upper = types(&["text/plain;charset=UTF-8"]);
        assert_eq!(choose(&upper), Some(("text/plain;charset=UTF-8", false)));
        assert_eq!(choose(&types(&["image/jpeg", "text/uri-list"])), None);
        assert_eq!(choose(&[]), None);
    }

    /// Against the running compositor, with wl-clipboard's wl-copy/wl-paste standing in
    /// for desktop apps. It replaces the session's clipboard, so it only runs on request:
    /// `cargo test live_wayland_clipboard -- --ignored`.
    #[test]
    #[ignore]
    fn live_wayland_clipboard() {
        use crate::desktop::{ClipContent, ClipboardMode};
        use crate::hub::{Hub, Out};
        use std::process::Command;
        use std::time::Duration;

        let paste = |mime: &str| {
            let o = Command::new("wl-paste")
                .args(["--no-newline", "--type", mime])
                .output()
                .unwrap();
            assert!(o.status.success(), "wl-paste -t {mime}");
            o.stdout
        };
        let hub = Hub::new();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let _client = hub.add_client(tx);
        let mode = ClipboardMode {
            to_server: true,
            to_client: true,
        };
        let clip = super::spawn(hub.clone(), mode).unwrap();
        let mut drain = |wait: u64| {
            std::thread::sleep(Duration::from_millis(wait));
            let mut got = Vec::new();
            while let Ok(m) = rx.try_recv() {
                match m {
                    Out::Text(t) if t.contains("\"clip\"") => got.push(t.into_bytes()),
                    Out::Bin(b) if b.first() == Some(&0x04) => got.push(b.to_vec()),
                    _ => {}
                }
            }
            got
        };

        // Viewer -> desktop: readable as soon as set_blocking returns, and not echoed.
        let text = "voxltest viewer text \u{e9}\u{1f600}";
        clip.set_blocking(ClipContent::Text(text.into()));
        assert_eq!(paste("text/plain;charset=utf-8"), text.as_bytes());
        assert_eq!(paste("UTF8_STRING"), text.as_bytes());
        let png = b"\x89PNG\r\n\x1a\nnot really a png, voxltest".to_vec();
        clip.set_blocking(ClipContent::Image(png.clone()));
        assert_eq!(paste("image/png"), png);
        assert!(drain(300).is_empty(), "voxl's own selection came back");

        // Desktop -> viewer.
        let copy = |args: &[&str]| {
            // wl-copy forks a server that keeps the selection: not on our stdout.
            let s = Command::new("wl-copy")
                .args(args)
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status();
            assert!(s.unwrap().success());
        };
        copy(&["voxltest desktop text"]);
        let got = drain(500);
        assert_eq!(got.len(), 1);
        let msg: serde_json::Value = serde_json::from_slice(&got[0]).unwrap();
        assert_eq!(
            msg,
            serde_json::json!({"t": "clip", "d": "voxltest desktop text"})
        );
        // The same text again isn't resent.
        copy(&["voxltest desktop text"]);
        assert!(drain(500).is_empty());
    }
}
