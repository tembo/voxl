//! File transfer over plain HTTP, next to the stream: list a directory, download a
//! file or a folder (zipped on the fly), upload files, folders included. Everything is
//! confined to one root directory (the desktop user's home by default). Transfers use their own connections, so a large upload
//! or download never queues behind (or in front of) video frames.

use axum::body::Body;
use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use futures_util::StreamExt;
use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::UNIX_EPOCH;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub struct Files {
    pub root: PathBuf,
    pub upload: bool,
    pub download: bool,
    /// Directory (relative to root) the client opens first and uploads into by default.
    /// Created on the first upload if it does not exist yet.
    pub default_dir: String,
    /// 0 = unlimited.
    pub max_upload_bytes: u64,
    #[cfg(target_os = "linux")]
    pub drops: crate::file_drop::Batches,
}

/// Uploads must carry this header. Browsers only send custom headers cross-origin
/// after a CORS preflight, which we never answer, so other sites can't upload.
pub const UPLOAD_HEADER: &str = "x-voxl-upload";

type Q = Query<HashMap<String, String>>;

/// Folders the Files routes never read, list or write, wherever the root is: the portal
/// backend's restore token (portal/mod.rs) lives under $HOME, and with it anyone could
/// skip the desktop's consent dialog. Empty unless the portal backend runs.
#[cfg(all(target_os = "linux", feature = "portal"))]
static HIDDEN: parking_lot::Mutex<Vec<PathBuf>> = parking_lot::Mutex::new(Vec::new());

/// Keeps `dir` (and everything in it) out of the Files routes.
#[cfg(all(target_os = "linux", feature = "portal"))]
pub fn hide(dir: PathBuf) {
    HIDDEN.lock().push(dir);
}

/// The hidden folders as they are on disk now (they may not have existed when hidden).
#[cfg(all(target_os = "linux", feature = "portal"))]
fn hidden_dirs() -> Vec<PathBuf> {
    HIDDEN
        .lock()
        .iter()
        .flat_map(|d| [Some(d.clone()), d.canonicalize().ok()])
        .flatten()
        .collect()
}

/// `p` is, or is inside, one of `hidden`.
#[cfg(all(target_os = "linux", feature = "portal"))]
fn is_hidden(hidden: &[PathBuf], p: &Path) -> bool {
    hidden.iter().any(|d| p.starts_with(d))
}

/// `p`, as given or with its links resolved, is hidden.
#[cfg(all(target_os = "linux", feature = "portal"))]
fn is_hidden_path(p: &Path) -> bool {
    let hidden = hidden_dirs();
    !hidden.is_empty()
        && (is_hidden(&hidden, p) || p.canonicalize().is_ok_and(|c| is_hidden(&hidden, &c)))
}

fn err(code: StatusCode, msg: &str) -> Response {
    (
        code,
        [(header::CONTENT_TYPE, "application/json")],
        serde_json::json!({ "error": msg }).to_string(),
    )
        .into_response()
}

impl Files {
    /// Resolves a client path ("Downloads/report.pdf") under the root. Absolute paths and
    /// `..` are rejected; symlinks are followed only if they stay inside the root.
    // The error is the HTTP response to send, as is usual with axum.
    #[allow(clippy::result_large_err)]
    fn resolve(&self, rel: &str, must_exist: bool) -> Result<PathBuf, Response> {
        let bad = || err(StatusCode::BAD_REQUEST, "invalid path");
        let mut p = self.root.clone();
        for c in Path::new(rel).components() {
            match c {
                Component::Normal(s) => p.push(s),
                Component::CurDir => {}
                _ => return Err(bad()),
            }
        }
        if rel.contains('\0') {
            return Err(bad());
        }
        // As if it weren't there.
        #[cfg(all(target_os = "linux", feature = "portal"))]
        if is_hidden_path(&p) {
            return Err(err(StatusCode::NOT_FOUND, "not found"));
        }
        match p.canonicalize() {
            Ok(c) if c.starts_with(&self.root) => Ok(c),
            Ok(_) => Err(err(StatusCode::FORBIDDEN, "outside the shared folder")),
            Err(_) if !must_exist => Ok(p),
            Err(_) => Err(err(StatusCode::NOT_FOUND, "not found")),
        }
    }

