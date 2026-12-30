//! The server's side of `voxl pair` (docs/pairing.md has the protocol): gives another
//! machine a device key once someone types the code it shows into this machine's terminal.
//!
//! A [`Window`] exists only while a `voxl pair` command holds the control channel open,
//! for at most [`OPEN_FOR`]. Without one, [`check`] passes requests on untouched, so the
//! endpoints answer like any unknown path. With one, they're the only thing voxl answers
//! without signing in, besides the page's assets.
//!
//! The code never leaves this process: the client works it out for itself, and the
//! terminal sends what was typed to be compared here. A key is stored (hashed) only when
//! the client shows that it has it, so one that got lost on the way never worked.

use crate::devices::{clean_name, new_key, random, Device, Store};
use crate::login::{same, OverTls};
use crate::mdns;
use crate::tls::sha256;
use axum::body::Body;
use axum::extract::{ConnectInfo, Request, State};
use axum::http::{header, Method, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

/// How long one `voxl pair` accepts requests.
pub const OPEN_FOR: Duration = Duration::from_secs(300);
fn open_for() -> Duration {
    // tests/pair.py doesn't wait that long. Not in release builds.
    #[cfg(debug_assertions)]
    if let Some(s) = std::env::var("VOXL_TEST_PAIR_SECONDS")
        .ok()
        .and_then(|s| s.parse().ok())
    {
        return Duration::from_secs(s).min(OPEN_FOR);
    }
    OPEN_FOR
}

/// Wrong codes before pairing closes.
const MAX_WRONG: u32 = 3;
/// Requests before pairing closes. Someone in the middle learns the code this voxl expects
/// as soon as it has the server's nonce, so it could start over until that code happens to
/// be the one the Mac shows. Each try has a chance of one in a million.
const MAX_REQUESTS: u32 = 10;
/// How long a client has to reveal its nonce.
const REVEAL_WITHIN: Duration = Duration::from_secs(10);
/// How long a request waits for its code to be typed.
const TYPE_WITHIN: Duration = Duration::from_secs(120);
/// How long a client may go without asking for the result.
const SILENT_FOR: Duration = Duration::from_secs(15);
/// How long an approved client has to collect its key and confirm it.
const COLLECT_WITHIN: Duration = Duration::from_secs(30);

/// How long putting the key's new devices file in place may take before the terminal is told
/// that the outcome is unconfirmed. It normally takes milliseconds, and on Windows up to half
/// a second if something else has the file open. As long as others wait for the file's lock.
/// Approximate: it's applied when something next looks, several times a second. If the file is
/// in place by then after all, the terminal says so, which is true.
const COMMIT_WITHIN: Duration = Duration::from_secs(5);
/// How long voxl puts off exiting to finish that and tell the terminal. Short, as whatever
/// stops voxl may kill it if it takes long.
const EXIT_WITHIN: Duration = Duration::from_secs(2);

const MAX_BODY: usize = 2048;
const BODY_WITHIN: Duration = Duration::from_secs(5);
const MAX_NAME_BYTES: usize = 256;

const COMMIT_LABEL: &[u8] = b"voxl-pair-commit-v1\0";
const CODE_LABEL: &[u8] = b"voxl-pair-code-v1\0";

/// What the client sends first: binds it to a nonce without showing it.
fn commitment(client_nonce: &[u8; 32]) -> [u8; 32] {
    sha256(&[COMMIT_LABEL, client_nonce].concat())
}

/// The six digits. Everything before the name has a fixed length and the name's length
/// is written out, so two different inputs never encode the same.
fn code(cert: &[u8; 32], client_nonce: &[u8; 32], server_nonce: &[u8; 32], name: &str) -> String {
    let len = (name.len() as u32).to_be_bytes();
    let digest = sha256(
        &[
            CODE_LABEL,
            cert,
            client_nonce,
            server_nonce,
            &len,
            name.as_bytes(),
        ]
        .concat(),
    );
    let n = u64::from_be_bytes(digest[..8].try_into().expect("8 bytes"));
    format!("{:06}", n % 1_000_000)
}

fn unhex(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 || !s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
        return None;
    }
    let mut out = [0; 32];
    for (i, b) in out.iter_mut().enumerate() {
        *b = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(out)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// What the terminal gets to know.
#[derive(Debug, PartialEq)]
pub enum Event {
    /// A client revealed its nonce: ask for its code. The number names this request.
    Request {
        number: u32,
        name: String,
    },
    /// The request the terminal was asked about, or approved, is over.
    Gone {
        why: &'static str,
    },
    /// The code was wrong, and how many more may be.
    Wrong {
        left: u32,
    },
    Paired {
        id: String,
        name: String,
    },
    Closed {
        why: String,
    },
    /// Storing the key failed at a point where it may work all the same.
    Unconfirmed {
        why: String,
    },
}

/// Why a client is turned down.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Fail {
    /// Pairing isn't open.
    Closed,
    /// Another client's request is being handled.
    Busy,
    /// Not (or no longer) the current request, and why it ended if that's known.
    Over(&'static str),
    BadRequest,
    /// voxl's own fault, such as not being able to store the device.
    Internal,
    /// Ends pairing.
    TooMany,
}

enum Stage {
    /// Has the server's nonce; hasn't revealed its own.
    Committed {
        commitment: [u8; 32],
        server_nonce: [u8; 32],
    },
    /// Shows the code; nobody has typed it yet.
    Waiting {
        client_nonce: [u8; 32],
        code: String,
        seen: Instant,
    },
    /// The code was right. The key exists only here until the client confirms it.
    Approved { key: String },
    /// The key's new devices file is being written, beside the one in use.
    Storing,
    /// That file is replacing the one in use, so it's too late to cancel: pairing now ends
    /// with [`Pairing::confirm`] and nothing else, which always says how.
    Committing,
}

struct Current {
    id: String,
    number: u32,
    name: String,
    since: Instant,
    stage: Stage,
}

/// One `voxl pair`. Time is passed in, so tests can move it.
struct Window {
    serial: u64,
    until: Instant,
    cert: [u8; 32],
    requests: u32,
    wrong: u32,
    current: Option<Current>,
    /// Requests that ended, and why, for the client's next question. At most MAX_REQUESTS.
    over: Vec<(String, &'static str)>,
    events: mpsc::UnboundedSender<Event>,
}

impl Window {
    fn new(serial: u64, cert: [u8; 32], until: Instant) -> (Self, mpsc::UnboundedReceiver<Event>) {
        let (events, received) = mpsc::unbounded_channel();
        let window = Window {
            serial,
            until,
            cert,
            requests: 0,
            wrong: 0,
            current: None,
            over: Vec::new(),
            events,
        };
        (window, received)
    }

    fn end_request(&mut self, why: &'static str) {
        if let Some(c) = self.current.take() {
            self.over.push((c.id, why));
        }
    }

    fn committing(&self) -> bool {
        self.current
            .as_ref()
            .is_some_and(|c| matches!(c.stage, Stage::Committing))
    }

    /// Ends what has run out of time. Returns why the window itself is over, if it is.
    fn tick(&mut self, now: Instant) -> Option<&'static str> {
        // Pairing::tick limits this.
        if self.committing() {
            return None;
        }
        if now >= self.until {
            return Some("time's up");
        }
        let c = self.current.as_ref()?;
        let age = now.saturating_duration_since(c.since);
        let gone = match &c.stage {
            // The terminal never heard of it.
            Stage::Committed { .. } if age >= REVEAL_WITHIN => None,
            Stage::Waiting { seen, .. } if now.saturating_duration_since(*seen) >= SILENT_FOR => {
                Some("it stopped responding")
            }
            Stage::Waiting { .. } if age >= TYPE_WITHIN => Some("it waited too long for its code"),
            Stage::Approved { .. } if age >= COLLECT_WITHIN => Some("it didn't collect its key"),
            _ => return None,
        };
        self.end_request("timed_out");
        if let Some(why) = gone {
            let _ = self.events.send(Event::Gone { why });
        }
        None
    }

    /// The current request, if that's the one with this ID.
    fn request(&mut self, id: &str) -> Result<&mut Current, Fail> {
        match &mut self.current {
            Some(c) if same(&c.id, id) => Ok(c),
            _ => Err(match self.over.iter().find(|(over, _)| same(over, id)) {
                Some((_, "internal")) => Fail::Internal,
                Some((_, why)) => Fail::Over(why),
                None => Fail::Over("unknown_pairing"),
            }),
        }
    }

    /// Takes a client's commitment. Returns its request's ID and the server's nonce.
    fn start(
        &mut self,
        now: Instant,
        name: &str,
        commitment: [u8; 32],
    ) -> Result<(String, [u8; 32]), Fail> {
        if name.is_empty() || name.len() > MAX_NAME_BYTES {
            return Err(Fail::BadRequest);
        }
        if self.current.is_some() {
            return Err(Fail::Busy);
        }
        if self.requests == MAX_REQUESTS {
            return Err(Fail::TooMany);
        }
        let id = hex(&random::<16>().map_err(|_| Fail::Internal)?);
        let server_nonce = random().map_err(|_| Fail::Internal)?;
        self.requests += 1;
        self.current = Some(Current {
            id: id.clone(),
            number: self.requests,
            name: name.into(),
            since: now,
            stage: Stage::Committed {
                commitment,
                server_nonce,
            },
        });
        Ok((id, server_nonce))
    }

    fn reveal(&mut self, now: Instant, id: &str, nonce: [u8; 32]) -> Result<(), Fail> {
        let cert = self.cert;
        let c = self.request(id)?;
        match &c.stage {
            Stage::Committed {
                commitment: sent,
                server_nonce,
            } if commitment(&nonce) == *sent => {
                c.stage = Stage::Waiting {
                    client_nonce: nonce,
                    code: code(&cert, &nonce, server_nonce, &c.name),
                    seen: now,
                };
                c.since = now;
                let event = Event::Request {
                    number: c.number,
                    name: clean_name(&c.name),
                };
                let _ = self.events.send(event);
                Ok(())
            }
            // Sent again because the answer got lost.
            Stage::Waiting { client_nonce, .. } if *client_nonce == nonce => Ok(()),
            Stage::Committed { .. } => {
                self.end_request("wrong_nonce");
                Err(Fail::Over("wrong_nonce"))
            }
            _ => Err(Fail::BadRequest),
        }
    }

    /// The key, once the code was typed; the same one until the client confirms it.
    fn result(&mut self, now: Instant, id: &str) -> Result<Option<String>, Fail> {
        match &mut self.request(id)?.stage {
            Stage::Waiting { seen, .. } => {
                *seen = now;
                Ok(None)
            }
            Stage::Approved { key } => Ok(Some(key.clone())),
            Stage::Committed { .. } => Err(Fail::BadRequest),
            Stage::Storing | Stage::Committing => Err(Fail::Busy),
        }
    }

    /// Checks that the client has the key, which is then to be stored.
    fn confirm(&mut self, id: &str, presented: &str) -> Result<String, Fail> {
        let c = self.request(id)?;
        match &c.stage {
            Stage::Approved { key } if same(key, presented) => {
                c.stage = Stage::Storing;
                Ok(c.name.clone())
            }
            Stage::Storing | Stage::Committing => Err(Fail::Busy),
            _ => Err(Fail::BadRequest),
        }
    }

    /// Compares what was typed for request `number`. Says whether pairing goes on.
    fn typed(&mut self, now: Instant, number: u32, typed: &str) -> bool {
        // A code typed for a request that has just ended isn't meant for the next one.
        let Some(c) = self.current.as_mut().filter(|c| c.number == number) else {
            return true;
        };
        let Stage::Waiting { code, .. } = &c.stage else {
            return true;
        };
        if same(code, typed) {
            match new_key() {
                Ok(key) => {
                    c.stage = Stage::Approved { key };
                    c.since = now;
                }
                Err(_) => {
                    self.end_request("internal");
                    let why = "voxl couldn't make a key";
                    let _ = self.events.send(Event::Gone { why });
                }
            }
            return true;
        }
        self.end_request("wrong_code");
        self.wrong += 1;
        let left = MAX_WRONG - self.wrong;
        let _ = self.events.send(Event::Wrong { left });
        left > 0
    }

    /// Turns request `number` down.
    fn refuse(&mut self, number: u32) {
        if self
            .current
            .as_ref()
            .is_some_and(|c| c.number == number && matches!(c.stage, Stage::Waiting { .. }))
        {
            self.end_request("refused");
        }
    }
}

/// What the pairing command needs to know about this voxl.
pub struct Instance {
    pub bound: SocketAddr,
    pub only_v6: bool,
    /// The SHA-256 of the certificate it serves, or `None` over plain HTTP.
    pub cert: Option<[u8; 32]>,
    /// Whether --advertise has it announced already.
    pub advertised: bool,
    /// Whether it asks for a password at all.
    pub login: bool,
    pub display: Option<String>,
    /// The flags to start it again with, ready for pairing.
    pub restart: Vec<String>,
}

/// The flags in `a`, but with encryption and reachable from the network. Secrets are left
/// for the user to fill in.
pub fn restart_flags(a: &HashMap<String, String>, reachable: bool) -> Vec<String> {
    let mut flags: BTreeMap<&str, &str> = a.iter().map(|(k, v)| (&**k, &**v)).collect();
    if !flags.contains_key("tls-cert") {
        flags.insert("tls", "true");
    }
    if !reachable {
        flags.insert("addr", "0.0.0.0");
    }
    let secret = |k: &str| {
        ["password", "secret", "token"]
            .iter()
            .any(|s| k.contains(s))
    };
    flags
        .into_iter()
        .map(|(k, v)| match v {
            _ if secret(k) => format!("--{k}=<{k}>"),
            "true" => format!("--{k}"),
            _ => format!("--{k}={v}"),
        })
        .collect()
}

#[derive(Default)]
struct Slot {
    /// The last window's.
    serial: u64,
    window: Option<Window>,
    /// The request whose key was still being put in place when its window was given up. Until
    /// that returns, the devices file is locked and nothing else can be paired.
    stuck: Option<String>,
    /// Requests whose window closed before their key was put in place, so that it never will
    /// be, while storing it hasn't returned yet.
    cancelled: Vec<String>,
    /// Commands that haven't gone yet, having heard how it ended or not.
    commands: usize,
}

pub struct Pairing {
    instance: Instance,
    store: Store,
    open: Mutex<Slot>,
    limits: Arc<Limits>,
}

impl Pairing {
    pub fn new(instance: Instance, store: Store) -> Arc<Self> {
        Arc::new(Pairing {
            instance,
            store,
            open: Mutex::default(),
            limits: Arc::default(),
        })
    }

    fn reachable(&self) -> bool {
        !mdns::is_loopback_ip(self.instance.bound.ip())
    }

    /// For the command to choose a voxl by, and to say what one lacks.
    pub fn status(&self) -> Value {
        let i = &self.instance;
        json!({
            "ok": true,
            "port": i.bound.port(),
            "display": i.display,
            "tls": i.cert.is_some(),
            "reachable": self.reachable(),
            "restart": i.restart,
        })
    }

    /// Opens pairing until the returned guard is dropped, or until it ends by itself.
    pub fn open(self: &Arc<Self>) -> Result<(Open, mpsc::UnboundedReceiver<Event>), &'static str> {
        let cert = match self.instance.cert {
            Some(cert) if self.reachable() => cert,
            _ => return Err("this voxl isn't encrypted and reachable from the network"),
        };
        let now = Instant::now();
        let mut open = self.open.lock();
        self.tick(&mut open, now);
        if open.window.is_some() {
            return Err("another voxl pair is already running for this voxl");
        }
        if open.stuck.is_some() {
            return Err(
                "voxl is still storing the device that was paired last, and its disk may not be \
                 responding. Try again in a while; voxl devices shows whether it was stored",
            );
        }
        open.serial += 1;
        open.commands += 1;
        let open_for = open_for();
        let (window, events) = Window::new(open.serial, cert, now + open_for);
        let serial = window.serial;
        open.window = Some(window);
        log::info!("pairing opened for {} seconds", open_for.as_secs());
        let guard = Open {
            pairing: self.clone(),
            serial,
        };
        Ok((guard, events))
    }

    /// Announces this voxl unless it already is; blocks for a moment.
    pub fn announce(&self) -> Result<Option<Announced>, String> {
        let i = &self.instance;
        if i.advertised {
            return Ok(None);
        }
        let target = mdns::select_target(i.bound, i.only_v6)?;
        let fingerprint = i.cert.map(|c| hex(&c[..8]));
        mdns::start(target, i.bound.port(), fingerprint.as_deref())
            .map(|a| Some(Announced(Some(a))))
    }

    /// What the command prints once pairing is open.
    pub fn opened(&self, not_announced: Option<String>) -> Value {
        let i = &self.instance;
        let addresses: Vec<String> = mdns::select_target(i.bound, i.only_v6)
            .map(|t| mdns::addresses(&t))
            .unwrap_or_default()
            .into_iter()
            .map(|ip| SocketAddr::new(ip, i.bound.port()).to_string())
            .collect();
        json!({
            "ok": true,
            "name": clean_name(&mdns::machine_name()),
            "addresses": addresses,
            "not_announced": not_announced,
            "login": i.login,
            "seconds": open_for().as_secs(),
        })
    }

    fn close(open: &mut Slot, why: &str) {
        if let Some(w) = open.window.take_if(|w| !w.committing()) {
            log::info!("pairing closed: {why}");
            let _ = w.events.send(Event::Closed { why: why.into() });
            let storing = w.current.filter(|c| matches!(c.stage, Stage::Storing));
            open.cancelled.extend(storing.map(|c| c.id));
        }
    }

    /// Ends pairing without knowing whether the key works.
    fn give_up(w: Window, why: &str) {
        log::error!("pairing closed: {why}; the device's key may work all the same");
        let _ = w.events.send(Event::Unconfirmed { why: why.into() });
    }

    /// Stops waiting for a key to be put in place, which may still happen.
    fn abandon(open: &mut Slot, why: &str) {
        if let Some(mut w) = open.window.take_if(|w| w.committing()) {
            open.stuck = w.current.take().map(|c| c.id);
            Self::give_up(w, why);
        }
    }

    fn tick(&self, open: &mut Slot, now: Instant) {
        let late = |c: &Current| {
            matches!(c.stage, Stage::Committing)
                && now.saturating_duration_since(c.since) >= COMMIT_WITHIN
        };
        let current = open.window.as_ref().and_then(|w| w.current.as_ref());
        if current.is_some_and(late) {
            Self::abandon(open, "storing the device takes too long");
        }
        if let Some(why) = open.window.as_mut().and_then(|w| w.tick(now)) {
            Self::close(open, why);
        }
    }

    /// Runs `f` on the open window, after ending what has run out of time.
    fn with<T>(&self, f: impl FnOnce(&mut Window, Instant) -> Result<T, Fail>) -> Result<T, Fail> {
        let now = Instant::now();
        let mut open = self.open.lock();
        self.tick(&mut open, now);
        let result = f(open.window.as_mut().ok_or(Fail::Closed)?, now);
        if matches!(result, Err(Fail::TooMany)) {
            let why = "too many requests; something on your network may be interfering";
            Self::close(&mut open, why);
            return Err(Fail::Closed);
        }
        result
    }

    /// Ends pairing because voxl exits. Waits, but not for long, for a key that's being put in
    /// place and for the terminal to hear how it ended.
    pub async fn shut_down(&self) {
        let end = Instant::now() + EXIT_WITHIN;
        Self::close(&mut self.open.lock(), "voxl is shutting down");
        while self.open.lock().commands > 0 && Instant::now() < end {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Self::abandon(
            &mut self.open.lock(),
            "voxl is shutting down and couldn't wait for the device to be stored",
        );
    }

    /// How this request ended for the terminal, if storing its key hasn't returned yet.
    fn ended(&self, id: &str) -> Option<Fail> {
        let mut open = self.open.lock();
        self.tick(&mut open, Instant::now());
        if open.stuck.as_deref().is_some_and(|stuck| same(stuck, id)) {
            return Some(Fail::Internal);
        }
        let cancelled = open.cancelled.iter().any(|c| same(c, id));
        cancelled.then_some(Fail::Closed)
    }

    fn is_open(&self) -> bool {
        self.with(|_, _| Ok(())).is_ok()
    }

    /// Whether the window `serial` is still open to store its key. If so, nothing can cancel
    /// it from here on.
    fn commit(&self, serial: u64) -> bool {
        let mut open = self.open.lock();
        self.tick(&mut open, Instant::now());
        let current = open
            .window
            .as_mut()
            .filter(|w| w.serial == serial)
            .and_then(|w| w.current.as_mut())
            .filter(|c| matches!(c.stage, Stage::Storing));
        match current {
            Some(c) => {
                c.stage = Stage::Committing;
                c.since = Instant::now();
                true
            }
            None => false,
        }
    }

    /// Stores the key the client has shown it has, and ends pairing. Runs to the end even
    /// if the client hangs up; blocks.
    ///
    /// Cancelling and storing are decided between in [`Self::commit`], at one moment: before
    /// it nothing is stored, and after it pairing ends as paired. So a key never has to be
    /// taken back, which could fail.
    fn confirm(&self, id: &str, key: &str) -> Result<(), Fail> {
        let (serial, name) = self.with(|w, _| Ok((w.serial, w.confirm(id, key)?)))?;
        // Dropped last, and on a panic.
        let _storing = Storing {
            pairing: self,
            serial,
            id,
        };
        let stored = self.store.add(&name, key, || self.commit(serial));
        let mut open = self.open.lock();
        let Some(w) = open.window.take_if(|w| w.serial == serial) else {
            // Cancelled in time, or while writing the new file failed.
            if open.stuck.as_deref() != Some(id) {
                return Err(Fail::Closed);
            }
            match stored {
                Ok(Some(d)) => log::warn!("the device {} was stored after all, late", d.id),
                Ok(None) => {}
                Err(e) => log::error!("the device couldn't be stored: {e}"),
            }
            return Err(Fail::Internal);
        };
        let (event, result) = match stored {
            Ok(Some(device)) => {
                log::info!("paired the device {}", device.id);
                let Device { id, name, .. } = device;
                (Event::Paired { id, name }, Ok(()))
            }
            // The window would be gone.
            Ok(None) => return Err(Fail::Closed),
            Err(e) => {
                let why = format!("the device couldn't be stored: {e}");
                if w.committing() {
                    Self::give_up(w, &why);
                    return Err(Fail::Internal);
                }
                log::error!("{why}");
                (Event::Closed { why }, Err(Fail::Internal))
            }
        };
        let _ = w.events.send(event);
        result
    }
}

/// Held while a key is stored: whatever happens, its window ends with it.
struct Storing<'a> {
    pairing: &'a Pairing,
    serial: u64,
    id: &'a str,
}

impl Drop for Storing<'_> {
    fn drop(&mut self) {
        let mut open = self.pairing.open.lock();
        open.stuck.take_if(|stuck| stuck == self.id);
        // Still there only after a panic.
        let why = "storing the device failed";
        if let Some(w) = open
            .window
            .take_if(|w| w.serial == self.serial && w.committing())
        {
            Pairing::give_up(w, why);
        } else if open
            .window
            .as_ref()
            .is_some_and(|w| w.serial == self.serial)
        {
            Pairing::close(&mut open, why);
        }
        open.cancelled.retain(|id| id != self.id);
    }
}

