//! One-shot file drop batches. Uploads remain available even if a batch expires or
//! the intended receiver moves. A caller never supplies host paths to hand off.
use crate::{files::UPLOAD_HEADER, server::AppState, xdnd};
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::Deserialize;
use std::{
    collections::HashMap,
    fs::Metadata,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::atomic::Ordering,
    time::{Duration, Instant},
};

pub(crate) const BATCH_HEADER: &str = "x-voxl-drop-batch";
const BATCH_TTL: Duration = Duration::from_secs(600);
const MAX_BATCHES: usize = 64;
const MAX_FILES: usize = 256;

#[derive(Default)]
pub(crate) struct Batches(parking_lot::Mutex<HashMap<String, Batch>>);

struct Batch {
    since: Instant,
    target: xdnd::Target,
    files: HashMap<String, SavedFile>,
}

struct SavedFile {
    path: PathBuf,
    dev: u64,
    ino: u64,
}

impl SavedFile {
    fn verified_path(self, root: &Path) -> Option<PathBuf> {
        let canonical = self.path.canonicalize().ok()?;
        let metadata = canonical.metadata().ok()?;
        (canonical == self.path
            && canonical.starts_with(root)
            && metadata.is_file()
            && metadata.dev() == self.dev
            && metadata.ino() == self.ino)
            .then_some(canonical)
    }
}

fn nonce() -> Option<String> {
    use std::fmt::Write;
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).ok()?;
    let mut hex = String::with_capacity(32);
    for byte in bytes {
        write!(hex, "{byte:02x}").ok()?;
    }
    Some(hex)
}

impl Batches {
    fn start(&self, target: xdnd::Target) -> Option<String> {
        let id = nonce()?;
        let mut batches = self.0.lock();
        batches.retain(|_, b| b.since.elapsed() < BATCH_TTL);
        if batches.len() >= MAX_BATCHES {
            return None;
        }
        batches.insert(
            id.clone(),
            Batch {
                since: Instant::now(),
                target,
                files: HashMap::new(),
            },
        );
        Some(id)
    }

    pub(crate) fn record(&self, id: &str, path: PathBuf, metadata: &Metadata) -> Option<String> {
        let mut batches = self.0.lock();
        let batch = batches.get_mut(id)?;
        if batch.since.elapsed() >= BATCH_TTL || batch.files.len() >= MAX_FILES {
            return None;
        }
        let receipt = nonce()?;
        batch.files.insert(
            receipt.clone(),
            SavedFile {
                path,
                dev: metadata.dev(),
                ino: metadata.ino(),
            },
        );
        Some(receipt)
    }

    fn claim(&self, id: &str, receipts: &[String]) -> Option<(xdnd::Target, Vec<SavedFile>)> {
        let mut batch = self.0.lock().remove(id)?;
        if batch.since.elapsed() >= BATCH_TTL {
            return None;
        }
        let files = receipts
            .iter()
            .map(|receipt| batch.files.remove(receipt))
            .collect::<Option<Vec<_>>>()?;
        Some((batch.target, files))
    }
}

#[derive(Deserialize)]
pub(crate) struct Point {
    x: i16,
    y: i16,
}

#[derive(Deserialize)]
pub(crate) struct Handoff {
    batch: String,
    receipts: Vec<String>,
}

/// XDND is X11's: on the portal backend there is nothing to drop into.
fn allowed(s: &AppState, headers: &HeaderMap) -> bool {
    s.backend.is_x11() && !s.read_only && s.files.upload && headers.contains_key(UPLOAD_HEADER)
}

pub(crate) async fn start(
    State(s): State<AppState>,
    headers: HeaderMap,
    Json(point): Json<Point>,
) -> Result<Json<serde_json::Value>, StatusCode> {
    if !allowed(&s, &headers) {
        return Err(StatusCode::FORBIDDEN);
    }
    let w = s.hub.width.load(Ordering::Relaxed);
    let h = s.hub.height.load(Ordering::Relaxed);
    if point.x < 0 || point.y < 0 || point.x as u32 >= w || point.y as u32 >= h {
        return Err(StatusCode::BAD_REQUEST);
    }
    let batch = tokio::task::spawn_blocking(move || {
        let target = xdnd::capture_target(s.backend.x11_display(), point.x, point.y)?;
        s.files.drops.start(target)
    })
    .await
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(serde_json::json!({ "batch": batch })))
}

pub(crate) async fn finish(
    State(s): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<Handoff>,
) -> Result<Json<serde_json::Value>, StatusCode> {
    if !allowed(&s, &headers) {
        return Err(StatusCode::FORBIDDEN);
    }
    if req.receipts.len() > MAX_FILES {
        return Err(StatusCode::BAD_REQUEST);
    }
    let (target, files) = s
        .files
        .drops
        .claim(&req.batch, &req.receipts)
        .ok_or(StatusCode::BAD_REQUEST)?;
    if files.is_empty() {
        return Ok(Json(serde_json::json!({ "dropped": false })));
    }
    // One XDnD selection per display. Don't queue stale drop coordinates.
    static DROP: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(1);
    let permit = DROP.try_acquire().map_err(|_| StatusCode::CONFLICT)?;
    let dropped = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        let paths = files
            .into_iter()
            .map(|file| file.verified_path(&s.files.root))
            .collect::<Option<Vec<_>>>()?;
        xdnd::drop_files(s.backend.x11_display(), &paths, target)
    })
    .await
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
    .unwrap_or(false);
    Ok(Json(serde_json::json!({ "dropped": dropped })))
}
