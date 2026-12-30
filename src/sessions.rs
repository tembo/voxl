//! What paired devices are doing right now, so removing one can cut it off. Every request
//! made with a device key gets a [`Session`] that lives as long as the request, its
//! response, its WebSocket or the recording it started. When the device is removed the
//! session is revoked and all of those stop.

use crate::devices::{find, key_hash, now, Device, KeyHash, Store};
use axum::body::{Body, HttpBody};
use axum::extract::Request;
use axum::http::{header, StatusCode};
use axum::middleware::Next;
use axum::response::Response;
use futures_util::StreamExt;
use parking_lot::Mutex;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::watch;

pub struct Devices {
    store: Store,
    /// Open sessions, by the hash of the key they presented. Removing one revokes it.
    live: Mutex<HashMap<u64, Live>>,
    next: AtomicU64,
    /// What was last logged about the file, so a damaged one isn't logged per request.
    problem: Mutex<Option<String>>,
    /// After a last-used time couldn't be written: when to try again.
    touch_after: Mutex<Option<Instant>>,
}

struct Live {
    hash: KeyHash,
    /// Nothing is ever sent: dropping it is the signal.
    _revoke: watch::Sender<()>,
}

pub struct Session {
    id: u64,
    revoked: watch::Receiver<()>,
    devices: Arc<Devices>,
}

impl Drop for Session {
    fn drop(&mut self) {
        self.devices.live.lock().remove(&self.id);
    }
}

impl Session {
    /// Returns once the device is removed.
    pub async fn revoked(&self) {
        ended(self.revoked.clone()).await
    }

    /// For [`ended`], without keeping the session open.
    pub fn signal(&self) -> watch::Receiver<()> {
        self.revoked.clone()
    }
}

/// Returns once the session `signal` came from is revoked or over.
pub async fn ended(mut signal: watch::Receiver<()>) {
    while signal.changed().await.is_ok() {}
}

/// Returns once the session is revoked; never without one (a password was used).
pub async fn revoked(session: Option<&Session>) {
    match session {
        Some(s) => s.revoked().await,
        None => std::future::pending().await,
    }
}

impl Devices {
    pub fn new(store: Store) -> Arc<Self> {
        let devices = Devices {
            store,
            live: Mutex::default(),
            next: AtomicU64::new(0),
            problem: Mutex::default(),
            touch_after: Mutex::default(),
        };
        // Says at startup if the file is damaged.
        devices.load();
        Arc::new(devices)
    }

    /// The devices in the file now; none, and an error in the log, if it can't be used.
    fn load(&self) -> Vec<Device> {
        let (devices, problem) = match self.store.load() {
            Ok(d) => (d, None),
            Err(e) => (Vec::new(), Some(e.to_string())),
        };
        let mut logged = self.problem.lock();
        if *logged != problem {
            match &problem {
                Some(e) => log::error!("{e}"),
                None => log::info!("the paired devices can be read again"),
            }
            *logged = problem;
        }
        devices
    }

    /// A session for the device with this key, if it's a paired one. Reads the file each
    /// time, so a removed device is refused even if nothing told this voxl.
    pub async fn admit(self: &Arc<Self>, key: &str) -> Option<Session> {
        let hash = key_hash(key)?;
        // Listed before the file is read: a removal comes either before the read, which
        // then doesn't find the device, or after, when `reload` finds this session.
        let session = self.open(hash);
        let this = self.clone();
        tokio::task::spawn_blocking(move || {
            let devices = this.load();
            let device = find(&devices, &hash)?;
            this.touch(&[device]);
            Some(session)
        })
        .await
        .ok()?
    }

    fn open(self: &Arc<Self>, hash: KeyHash) -> Session {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (revoke, revoked) = watch::channel(());
        self.live.lock().insert(
            id,
            Live {
                hash,
                _revoke: revoke,
            },
        );
        Session {
            id,
            revoked,
            devices: self.clone(),
        }
    }

    /// Reads the file again and revokes the sessions of devices that aren't in it. Only then
    /// notes the use of the others.
    pub fn reload(&self) {
        // Sessions opened from here on read the file for themselves.
        let open: Vec<(u64, KeyHash)> = self
            .live
            .lock()
            .iter()
            .map(|(id, l)| (*id, l.hash))
            .collect();
        let devices = self.load();
        let mut used = Vec::new();
        for (id, hash) in open {
            match find(&devices, &hash) {
                Some(device) => used.push(device),
                None => drop(self.live.lock().remove(&id)),
            }
        }
        self.touch(&used);
    }