/// Pairing is open while the command holds this.
pub struct Open {
    pairing: Arc<Pairing>,
    serial: u64,
}

impl Open {
    fn window(&self, f: impl FnOnce(&mut Window, Instant)) {
        let _ = self.pairing.with(|w, now| {
            if w.serial == self.serial {
                f(w, now);
            }
            Ok(())
        });
    }

    /// Notices what has run out of time, without waiting for a request.
    pub fn tick(&self) {
        self.window(|_, _| {});
    }

    pub fn typed(&self, number: u32, code: &str) {
        let mut go_on = true;
        self.window(|w, now| go_on = w.typed(now, number, code));
        if !go_on {
            self.close("too many wrong codes");
        }
    }

    pub fn refuse(&self, number: u32) {
        self.window(|w, _| w.refuse(number));
    }

    /// Ends pairing, unless the key is just taking effect.
    pub fn close(&self, why: &'static str) {
        let mut open = self.pairing.open.lock();
        if open
            .window
            .as_ref()
            .is_some_and(|w| w.serial == self.serial)
        {
            Pairing::close(&mut open, why);
        }
    }
}

impl Drop for Open {
    fn drop(&mut self) {
        self.close("voxl pair ended");
        self.pairing.open.lock().commands -= 1;
    }
}

/// An announcement made for pairing, withdrawn when dropped.
pub struct Announced(Option<mdns::Advertiser>);