    fn rel(&self, p: &Path) -> String {
        p.strip_prefix(&self.root)
            .map(|r| r.to_string_lossy().into_owned())
            .unwrap_or_default()
    }
}

pub async fn list(State(f): State<Arc<Files>>, Query(q): Q) -> Response {
    if !f.download && !f.upload {
        return err(StatusCode::FORBIDDEN, "file transfer is disabled");
    }
    let rel = q.get("path").map(String::as_str).unwrap_or("");
    let dir = match f.resolve(rel, rel != f.default_dir) {
        Ok(d) => d,
        Err(e) => return e,
    };
    let mut entries = Vec::new();
    #[cfg(all(target_os = "linux", feature = "portal"))]
    let hidden = hidden_dirs();
    match tokio::fs::read_dir(&dir).await {
        Ok(mut rd) => {
            while let Ok(Some(e)) = rd.next_entry().await {
                let name = e.file_name().to_string_lossy().into_owned();
                if name.starts_with('.') {
                    continue;
                }
                #[cfg(all(target_os = "linux", feature = "portal"))]
                if !hidden.is_empty()
                    && (is_hidden(&hidden, &e.path())
                        || tokio::fs::canonicalize(e.path())
                            .await
                            .is_ok_and(|c| is_hidden(&hidden, &c)))
                {
                    continue;
                }
                // Follow symlinks for type and size, as a file manager would, but
                // hide links that lead outside the shared folder.
                let Ok(md) = tokio::fs::metadata(e.path()).await else {
                    continue;
                };
                if e.file_type().await.is_ok_and(|t| t.is_symlink())
                    && !tokio::fs::canonicalize(e.path())
                        .await
                        .is_ok_and(|c| c.starts_with(&f.root))
                {
                    continue;
                }
                if !md.is_dir() && !md.is_file() {
                    continue;
                }
                let mtime = md
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                entries.push(serde_json::json!({ "name": name, "dir": md.is_dir(), "size": md.len(), "mtime": mtime }));
                if entries.len() >= 5000 {
                    break;
                }
            }
        }
        // The default upload folder may not exist until something is uploaded.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && rel == f.default_dir => {}
        Err(_) => return err(StatusCode::NOT_FOUND, "not a folder"),
    }
    let body =
        serde_json::json!({ "path": f.rel(&dir).trim_start_matches('/'), "entries": entries });
    (
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body.to_string(),
    )
        .into_response()
}

pub async fn download(State(f): State<Arc<Files>>, Query(q): Q) -> Response {
    if !f.download {
        return err(StatusCode::FORBIDDEN, "downloads are disabled");
    }
    let path = match f.resolve(q.get("path").map(String::as_str).unwrap_or(""), true) {
        Ok(p) => p,
        Err(e) => return e,
    };
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "Home".into());
    if tokio::fs::metadata(&path).await.is_ok_and(|m| m.is_dir()) {
        return zip_folder(path, name);
    }
    let Ok(file) = tokio::fs::File::open(&path).await else {
        return err(StatusCode::NOT_FOUND, "not found");
    };
    let Ok(md) = file.metadata().await else {
        return err(StatusCode::NOT_FOUND, "not found");
    };
    if !md.is_file() {
        return err(StatusCode::BAD_REQUEST, "not a file");
    }
    let stream = futures_util::stream::unfold(Some(file), |file| async move {
        let mut file = file?;
        let mut buf = Vec::with_capacity(256 << 10);
        match file.read_buf(&mut buf).await {
            Ok(0) => None,
            Ok(_) => Some((Ok::<_, std::io::Error>(bytes::Bytes::from(buf)), Some(file))),
            Err(e) => Some((Err(e), None)),
        }
    });
    let mut h = attachment(&name, "application/octet-stream");
    h.insert(header::CONTENT_LENGTH, md.len().into());
    (h, Body::from_stream(stream)).into_response()
}