    /// Writes the last-used times of those devices whose time on file is old. If the file is
    /// being changed, that's left for the next request or reload.
    fn touch(&self, used: &[&Device]) {
        let now = now();
        let due = used.iter().filter(|d| d.stale(now));
        let due: Vec<&str> = due.map(|d| d.id.as_str()).collect();
        if due.is_empty() || self.touch_after.lock().is_some_and(|t| Instant::now() < t) {
            return;
        }
        if let Err(e) = self.store.touch(&due) {
            log::warn!("can't note when a device was last used: {e}");
            *self.touch_after.lock() = Some(Instant::now() + Duration::from_secs(300));
        }
    }

    /// While devices are connected, reloads every second: that keeps last-used times
    /// current, and catches a removal the control channel (control.rs) couldn't pass on.
    pub async fn watch(self: Arc<Self>) {
        loop {
            tokio::time::sleep(Duration::from_secs(1)).await;
            if !self.live.lock().is_empty() {
                let this = self.clone();
                let _ = tokio::task::spawn_blocking(move || this.reload()).await;
            }
        }
    }
}

/// Runs a request made with a device key. If the device is removed meanwhile, the handler
/// is dropped, or the response cut short. Handlers find the session in the extensions.
pub async fn run(session: Session, mut req: Request, next: Next) -> Response {
    let session = Arc::new(session);
    req.extensions_mut().insert(session.clone());
    let res = tokio::select! {
        biased;
        _ = session.revoked() => return crate::login::refused("this device was removed"),
        res = next.run(req) => res,
    };
    // A WebSocket: its handler watches the session.
    if res.status() == StatusCode::SWITCHING_PROTOCOLS {
        return res;
    }
    let (mut parts, body) = res.into_parts();
    // The stream below doesn't know its length.
    if let Some(n) = body.size_hint().exact() {
        parts
            .headers
            .entry(header::CONTENT_LENGTH)
            .or_insert(n.into());
    }
    // Handed over in pieces, so a big response already in memory (a recording) can be cut
    // short too.
    const PIECE: usize = 64 << 10;
    let start = (body.into_data_stream(), bytes::Bytes::new(), session);
    let stream = futures_util::stream::unfold(Some(start), |state| async move {
        let (mut body, mut rest, session) = state?;
        let next = async {
            if rest.is_empty() {
                match body.next().await? {
                    Ok(data) => rest = data,
                    // Passed on, so a download that failed doesn't look finished.
                    Err(e) => return Some(Err(std::io::Error::other(e))),
                }
            }
            Some(Ok(rest.split_to(rest.len().min(PIECE))))
        };
        let piece = tokio::select! {
            biased;
            _ = session.revoked() => Some(Err(std::io::Error::other("the device was removed"))),
            piece = next => piece,
        }?;
        let state = piece.is_ok().then_some((body, rest, session));
        Some((piece, state))
    });
    Response::from_parts(parts, Body::from_stream(stream))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::devices::tests::Temp;
    use crate::login::{Login, OverTls, SignIn};
    use axum::extract::ConnectInfo;
    use axum::routing::get;
    use axum::{Extension, Router};
    use base64::Engine;
    use std::net::SocketAddr;
    use std::sync::LazyLock;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;

    /// Made up at runtime, as voxl makes one.
    static PASSWORD: LazyLock<String> = LazyLock::new(|| {
        format!(
            "{:x}",
            u128::from_le_bytes(crate::devices::random().unwrap())
        )
    });

    #[derive(Clone, Copy)]
    enum From {
        Tls,
        /// Plain HTTP from this address.
        Http(&'static str),
        Unknown,
    }

    /// A server with voxl's login in front of a few handlers.
    async fn serve(devices: &Arc<Devices>, from: From) -> SocketAddr {
        let endless = || async {
            Body::from_stream(futures_util::stream::repeat_with(|| {
                Ok::<_, std::io::Error>(bytes::Bytes::from(vec![0; 1000]))
            }))
        };
        let app = Router::new()
            .route("/ok", get(|| async { "ok" }))
            .route("/big", get(|| async { vec![7u8; 1_000_000] }))
            .route(
                "/broken",
                get(|| async {
                    Body::from_stream(futures_util::stream::iter([
                        Ok(bytes::Bytes::from("half")),
                        Err(std::io::Error::other("disk")),
                    ]))
                }),
            )
            .route("/endless", get(endless))
            .route("/never", get(std::future::pending::<()>))
            .layer(axum::middleware::from_fn_with_state(
                SignIn {
                    login: Arc::new(Login::new(None, PASSWORD.clone())),
                    devices: Some(devices.clone()),
                },
                crate::login::check,
            ));
        let app = match from {
            From::Tls => app.layer(Extension(OverTls)),
            From::Http(ip) => app.layer(Extension(ConnectInfo(SocketAddr::new(
                ip.parse().unwrap(),
                50000,
            )))),
            From::Unknown => app,
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await });
        addr
    }

    async fn open(to: SocketAddr, path: &str, authorization: &str) -> TcpStream {
        let mut s = TcpStream::connect(to).await.unwrap();
        let req = format!(
            "GET {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: {authorization}\r\nConnection: close\r\n\r\n"
        );
        s.write_all(req.as_bytes()).await.unwrap();
        s
    }

    /// The whole response, once the server is done with it.
    async fn read(mut s: TcpStream) -> Vec<u8> {
        let mut all = Vec::new();
        let _ = tokio::time::timeout(Duration::from_secs(10), s.read_to_end(&mut all))
            .await
            .expect("the response didn't end");
        all
    }

    async fn status(to: SocketAddr, path: &str, authorization: &str) -> u16 {
        let res = read(open(to, path, authorization).await).await;
        String::from_utf8_lossy(&res[9..12]).parse().unwrap()
    }

    fn setup() -> (Temp, Arc<Devices>) {
        let store = Temp::new();
        let devices = Devices::new(store.0.clone());
        (store, devices)
    }

    #[tokio::test]
    async fn sign_in_takes_a_device_key_only_as_bearer() {
        let (store, devices) = setup();
        let (_, key) = store.add("Mac").unwrap();
        let to = serve(&devices, From::Tls).await;
        let basic = |s: String| {
            let encoded = base64::engine::general_purpose::STANDARD.encode(s);
            format!("Basic {encoded}")
        };
        assert_eq!(status(to, "/ok", &format!("Bearer {key}")).await, 200);
        let last = if key.ends_with('0') { "1" } else { "0" };
        let wrong = format!("Bearer {}{last}", &key[..key.len() - 1]);
        assert_eq!(status(to, "/ok", &wrong).await, 401);
        assert_eq!(status(to, "/ok", &basic(format!(":{key}"))).await, 401);
        assert_eq!(status(to, &format!("/ok?token={key}"), "").await, 401);
        assert_eq!(status(to, "/ok", &key).await, 401);
        // The password keeps working every way it did.
        assert_eq!(
            status(to, "/ok", &format!("Bearer {}", *PASSWORD)).await,
            200
        );
        assert_eq!(
            status(to, "/ok", &basic(format!(":{}", *PASSWORD))).await,
            200
        );
        assert_eq!(
            status(to, &format!("/ok?token={}", *PASSWORD), "").await,
            200
        );
        assert_eq!(status(to, "/ok", "").await, 401);
        // Nothing is left behind once the requests are over.
        assert!(devices.live.lock().is_empty());
    }

    #[tokio::test]
    async fn plain_http_from_another_machine_takes_no_device_key() {
        let (store, devices) = setup();
        let (_, key) = store.add("Mac").unwrap();
        let key = format!("Bearer {key}");
        for (from, want) in [
            (From::Http("127.0.0.1"), 200),
            (From::Http("::1"), 200),
            (From::Http("::ffff:127.0.0.1"), 200),
            (From::Http("192.0.2.7"), 401),
            (From::Http("::ffff:192.0.2.7"), 401),
            (From::Unknown, 401),
        ] {
            let to = serve(&devices, from).await;
            assert_eq!(status(to, "/ok", &key).await, want);
            // That's only about device keys.
            assert_eq!(
                status(to, "/ok", &format!("Bearer {}", *PASSWORD)).await,
                200
            );
        }
    }

    #[tokio::test]
    async fn signing_in_does_not_wait_to_note_the_last_use() {
        let (store, devices) = setup();
        let (_, key) = store.add("Mac").unwrap();
        let changing = store.hold();
        let admit = devices.admit(&key);
        // Much less than waiting for the lock would take.
        let session = tokio::time::timeout(Duration::from_secs(2), admit).await;
        assert!(session.expect("waited for the lock").is_some());
        assert!(store.load().unwrap()[0].last_used.is_none());
        drop(changing);
        // Not forgotten, though.
        assert!(devices.admit(&key).await.is_some());
        assert!(store.load().unwrap()[0].last_used.is_some());
    }

    #[tokio::test]
    async fn a_removal_comes_before_noting_the_use_of_others() {
        let (store, devices) = setup();
        let (_, kept_key) = store.add("Kept").unwrap();
        let (gone, gone_key) = store.add("Gone").unwrap();
        let open = |key: &str, n| -> Vec<Session> {
            let hash = key_hash(key).unwrap();
            (0..n).map(|_| devices.open(hash)).collect()
        };
        // In no particular order, so some of the removed device's are bound to come late.
        let kept = open(&kept_key, 250);
        let gone_sessions = open(&gone_key, 20);
        store.remove(&gone.id).unwrap();
        let reloading = devices.clone();
        let reload = tokio::task::spawn_blocking(move || reloading.reload());
        tokio::time::timeout(Duration::from_secs(1), async {
            for s in &gone_sessions {
                s.revoked().await;
            }
        })
        .await
        .expect("still signed in");
        reload.await.unwrap();
        assert_eq!(devices.live.lock().len(), kept.len());
        assert!(store.load().unwrap()[0].last_used.is_some());
    }

    #[tokio::test]
    async fn a_damaged_file_lets_no_device_in() {
        let (store, devices) = setup();
        let (_, key) = store.add("Mac").unwrap();
        let key = format!("Bearer {key}");
        let to = serve(&devices, From::Tls).await;
        assert_eq!(status(to, "/ok", &key).await, 200);
        let connected = open(to, "/never", &key).await;
        while devices.live.lock().is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        std::fs::write(store.dir().join("voxl-devices.json"), "{").unwrap();
        assert_eq!(status(to, "/ok", &key).await, 401);
        assert_eq!(status(to, "/ok", "").await, 401);
        assert_eq!(
            status(to, "/ok", &format!("Bearer {}", *PASSWORD)).await,
            200
        );
        devices.reload();
        assert!(read(connected).await.starts_with(b"HTTP/1.1 401"));
    }

    #[tokio::test]
    async fn removing_a_device_cuts_off_only_its_requests() {
        let (store, devices) = setup();
        let (gone, gone_key) = store.add("Old Mac").unwrap();
        let (_, kept_key) = store.add("New Mac").unwrap();
        let (gone_key, kept_key) = (format!("Bearer {gone_key}"), format!("Bearer {kept_key}"));
        let to = serve(&devices, From::Tls).await;

        let waiting = open(to, "/never", &gone_key).await;
        let mut download = open(to, "/endless", &gone_key).await;
        let mut kept = open(to, "/endless", &kept_key).await;
        let mut buf = vec![0; 100_000];
        download.read_exact(&mut buf).await.unwrap();
        kept.read_exact(&mut buf).await.unwrap();
        while devices.live.lock().len() < 3 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }

        store.remove(&gone.id).unwrap();
        // Refused already, before anything told this process.
        assert_eq!(status(to, "/ok", &gone_key).await, 401);
        devices.reload();
        assert!(read(waiting).await.starts_with(b"HTTP/1.1 401"));
        // Ends, and without the final chunk that would make it look complete.
        assert!(!read(download).await.ends_with(b"\r\n0\r\n\r\n"));
        assert_eq!(devices.live.lock().len(), 1);
        for _ in 0..50 {
            kept.read_exact(&mut buf).await.unwrap();
        }
        assert_eq!(status(to, "/ok", &kept_key).await, 200);
    }

    #[tokio::test]
    async fn responses_reach_a_device_unchanged() {
        let (store, devices) = setup();
        let (_, key) = store.add("Mac").unwrap();
        let key = format!("Bearer {key}");
        let to = serve(&devices, From::Tls).await;
        let res = read(open(to, "/big", &key).await).await;
        assert!(res.ends_with(&[7u8; 1_000_000]));
        let head = String::from_utf8_lossy(&res[..res.len() - 1_000_000]).to_lowercase();
        assert!(head.contains("content-length: 1000000\r\n"));
        assert!(!head.contains("transfer-encoding"));
        // A failed download still looks failed.
        let broken = read(open(to, "/broken", &key).await).await;
        assert!(!broken.ends_with(b"\r\n0\r\n\r\n"));
    }
}