impl Drop for Announced {
    fn drop(&mut self) {
        if let Some(a) = self.0.take() {
            std::thread::spawn(move || {
                a.begin_withdraw();
                // Until the goodbye has been repeated, as when voxl exits.
                std::thread::sleep(Duration::from_millis(200));
                a.finish_shutdown();
            });
        }
    }
}

/// How often each address may ask, and how much is handled at once.
#[derive(Default)]
struct Limits(Mutex<HashMap<IpAddr, Peer>>);

struct Peer {
    tokens: f64,
    at: Instant,
    active: usize,
}

const BURST: f64 = 20.0;
const PER_SECOND: f64 = 4.0;
const PEER_ACTIVE: usize = 4;
const ALL_ACTIVE: usize = 32;
const MAX_PEERS: usize = 256;

impl Limits {
    /// Leave to handle one request from `ip`, held until it's been read.
    fn admit(self: &Arc<Self>, ip: IpAddr, now: Instant) -> Option<Admitted> {
        // One machine can have any address in its /64.
        let ip = match ip.to_canonical() {
            IpAddr::V6(v6) => IpAddr::V6((u128::from(v6) >> 64 << 64).into()),
            v4 => v4,
        };
        let full = |p: &Peer| {
            (p.tokens + now.saturating_duration_since(p.at).as_secs_f64() * PER_SECOND).min(BURST)
        };
        let mut peers = self.0.lock();
        if peers.len() >= MAX_PEERS && !peers.contains_key(&ip) {
            peers.retain(|_, p| p.active > 0 || full(p) < BURST);
            if peers.len() >= MAX_PEERS {
                return None;
            }
        }
        let all: usize = peers.values().map(|p| p.active).sum();
        let p = peers.entry(ip).or_insert(Peer {
            tokens: BURST,
            at: now,
            active: 0,
        });
        p.tokens = full(p);
        p.at = now;
        if p.tokens < 1.0 || p.active >= PEER_ACTIVE || all >= ALL_ACTIVE {
            return None;
        }
        p.tokens -= 1.0;
        p.active += 1;
        Some(Admitted {
            limits: self.clone(),
            ip,
        })
    }
}