/// Headers for a download saved as `name`.
fn attachment(name: &str, content_type: &'static str) -> HeaderMap {
    let ascii: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_graphic() && c != '"' && c != '\\' || c == ' ' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let disposition = format!(
        "attachment; filename=\"{ascii}\"; filename*=UTF-8''{}",
        pct_encode(name)
    );
    let mut h = HeaderMap::new();
    h.insert(header::CONTENT_TYPE, content_type.parse().unwrap());
    h.insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    if let Ok(v) = disposition.parse() {
        h.insert(header::CONTENT_DISPOSITION, v);
    }
    h
}

/// Streams a folder as a zip, built while it downloads: nothing is staged on disk and
/// memory stays at a few chunks however big the folder is. Symlinks are left out (they
/// could lead outside the shared folder, or loop).
fn zip_folder(dir: PathBuf, name: String) -> Response {
    let (tx, rx) = tokio::sync::mpsc::channel::<std::io::Result<bytes::Bytes>>(4);
    let top = name.clone();
    tokio::task::spawn_blocking(move || {
        let out = ChunkWriter {
            tx: tx.clone(),
            buf: Vec::with_capacity(CHUNK),
        };
        if let Err(e) = write_zip(&dir, &top, out) {
            log::warn!("zipping {}: {e}", dir.display());
            // Ends the response with an error, so the browser marks the download failed.
            let _ = tx.blocking_send(Err(std::io::Error::other(e.to_string())));
        }
    });
    let stream =
        futures_util::stream::unfold(rx, |mut rx| async move { rx.recv().await.map(|c| (c, rx)) });
    (
        attachment(&format!("{name}.zip"), "application/zip"),
        Body::from_stream(stream),
    )
        .into_response()
}

const CHUNK: usize = 256 << 10;

/// Hands the zip to the HTTP response in chunks; blocks while the client catches up.
struct ChunkWriter {
    tx: tokio::sync::mpsc::Sender<std::io::Result<bytes::Bytes>>,
    buf: Vec<u8>,
}

impl ChunkWriter {
    fn send(&mut self) -> std::io::Result<()> {
        if self.buf.is_empty() {
            return Ok(());
        }
        let chunk = std::mem::replace(&mut self.buf, Vec::with_capacity(CHUNK));
        self.tx
            .blocking_send(Ok(chunk.into()))
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::BrokenPipe, "download cancelled"))
    }
}

impl std::io::Write for ChunkWriter {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        self.buf.extend_from_slice(data);
        if self.buf.len() >= CHUNK {
            self.send()?;
        }
        Ok(data.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        self.send()
    }
}

impl Drop for ChunkWriter {
    fn drop(&mut self) {
        let _ = self.send();
    }
}

/// Formats that are already compressed: stored as they are rather than deflated again.
const COMPRESSED: &[&str] = &[
    "zip", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "br", "jar", "whl", "apk", "dmg", "iso",
    "jpg", "jpeg", "png", "gif", "webp", "avif", "heic", "mp3", "m4a", "aac", "ogg", "opus",
    "flac", "mp4", "m4v", "mov", "mkv", "webm", "avi", "woff", "woff2", "pdf", "docx", "xlsx",
    "pptx",
];

/// Zip time (local fields, no zone) for a modification time, read as UTC.
fn zip_time(t: std::time::SystemTime) -> Option<zip::DateTime> {
    let secs = t.duration_since(UNIX_EPOCH).ok()?.as_secs() as i64;
    let (days, rem) = (secs.div_euclid(86400), secs.rem_euclid(86400));
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u8;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u8;
    let year = (yoe + era * 400 + i64::from(month <= 2)) as u16;
    zip::DateTime::from_date_and_time(
        year,
        month,
        day,
        (rem / 3600) as u8,
        (rem % 3600 / 60) as u8,
        (rem % 60) as u8,
    )
    .ok()
}