struct Admitted {
    limits: Arc<Limits>,
    ip: IpAddr,
}

impl Drop for Admitted {
    fn drop(&mut self) {
        if let Some(p) = self.limits.0.lock().get_mut(&self.ip) {
            p.active -= 1;
        }
    }
}

#[derive(Deserialize)]
struct Start {
    name: String,
    commitment: String,
}

#[derive(Deserialize)]
struct Reveal {
    pairing: String,
    nonce: String,
}

#[derive(Deserialize)]
struct Poll {
    pairing: String,
}

#[derive(Deserialize)]
struct Confirm {
    pairing: String,
    key: String,
}

fn answer(status: StatusCode, body: Value) -> Response {
    (
        status,
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body.to_string(),
    )
        .into_response()
}

fn error(status: StatusCode, why: &str) -> Response {
    answer(status, json!({ "error": why }))
}

/// Middleware outside the login and inside `access::check`: answers the pairing endpoints
/// while pairing is open, and passes on everything else.
pub async fn check(State(pairing): State<Arc<Pairing>>, req: Request, next: Next) -> Response {
    let ours = matches!(
        req.uri().path(),
        "/pair/start" | "/pair/reveal" | "/pair/result" | "/pair/confirm"
    ) && req.method() == Method::POST
        && req.extensions().get::<OverTls>().is_some()
        // Only browsers send an Origin, and always with a POST. No page has business here,
        // not even one --allowed-origins lets use the desktop.
        && !req.headers().contains_key(header::ORIGIN)
        && pairing.is_open();
    if !ours {
        return next.run(req).await;
    }
    let peer = req.extensions().get::<ConnectInfo<SocketAddr>>();
    let admitted = peer.and_then(|p| pairing.limits.admit(p.0.ip(), Instant::now()));
    let Some(admitted) = admitted else {
        return error(StatusCode::TOO_MANY_REQUESTS, "slow_down");
    };
    let (parts, body) = req.into_parts();
    let body = match tokio::time::timeout(BODY_WITHIN, axum::body::to_bytes(body, MAX_BODY)).await {
        Ok(Ok(b)) => b,
        Ok(Err(_)) => return error(StatusCode::PAYLOAD_TOO_LARGE, "too_large"),
        Err(_) => return error(StatusCode::REQUEST_TIMEOUT, "too_slow"),
    };
    let result = handle(&pairing, parts.uri.path(), &body).await;
    drop(admitted);
    match result {
        Ok(v) => answer(StatusCode::OK, v),
        // It closed meanwhile: what an unknown path gets.
        Err(Fail::Closed | Fail::TooMany) => {
            next.run(Request::from_parts(parts, Body::empty())).await
        }
        Err(Fail::Busy) => error(StatusCode::CONFLICT, "busy"),
        Err(Fail::Over(why)) => error(StatusCode::GONE, why),
        Err(Fail::BadRequest) => error(StatusCode::BAD_REQUEST, "bad_request"),
        Err(Fail::Internal) => error(StatusCode::INTERNAL_SERVER_ERROR, "internal"),
    }
}

async fn handle(pairing: &Arc<Pairing>, path: &str, body: &[u8]) -> Result<Value, Fail> {
    fn parse<'a, T: Deserialize<'a>>(body: &'a [u8]) -> Result<T, Fail> {
        serde_json::from_slice(body).map_err(|_| Fail::BadRequest)
    }
    match path {
        "/pair/start" => {
            let r: Start = parse(body)?;
            let commitment = unhex(&r.commitment).ok_or(Fail::BadRequest)?;
            let (id, nonce) = pairing.with(|w, now| w.start(now, &r.name, commitment))?;
            Ok(json!({ "pairing": id, "nonce": hex(&nonce) }))
        }
        "/pair/reveal" => {
            let r: Reveal = parse(body)?;
            let nonce = unhex(&r.nonce).ok_or(Fail::BadRequest)?;
            pairing.with(|w, now| w.reveal(now, &r.pairing, nonce))?;
            Ok(json!({ "status": "waiting" }))
        }
        "/pair/result" => {
            let r: Poll = parse(body)?;
            Ok(match pairing.with(|w, now| w.result(now, &r.pairing))? {
                None => json!({ "status": "waiting" }),
                Some(key) => json!({ "status": "approved", "key": key }),
            })
        }
        _ => {
            let r: Confirm = parse(body)?;
            let (this, id) = (pairing.clone(), r.pairing.clone());
            let mut stored = tokio::task::spawn_blocking(move || this.confirm(&id, &r.key));
            // The client doesn't wait longer than the terminal for a disk that hangs.
            loop {
                match tokio::time::timeout(Duration::from_millis(250), &mut stored).await {
                    Ok(result) => break result.map_err(|_| Fail::Internal)??,
                    Err(_) => pairing.ended(&r.pairing).map_or(Ok(()), Err)?,
                }
            }
            Ok(json!({ "status": "paired" }))
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::devices::{find, key_hash, tests::Step, tests::Temp, Device};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    const CERT: [u8; 32] = [7; 32];
    const NONCE: [u8; 32] = [9; 32];

    pub(crate) fn pairing(store: &Store) -> Arc<Pairing> {
        let instance = Instance {
            bound: "192.0.2.1:6901".parse().unwrap(),
            only_v6: false,
            cert: Some(CERT),
            advertised: true,
            login: true,
            display: None,
            restart: Vec::new(),
        };
        Pairing::new(instance, store.clone())
    }

    /// The next event; `None` if there's none yet.
    fn next(events: &mut mpsc::UnboundedReceiver<Event>) -> Option<Event> {
        events.try_recv().ok()
    }

    fn window(now: Instant) -> (Window, mpsc::UnboundedReceiver<Event>) {
        Window::new(1, CERT, now + OPEN_FOR)
    }

    /// Takes a request as far as waiting for its code: its ID, number and code.
    fn request(w: &mut Window, now: Instant) -> (String, u32, String) {
        let (id, server) = w.start(now, "Mac", commitment(&NONCE)).unwrap();
        w.reveal(now, &id, NONCE).unwrap();
        let number = w.current.as_ref().unwrap().number;
        (id, number, code(&CERT, &NONCE, &server, "Mac"))
    }

    fn wrong(code: &str) -> String {
        format!("{:06}", (code.parse::<u32>().unwrap() + 1) % 1_000_000)
    }

    fn device(store: &Temp, key: &str) -> Option<Device> {
        find(&store.load().unwrap(), &key_hash(key).unwrap()).cloned()
    }

    fn secs(s: u64) -> Duration {
        Duration::from_secs(s)
    }

    /// The vectors in docs/pairing.md, which were computed by another implementation.
    #[test]
    fn code_vectors() {
        let r = |from: u8| -> [u8; 32] { std::array::from_fn(|i| from + i as u8) };
        assert_eq!(
            hex(&commitment(&r(0x20))),
            "53b8163530012aafa129a7615a206260b5bc298bf2b731c2f17b1a75c6baf8e5"
        );
        for (cert, client, server, name, want) in [
            (r(0), r(0x20), r(0x40), "Darren's MacBook Pro", "480326"),
            (r(0), r(0x20), r(0x40), "Büro 💻", "990654"),
            (r(1), r(0x20), r(0x40), "Darren's MacBook Pro", "978491"),
            (sha256(b"abc"), [0xff; 32], [0; 32], "Mac", "454094"),
            (r(0), r(0x20), r(0x40), "Mac 56", "000244"),
        ] {
            assert_eq!(code(&cert, &client, &server, name), want, "{name}");
        }
    }

    #[test]
    fn a_key_works_once_confirmed_and_is_issued_once() {
        let store = Temp::new();
        let pairing = pairing(&store);
        let (open, mut events) = pairing.open().unwrap();
        let (id, number, code) = pairing.with(|w, now| Ok(request(w, now))).unwrap();
        let name = "Mac".to_string();
        assert_eq!(next(&mut events), Some(Event::Request { number, name }));
        let result = || pairing.with(|w, now| w.result(now, &id));
        assert_eq!(result(), Ok(None));
        open.typed(number, &code);
        let key = result().unwrap().unwrap();
        // The answer got lost: the same client gets the same key.
        assert_eq!(result().unwrap().unwrap(), key);
        assert!(device(&store, &key).is_none(), "valid before it arrived");
        // Someone who saw neither the ID nor the key.
        assert!(pairing.with(|w, now| w.result(now, "guess")).is_err());
        assert_eq!(
            pairing.confirm(&id, &new_key().unwrap()),
            Err(Fail::BadRequest)
        );
        assert!(pairing.confirm("guess", &key).is_err());
        assert!(store.load().unwrap().is_empty());

        assert_eq!(pairing.confirm(&id, &key), Ok(()));
        let stored = device(&store, &key).unwrap();
        let (id_, name) = (stored.id, stored.name);
        assert_eq!(next(&mut events), Some(Event::Paired { id: id_, name }));
        assert_eq!(pairing.confirm(&id, &key), Err(Fail::Closed));
        assert_eq!(result(), Err(Fail::Closed));
        assert_eq!(store.load().unwrap().len(), 1);
    }

    #[test]
    fn an_unconfirmed_key_is_never_stored() {
        let store = Temp::new();
        let now = Instant::now();
        let (mut w, mut events) = window(now);
        let (id, number, code) = request(&mut w, now);
        next(&mut events);
        assert!(w.typed(now, number, &code));
        let key = w.result(now, &id).unwrap().unwrap();
        assert_eq!(w.tick(now + COLLECT_WITHIN), None);
        assert!(matches!(next(&mut events), Some(Event::Gone { .. })));
        assert_eq!(w.confirm(&id, &key), Err(Fail::Over("timed_out")));

        // Ctrl-C after the code was typed.
        let pairing = pairing(&store);
        let (open, _events) = pairing.open().unwrap();
        let (id, number, code) = pairing.with(|w, now| Ok(request(w, now))).unwrap();
        open.typed(number, &code);
        let key = pairing.with(|w, now| w.result(now, &id)).unwrap().unwrap();
        drop(open);
        assert_eq!(pairing.confirm(&id, &key), Err(Fail::Closed));
        assert!(store.load().unwrap().is_empty());
    }

    /// Pairing as far as an approved key that's ready to be confirmed.
    fn approved(pairing: &Arc<Pairing>) -> (Open, mpsc::UnboundedReceiver<Event>, String, String) {
        let (open, mut events) = pairing.open().unwrap();
        let (id, number, code) = pairing.with(|w, now| Ok(request(w, now))).unwrap();
        next(&mut events);
        open.typed(number, &code);
        let key = pairing.with(|w, now| w.result(now, &id)).unwrap().unwrap();
        (open, events, id, key)
    }

    #[test]
    fn cancelling_before_the_key_takes_effect_stores_nothing() {
        let store = Temp::new();
        store.add("Other").unwrap();
        let pairing = pairing(&store);
        let (open, mut events, id, key) = approved(&pairing);
        let locked = store.locked();
        std::thread::scope(|s| {
            let confirm = s.spawn(|| pairing.confirm(&id, &key));
            // Until it waits for the file.
            let storing = |w: &mut Window, _| Ok(matches!(w.request(&id)?.stage, Stage::Storing));
            while !pairing.with(storing).unwrap() {
                std::thread::yield_now();
            }
            drop(open);
            assert!(matches!(next(&mut events), Some(Event::Closed { .. })));
            // A new window doesn't make the old request count.
            let _again = pairing.open().unwrap();
            drop(locked);
            assert_eq!(confirm.join().unwrap(), Err(Fail::Closed));
            assert!(pairing.is_open());
        });
        assert!(device(&store, &key).is_none());
        assert_eq!(store.load().unwrap().len(), 1);
    }

    /// Whatever ends pairing while the key takes effect, the terminal hears that it paired.
    #[test]
    fn cancelling_too_late_still_says_paired() {
        type End = fn(&Arc<Pairing>, Open);
        let ends: [End; 3] = [
            // Ctrl-C.
            |_, open| drop(open),
            |p, _| {
                let mut open = p.open.lock();
                open.window.as_mut().unwrap().until = Instant::now();
                p.tick(&mut open, Instant::now());
            },
            |p, _| Pairing::close(&mut p.open.lock(), "voxl is shutting down"),
        ];
        for end in ends {
            let store = Temp::new();
            let pairing = pairing(&store);
            let (open, mut events, id, key) = approved(&pairing);
            let (serial, name) = pairing
                .with(|w, _| Ok((w.serial, w.confirm(&id, &key)?)))
                .unwrap();
            // As `confirm` does it, with pairing ended just after the point of no return.
            let commit = || {
                let go = pairing.commit(serial);
                end(&pairing, open);
                go
            };
            assert!(store.0.add(&name, &key, commit).unwrap().is_some());
            assert_eq!(next(&mut events), None, "said something before it was over");
            assert!(pairing.open().is_err());
            assert!(pairing.with(|w, _| Ok(w.committing())).unwrap());
        }
    }

    #[test]
    fn a_storage_failure_says_whether_the_key_may_work() {
        for (fault, works) in [(Step::Writing, false), (Step::Syncing, true)] {
            let store = Temp::new();
            store.add("Other").unwrap();
            let pairing = pairing(&store.hooked(move |step| match step == fault {
                true => Err(std::io::Error::other("simulated failure")),
                false => Ok(()),
            }));
            let (_open, mut events, id, key) = approved(&pairing);
            assert_eq!(pairing.confirm(&id, &key), Err(Fail::Internal));
            assert_eq!(device(&store, &key).is_some(), works);
            match next(&mut events) {
                Some(Event::Unconfirmed { .. }) => assert!(works),
                Some(Event::Closed { .. }) => assert!(!works),
                other => panic!("{other:?}"),
            }
            assert!(!pairing.is_open());
            // The file can still be changed: the user can remove what may be there.
            let removed = store.load().unwrap();
            store.remove(&removed.last().unwrap().id).unwrap();
        }
    }

    /// A bug while the key is stored, in a build that unwinds.
    #[test]
    fn a_panic_while_storing_ends_pairing() {
        for (at, committed) in [(Step::Writing, false), (Step::Replacing, true)] {
            let store = Temp::new();
            store.add("Other").unwrap();
            let pairing = pairing(&store.hooked(move |step| {
                assert!(step != at, "simulated panic");
                Ok(())
            }));
            let (_open, mut events, id, key) = approved(&pairing);
            let confirm = std::panic::AssertUnwindSafe(|| pairing.confirm(&id, &key));
            assert!(std::panic::catch_unwind(confirm).is_err());
            match next(&mut events) {
                Some(Event::Unconfirmed { .. }) => assert!(committed),
                Some(Event::Closed { .. }) => assert!(!committed),
                other => panic!("{other:?}"),
            }
            assert!(device(&store, &key).is_none());
            assert!(pairing.open().is_ok(), "no other voxl pair can start");
        }
    }

    /// Pairing over a disk that hangs before `step` until told to go on. The first receiver
    /// hears when it's reached.
    fn hanging(
        store: &Temp,
        step: Step,
    ) -> (
        Arc<Pairing>,
        std::sync::mpsc::Receiver<()>,
        std::sync::mpsc::Sender<()>,
    ) {
        let (reached, wait) = std::sync::mpsc::channel();
        let (go_on, paused) = std::sync::mpsc::channel();
        let paused = Mutex::new(paused);
        let store = store.hooked(move |s| {
            if s == step {
                let _ = reached.send(());
                let _ = paused.lock().recv();
            }
            Ok(())
        });
        (pairing(&store), wait, go_on)
    }

    #[test]
    fn a_disk_that_hangs_is_given_up_on() {
        for (step, in_place) in [(Step::Replacing, false), (Step::Syncing, true)] {
            let store = Temp::new();
            store.add("Other").unwrap();
            let (pairing, reached, go_on) = hanging(&store, step);
            let (_open, mut events, id, key) = approved(&pairing);
            let tick = |after| pairing.tick(&mut pairing.open.lock(), Instant::now() + after);
            std::thread::scope(|s| {
                let confirm = s.spawn(|| pairing.confirm(&id, &key));
                reached.recv().unwrap();
                // Slow isn't hanging yet.
                tick(COMMIT_WITHIN - secs(1));
                assert_eq!(next(&mut events), None);
                tick(COMMIT_WITHIN);
                assert!(matches!(next(&mut events), Some(Event::Unconfirmed { .. })));
                assert_eq!(device(&store, &key).is_some(), in_place);
                // Another voxl pair is told at once, not when its device can't be stored.
                assert!(pairing.open().is_err());
                assert!(!pairing.is_open());
                assert_eq!(pairing.ended(&id), Some(Fail::Internal));

                go_on.send(()).unwrap();
                assert_eq!(confirm.join().unwrap(), Err(Fail::Internal));
            });
            // It was stored late, which nobody claimed to know, and the next one is unaffected.
            assert!(device(&store, &key).is_some());
            assert!(next(&mut events).is_none());
            let (_open, mut later, id, key) = approved(&pairing);
            go_on.send(()).unwrap();
            assert_eq!(pairing.confirm(&id, &key), Ok(()));
            let paired = device(&store, &key).unwrap().id;
            assert!(matches!(next(&mut later), Some(Event::Paired { id, .. }) if id == paired));
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn shutting_down_waits_for_a_key_but_not_for_long() {
        for hangs in [false, true] {
            let store = Temp::new();
            store.add("Other").unwrap();
            let (pairing, reached, go_on) = hanging(&store, Step::Replacing);
            let (open, mut events, id, key) = approved(&pairing);
            let this = pairing.clone();
            let (id_, key_) = (id.clone(), key.clone());
            let confirm = tokio::task::spawn_blocking(move || this.confirm(&id_, &key_));
            tokio::task::spawn_blocking(move || reached.recv().unwrap())
                .await
                .unwrap();
            // As the control channel does: passes on how it ended, then lets go.
            let command = tokio::spawn(async move {
                let last = events.recv().await;
                drop(open);
                last
            });
            let began = Instant::now();
            if !hangs {
                let go_on = go_on.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    go_on.send(()).unwrap();
                });
            }
            pairing.shut_down().await;
            let took = began.elapsed();
            if hangs {
                assert!(
                    took >= EXIT_WITHIN && took < EXIT_WITHIN + secs(2),
                    "{took:?}"
                );
                assert!(device(&store, &key).is_none());
            } else {
                assert!(took < EXIT_WITHIN, "{took:?}");
                assert!(command.is_finished(), "the terminal hadn't heard yet");
                assert!(device(&store, &key).is_some());
            }
            match command.await.unwrap() {
                Some(Event::Unconfirmed { .. }) => assert!(hangs),
                Some(Event::Paired { .. }) => assert!(!hangs),
                other => panic!("{other:?}"),
            }
            drop(go_on);
            let _ = confirm.await.unwrap();
        }
    }

    #[test]
    fn everything_runs_out_of_time() {
        let now = Instant::now();
        let (mut w, mut events) = window(now);
        // Committed but never revealed: the terminal isn't bothered.
        let (id, _) = w.start(now, "Mac", commitment(&NONCE)).unwrap();
        assert_eq!(w.tick(now + REVEAL_WITHIN - secs(1)), None);
        assert!(w.current.is_some());
        assert_eq!(w.tick(now + REVEAL_WITHIN), None);
        assert_eq!(w.reveal(now, &id, NONCE), Err(Fail::Over("timed_out")));
        assert_eq!(next(&mut events), None);

        // Stopped asking for the result.
        let (id, number, code) = request(&mut w, now);
        next(&mut events);
        w.result(now + secs(10), &id).unwrap();
        w.tick(now + secs(10) + SILENT_FOR - secs(1));
        assert!(w.current.is_some());
        w.tick(now + secs(10) + SILENT_FOR);
        assert!(matches!(next(&mut events), Some(Event::Gone { .. })));
        assert!(w.typed(now, number, &code));
        assert_eq!(w.result(now, &id), Err(Fail::Over("timed_out")));

        // Keeps asking, but nobody types its code.
        let (id, ..) = request(&mut w, now);
        next(&mut events);
        for s in (0..TYPE_WITHIN.as_secs()).step_by(5) {
            w.tick(now + secs(s));
            w.result(now + secs(s), &id).unwrap();
        }
        w.tick(now + TYPE_WITHIN);
        assert!(matches!(next(&mut events), Some(Event::Gone { .. })));

        assert_eq!(w.tick(now + OPEN_FOR - secs(1)), None);
        assert!(w.tick(now + OPEN_FOR).is_some());
    }

    #[test]
    fn a_wrong_code_voids_the_request_and_few_are_allowed() {
        let store = Temp::new();
        let pairing = pairing(&store);
        let (open, mut events) = pairing.open().unwrap();
        for left in (0..MAX_WRONG).rev() {
            let (id, number, code) = pairing.with(|w, now| Ok(request(w, now))).unwrap();
            next(&mut events);
            open.typed(number, &wrong(&code));
            assert_eq!(next(&mut events), Some(Event::Wrong { left }));
            // The right one is too late, for this request and the next.
            open.typed(number, &code);
            let result = pairing.with(|w, now| w.result(now, &id));
            if left > 0 {
                assert_eq!(result, Err(Fail::Over("wrong_code")));
            } else {
                assert_eq!(result, Err(Fail::Closed));
            }
        }
        assert!(matches!(next(&mut events), Some(Event::Closed { .. })));
        assert!(!pairing.is_open());
        assert!(store.load().unwrap().is_empty());
    }

    #[test]
    fn a_code_only_counts_for_the_request_it_was_typed_for() {
        let now = Instant::now();
        let (mut w, _events) = window(now);
        let (_, first, _) = request(&mut w, now);
        w.refuse(first);
        let (id, second, code) = request(&mut w, now);
        assert!(w.typed(now, first, &wrong(&code)));
        assert!(w.typed(now, first, &code));
        w.refuse(first);
        assert_eq!(w.result(now, &id), Ok(None));
        assert!(w.typed(now, second, &code));
        assert!(w.result(now, &id).unwrap().is_some());
    }

    #[test]
    fn starting_over_to_look_for_a_code_ends_pairing() {
        let pairing = pairing(&Temp::new());
        let (_open, mut events) = pairing.open().unwrap();
        let start = || pairing.with(|w, now| w.start(now, "Mac", commitment(&NONCE)));
        for _ in 0..MAX_REQUESTS {
            let (id, _) = start().unwrap();
            // Not the nonce it committed to.
            let reveal = pairing.with(|w, now| w.reveal(now, &id, [1; 32]));
            assert_eq!(reveal, Err(Fail::Over("wrong_nonce")));
        }
        assert_eq!(start(), Err(Fail::Closed));
        assert!(matches!(next(&mut events), Some(Event::Closed { .. })));
        assert!(!pairing.is_open());
    }

    #[test]
    fn one_client_at_a_time() {
        let pairing = pairing(&Temp::new());
        let (_open, _events) = pairing.open().unwrap();
        assert!(pairing.open().is_err(), "two commands at once");
        let start = |name: &str| pairing.with(|w, now| w.start(now, name, commitment(&NONCE)));
        let barrier = std::sync::Barrier::new(8);
        let started: Vec<_> = std::thread::scope(|s| {
            let race = || {
                barrier.wait();
                start("Mac")
            };
            let threads: Vec<_> = (0..8).map(|_| s.spawn(race)).collect();
            threads.into_iter().map(|t| t.join().unwrap()).collect()
        });
        assert_eq!(started.iter().filter(|r| r.is_ok()).count(), 1);
        assert_eq!(started.iter().filter(|r| **r == Err(Fail::Busy)).count(), 7);
        for name in ["", &"x".repeat(MAX_NAME_BYTES + 1)] {
            assert_eq!(start(name), Err(Fail::BadRequest));
        }
    }

    #[test]
    fn requests_are_limited_per_address_and_overall() {
        let limits = Arc::new(Limits::default());
        let now = Instant::now();
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        for _ in 0..BURST as usize {
            assert!(limits.admit(ip("192.0.2.1"), now).is_some());
        }
        assert!(limits.admit(ip("192.0.2.1"), now).is_none());
        assert!(limits.admit(ip("::ffff:192.0.2.1"), now).is_none());
        assert!(limits.admit(ip("192.0.2.2"), now).is_some());
        assert!(limits.admit(ip("192.0.2.1"), now + secs(1)).is_some());

        let held: Vec<_> = (0..PEER_ACTIVE)
            .map(|i| limits.admit(ip(&format!("2001:db8::{i}")), now).unwrap())
            .collect();
        assert!(limits.admit(ip("2001:db8::ffff"), now).is_none());
        drop(held);
        assert!(limits.admit(ip("2001:db8::ffff"), now).is_some());

        // Strangers with many addresses don't use up memory, and are forgotten.
        for i in 0..2 * MAX_PEERS as u32 {
            let _ = limits.admit(IpAddr::V4((0x0a00_0000 + i).into()), now);
        }
        assert_eq!(limits.0.lock().len(), MAX_PEERS);
        assert!(limits.admit(ip("192.0.2.3"), now + secs(60)).is_some());
        assert_eq!(limits.0.lock().len(), 1);
    }

    /// Serves the pairing endpoints in front of a login that refuses everything.
    async fn serve(pairing: &Arc<Pairing>, tls: bool) -> SocketAddr {
        let layer = axum::middleware::from_fn_with_state(pairing.clone(), check);
        let mut app = axum::Router::new()
            .fallback(|| async { StatusCode::UNAUTHORIZED })
            .layer(layer);
        if tls {
            app = app.layer(axum::Extension(OverTls));
        }
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = app.into_make_service_with_connect_info::<SocketAddr>();
        tokio::spawn(async move { axum::serve(listener, app).await });
        addr
    }

    async fn post(to: SocketAddr, path: &str, headers: &str, body: &str) -> u16 {
        let mut conn = tokio::net::TcpStream::connect(to).await.unwrap();
        let len = body.len();
        let request = format!(
            "POST {path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: {len}\r\n{headers}\r\n{body}"
        );
        // It may answer and hang up before having read it all.
        let _ = conn.write_all(request.as_bytes()).await;
        let mut head = [0; 12];
        conn.read_exact(&mut head).await.unwrap();
        std::str::from_utf8(&head[9..]).unwrap().parse().unwrap()
    }

    #[tokio::test]
    async fn endpoints_exist_only_over_tls_while_open_and_not_for_pages() {
        let pairing = pairing(&Temp::new());
        let (tls, plain) = (serve(&pairing, true).await, serve(&pairing, false).await);
        let start = json!({ "name": "Mac", "commitment": hex(&commitment(&NONCE)) }).to_string();
        assert_eq!(post(tls, "/pair/start", "", &start).await, 401);
        let (open, _events) = pairing.open().unwrap();
        assert_eq!(post(plain, "/pair/start", "", &start).await, 401);
        assert_eq!(post(tls, "/pair/other", "", &start).await, 401);
        for origin in ["null", "https://127.0.0.1", "https://allowed.example"] {
            let origin = format!("Origin: {origin}\r\n");
            assert_eq!(post(tls, "/pair/start", &origin, &start).await, 401);
        }
        assert_eq!(post(tls, "/pair/start", "", &start).await, 200);
        assert_eq!(post(tls, "/pair/start", "", &start).await, 409);
        drop(open);
        assert_eq!(post(tls, "/pair/start", "", &start).await, 401);
    }

    /// Whatever ends pairing before the key takes effect, the client doesn't wait for the disk.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_cancelled_confirm_is_answered_though_the_disk_hangs() {
        for end in ["Ctrl-C", "time limit", "exit"] {
            let store = Temp::new();
            store.add("Other").unwrap();
            let (pairing, reached, go_on) = hanging(&store, Step::Writing);
            let to = serve(&pairing, true).await;
            let confirm = |id: &str, key: &str| {
                let body = json!({ "pairing": id, "key": key }).to_string();
                tokio::spawn(async move { post(to, "/pair/confirm", "", &body).await })
            };
            let (open, mut events, id, key) = approved(&pairing);
            let old = confirm(&id, &key);
            let reached = tokio::task::spawn_blocking(move || {
                reached.recv().unwrap();
                reached
            });
            let reached = reached.await.unwrap();
            match end {
                "Ctrl-C" => drop(open),
                "time limit" => {
                    pairing.open.lock().window.as_mut().unwrap().until = Instant::now();
                }
                _ => tokio::join!(pairing.shut_down(), async { drop(open) }).0,
            }
            // The old request isn't mistaken for the next one, which is open already.
            let (_open, mut later, id, new) = approved(&pairing);
            assert!(matches!(next(&mut events), Some(Event::Closed { .. })));
            let status = tokio::time::timeout(secs(2), old).await;
            assert_eq!(status.expect("still waiting").unwrap(), 401, "{end}");

            // The next one's key waits for the old write to let go of the file.
            let paired = confirm(&id, &new);
            go_on.send(()).unwrap();
            tokio::task::spawn_blocking(move || reached.recv().unwrap())
                .await
                .unwrap();
            assert!(device(&store, &key).is_none(), "{end}");
            go_on.send(()).unwrap();
            assert_eq!(paired.await.unwrap(), 200, "{end}");
            assert!(matches!(next(&mut later), Some(Event::Paired { .. })));
            assert!(device(&store, &key).is_none() && device(&store, &new).is_some());
            assert!(pairing.open.lock().cancelled.is_empty());
        }
    }

    #[tokio::test]
    async fn oversized_and_malformed_requests_are_refused() {
        let pairing = pairing(&Temp::new());
        let to = serve(&pairing, true).await;
        let (_open, _events) = pairing.open().unwrap();
        let long = json!({ "name": "x".repeat(MAX_BODY), "commitment": "" }).to_string();
        assert_eq!(post(to, "/pair/start", "", &long).await, 413);
        let hash = hex(&commitment(&NONCE));
        for (name, commitment) in [
            ("x".repeat(MAX_NAME_BYTES + 1), hash.clone()),
            ("Mac".into(), hash[1..].into()),
            ("Mac".into(), hash.to_uppercase()),
            ("Mac".into(), "é".repeat(32)),
        ] {
            let body = json!({ "name": name, "commitment": commitment }).to_string();
            assert_eq!(post(to, "/pair/start", "", &body).await, 400, "{body}");
        }
        for path in [
            "/pair/start",
            "/pair/reveal",
            "/pair/result",
            "/pair/confirm",
        ] {
            assert_eq!(post(to, path, "", "{}").await, 400, "{path}");
        }
        assert!(pairing.with(|w, _| Ok(w.current.is_none())).unwrap());

        // A key that couldn't be made is voxl's fault, not the request's.
        let (id, ..) = pairing.with(|w, now| Ok(request(w, now))).unwrap();
        let failed = |w: &mut Window, _| {
            w.end_request("internal");
            Ok(())
        };
        pairing.with(failed).unwrap();
        let body = json!({ "pairing": id }).to_string();
        assert_eq!(post(to, "/pair/result", "", &body).await, 500);
    }

    #[test]
    fn restart_flags_add_what_is_missing_and_leave_out_secrets() {
        let args = |v: &[&str]| crate::parse_args(v.iter().map(|s| s.to_string()));
        let a = args(&[
            "--port=7000",
            "--basic-auth-password=hunter2",
            "--read-only",
        ]);
        assert_eq!(
            restart_flags(&a, false),
            [
                "--addr=0.0.0.0",
                "--basic-auth-password=<basic-auth-password>",
                "--port=7000",
                "--read-only",
                "--tls",
            ]
        );
        let a = args(&["--addr=192.0.2.1", "--tls-cert=c.pem", "--tls-key=k.pem"]);
        assert_eq!(
            restart_flags(&a, true),
            ["--addr=192.0.2.1", "--tls-cert=c.pem", "--tls-key=k.pem"]
        );
    }
}