fn write_zip(dir: &Path, top: &str, out: ChunkWriter) -> zip::result::ZipResult<()> {
    use zip::write::SimpleFileOptions;
    let mut z = zip::ZipWriter::new_stream(out);
    let base = SimpleFileOptions::default();
    #[cfg(all(target_os = "linux", feature = "portal"))]
    let hidden = hidden_dirs();
    let mut todo = vec![(dir.to_path_buf(), top.to_string())];
    while let Some((path, rel)) = todo.pop() {
        z.add_directory(format!("{rel}/"), base)?;
        let mut entries: Vec<_> = match std::fs::read_dir(&path) {
            Ok(rd) => rd.filter_map(Result::ok).collect(),
            // Unreadable folders are left empty rather than failing the whole download.
            Err(_) => continue,
        };
        entries.sort_by_key(|e| e.file_name());
        // Pushed in reverse so folders come out in name order.
        let mut dirs = Vec::new();
        for e in entries {
            let Ok(md) = e.path().symlink_metadata() else {
                continue;
            };
            let name = e.file_name().to_string_lossy().into_owned();
            let rel = format!("{rel}/{name}");
            #[cfg(all(target_os = "linux", feature = "portal"))]
            if is_hidden(&hidden, &e.path()) {
                continue;
            }
            if md.is_dir() {
                dirs.push((e.path(), rel));
                continue;
            }
            if !md.is_file() {
                continue;
            }
            let Ok(mut file) = std::fs::File::open(e.path()) else {
                continue;
            };
            let stored = Path::new(&name)
                .extension()
                .and_then(|x| x.to_str())
                .is_some_and(|x| COMPRESSED.contains(&x.to_ascii_lowercase().as_str()));
            let mut opts = base.large_file(md.len() >= u32::MAX as u64);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                opts = opts.unix_permissions(md.permissions().mode() & 0o777);
            }
            opts = if stored {
                opts.compression_method(zip::CompressionMethod::Stored)
            } else {
                // Fastest level: the VM's CPU is busy streaming the desktop.
                opts.compression_method(zip::CompressionMethod::Deflated)
                    .compression_level(Some(1))
            };
            if let Some(t) = md.modified().ok().and_then(zip_time) {
                opts = opts.last_modified_time(t);
            }
            z.start_file(rel, opts)?;
            std::io::copy(&mut file, &mut z)?;
        }
        todo.extend(dirs.into_iter().rev());
    }
    z.finish()?;
    Ok(())
}

fn pct_encode(s: &str) -> String {
    s.bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect()
}

/// A plain file name: no separators, no `.`/`..`, no control characters.
fn clean_name(name: &str) -> Option<&str> {
    let name = name.trim();
    let ok = !name.is_empty()
        && name != "."
        && name != ".."
        && name.len() <= 255
        && !name
            .chars()
            .any(|c| c == '/' || c == '\\' || c.is_control());
    ok.then_some(name)
}

/// `name`, or `name (1).ext`, `name (2).ext`, ... if taken.
fn unique(dir: &Path, name: &str) -> PathBuf {
    let p = dir.join(name);
    if !p.exists() {
        return p;
    }
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => (&name[..i], &name[i..]),
        _ => (name, ""),
    };
    (1..)
        .map(|n| dir.join(format!("{stem} ({n}){ext}")))
        .find(|p| !p.exists())
        .unwrap()
}

static UPLOADS: AtomicU64 = AtomicU64::new(0);

pub async fn upload(
    State(f): State<Arc<Files>>,
    Query(q): Q,
    headers: HeaderMap,
    body: Body,
) -> Response {
    if !f.upload {
        return err(StatusCode::FORBIDDEN, "uploads are disabled");
    }
    if !headers.contains_key(UPLOAD_HEADER) {
        return err(StatusCode::FORBIDDEN, "missing upload header");
    }
    let Some(name) = q.get("name").and_then(|n| clean_name(n)) else {
        return err(StatusCode::BAD_REQUEST, "invalid file name");
    };
    let rel = q
        .get("path")
        .cloned()
        .unwrap_or_else(|| f.default_dir.clone());
    let dir = match f.resolve(&rel, rel != f.default_dir) {
        Ok(d) => d,
        Err(e) => return e,
    };
    if rel == f.default_dir && tokio::fs::create_dir_all(&dir).await.is_err() {
        return err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "cannot create the upload folder",
        );
    }
    if !dir.is_dir() {
        return err(StatusCode::NOT_FOUND, "not a folder");
    }
    // Folder uploads: `sub` is the file's folder inside the upload ("Photos/2024"),
    // created as needed. Folders that already exist are merged into.
    let sub = q.get("sub").map(String::as_str).unwrap_or("");
    let mut dir = dir;
    for part in sub.split('/').filter(|p| !p.is_empty()) {
        let Some(p) = clean_name(part) else {
            return err(StatusCode::BAD_REQUEST, "invalid folder name");
        };
        // One level at a time, checking each existing step: a symlink on the way could
        // lead outside the shared folder, and nothing may be created out there. `dir` is
        // canonical and `p` a single plain name (clean_name rejects `.` and `..`).
        let next = dir.join(p);
        #[cfg(all(target_os = "linux", feature = "portal"))]
        if is_hidden(&hidden_dirs(), &next) {
            return err(StatusCode::NOT_FOUND, "not found");
        }
        if let Err(e) = tokio::fs::create_dir(&next).await {
            if e.kind() != std::io::ErrorKind::AlreadyExists {
                return err(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    &format!("cannot create the folder: {e}"),
                );
            }
        }
        match tokio::fs::canonicalize(&next).await {
            #[cfg(all(target_os = "linux", feature = "portal"))]
            Ok(c) if is_hidden(&hidden_dirs(), &c) => {
                return err(StatusCode::NOT_FOUND, "not found")
            }
            Ok(c) if c.starts_with(&f.root) && c.is_dir() => dir = c,
            Ok(c) if c.starts_with(&f.root) => {
                return err(StatusCode::CONFLICT, "a file is in the way of the folder")
            }
            _ => return err(StatusCode::FORBIDDEN, "outside the shared folder"),
        }
    }
    // Write to a hidden temporary file and rename once complete, so nothing in the
    // VM sees (or opens) a half-uploaded file.
    let part = dir.join(format!(
        ".{name}.{}-{}.part",
        std::process::id(),
        UPLOADS.fetch_add(1, Ordering::Relaxed)
    ));
    let mut out = match tokio::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&part)
        .await
    {
        Ok(o) => o,
        Err(e) => {
            return err(
                StatusCode::INTERNAL_SERVER_ERROR,
                &format!("cannot write: {e}"),
            )
        }
    };
    let mut written: u64 = 0;
    let mut stream = body.into_data_stream();
    let result: Result<(), Response> = async {
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|_| err(StatusCode::BAD_REQUEST, "upload interrupted"))?;
            written += chunk.len() as u64;
            if f.max_upload_bytes > 0 && written > f.max_upload_bytes {
                return Err(err(StatusCode::PAYLOAD_TOO_LARGE, "file is too large"));
            }
            out.write_all(&chunk).await.map_err(|e| {
                err(
                    StatusCode::INSUFFICIENT_STORAGE,
                    &format!("cannot write: {e}"),
                )
            })?;
        }
        out.flush().await.map_err(|e| {
            err(
                StatusCode::INSUFFICIENT_STORAGE,
                &format!("cannot write: {e}"),
            )
        })?;
        Ok(())
    }
    .await;
    #[cfg(target_os = "linux")]
    let drop_file = headers
        .get(crate::file_drop::BATCH_HEADER)
        .and_then(|h| h.to_str().ok());
    #[cfg(target_os = "linux")]
    let uploaded_metadata = if result.is_ok() && drop_file.is_some() {
        out.metadata().await.ok()
    } else {
        None
    };
    drop(out);
    if let Err(e) = result {
        let _ = tokio::fs::remove_file(&part).await;
        return e;
    }
    let dest = unique(&dir, name);
    if let Err(e) = tokio::fs::rename(&part, &dest).await {
        let _ = tokio::fs::remove_file(&part).await;
        return err(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("cannot save: {e}"),
        );
    }
    log::info!("uploaded {} ({written} bytes)", dest.display());
    let body = serde_json::json!({ "path": f.rel(&dest).trim_start_matches('/'), "size": written });
    #[cfg(target_os = "linux")]
    let body = {
        let mut body = body;
        if let Some((batch, metadata)) = drop_file.zip(uploaded_metadata) {
            if let Some(receipt) = f.drops.record(batch, dest, &metadata) {
                body["dropReceipt"] = receipt.into();
            }
        }
        body
    };
    (
        [(header::CONTENT_TYPE, "application/json")],
        body.to_string(),
    )
        .into_response()
}

#[cfg(all(test, target_os = "linux", feature = "portal"))]
mod tests {
    use super::*;

    async fn json(r: Response) -> (StatusCode, serde_json::Value) {
        let code = r.status();
        let b = axum::body::to_bytes(r.into_body(), usize::MAX)
            .await
            .unwrap();
        (code, serde_json::from_slice(&b).unwrap_or_default())
    }

    fn q(pairs: &[(&str, &str)]) -> Q {
        Query(
            pairs
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
        )
    }

    #[tokio::test]
    async fn the_portal_token_folder_is_never_served() {
        let root = std::env::temp_dir().join(format!("voxl-files-hide-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let state = root.join(".local/state");
        std::fs::create_dir_all(state.join("voxl")).unwrap();
        std::fs::write(state.join("voxl/portal-restore-token"), "secret").unwrap();
        std::fs::write(state.join("other"), "fine").unwrap();
        // A link to it from a visible folder.
        std::os::unix::fs::symlink(state.join("voxl"), root.join("link")).unwrap();
        let root = root.canonicalize().unwrap();
        hide(root.join(".local/state/voxl"));
        let f = Arc::new(Files {
            drops: Default::default(),
            root: root.clone(),
            upload: true,
            download: true,
            default_dir: "Downloads".into(),
            max_upload_bytes: 0,
        });
        for path in [
            ".local/state/voxl",
            ".local/state/voxl/portal-restore-token",
            "link/portal-restore-token",
            "link",
        ] {
            let (code, _) = json(download(State(f.clone()), q(&[("path", path)])).await).await;
            assert_eq!(code, StatusCode::NOT_FOUND, "download {path}");
            let (code, _) = json(list(State(f.clone()), q(&[("path", path)])).await).await;
            assert_eq!(code, StatusCode::NOT_FOUND, "list {path}");
        }
        // Its parent lists without it.
        let (code, body) = json(list(State(f.clone()), q(&[("path", ".local/state")])).await).await;
        assert_eq!(code, StatusCode::OK);
        let names: Vec<_> = body["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["name"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(names, vec!["other"]);
        // A zip of a folder above it leaves it out.
        let r = download(State(f.clone()), q(&[("path", ".local")])).await;
        assert_eq!(r.status(), StatusCode::OK);
        let zip = axum::body::to_bytes(r.into_body(), usize::MAX)
            .await
            .unwrap();
        let has = |needle: &[u8]| zip.windows(needle.len()).any(|w| w == needle);
        assert!(has(b"state/other"));
        assert!(!has(b"portal-restore-token") && !has(b"secret") && !has(b"state/voxl"));
        // Nothing can be written into it, directly or as a folder upload.
        let mut h = HeaderMap::new();
        h.insert(UPLOAD_HEADER, "1".parse().unwrap());
        for p in [
            &[("path", ".local/state/voxl"), ("name", "x")][..],
            &[("path", ".local/state"), ("name", "x"), ("sub", "voxl")][..],
            &[("path", "link"), ("name", "x")][..],
        ] {
            let r = upload(State(f.clone()), q(p), h.clone(), Body::from("x")).await;
            assert_eq!(r.status(), StatusCode::NOT_FOUND, "upload {p:?}");
        }
        let names: Vec<_> = std::fs::read_dir(root.join(".local/state/voxl"))
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(
            names,
            vec![std::ffi::OsString::from("portal-restore-token")]
        );
        std::fs::remove_dir_all(&root).unwrap();
    }
}
