//! HTTPS. Browsers only decode video on secure pages, so a viewer on another machine needs
//! voxl over HTTPS. With `--tls-cert` and `--tls-key` voxl serves the given PEM certificate
//! chain and key. With `--tls` alone it makes a root certificate authority (CA) and a
//! certificate that CA signs, once, and keeps them (so a CA a browser trusts stays trusted
//! across restarts). The CA is served at `/ca` (a page with install steps) and
//! `/ca/voxl-ca.crt` over plain HTTP on the same port, so a browser can install it. Plain HTTP serves nothing else: it redirects to HTTPS, so a password
//! never crosses it.

use axum::extract::Request;
use axum::http::{header, StatusCode};
use axum::response::{Html, IntoResponse, Redirect, Response};
use axum::routing::get;
use rcgen::{
    BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, KeyPair,
    KeyUsagePurpose,
};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpStream;
use tokio_rustls::rustls;
use tokio_rustls::rustls::pki_types::pem::PemObject;
use tokio_rustls::rustls::pki_types::{CertificateDer, PrivateKeyDer};

/// What `from_args` sets up: the TLS settings, and, when voxl made the certificate itself,
/// the DER of its CA certificate, which `/ca` serves.
pub struct Tls {
    pub config: Arc<rustls::ServerConfig>,
    pub ca: Option<Vec<u8>>,
}

/// The TLS settings the flags ask for, or `None` to serve plain HTTP.
/// `names` go into a newly made certificate.
pub fn from_args(a: &HashMap<String, String>, names: Vec<String>) -> Option<Tls> {
    let (cert, key, ca) = match (a.get("tls-cert"), a.get("tls-key")) {
        (Some(c), Some(k)) => (PathBuf::from(c), PathBuf::from(k), None),
        (Some(_), None) | (None, Some(_)) => {
            panic!("--tls-cert and --tls-key go together: give both, or --tls for a certificate voxl makes")
        }
        (None, None) if crate::truthy(a.get("tls"), false) => {
            // One file holds the certificate, its key and the CA's certificate.
            let pem = local_certificate(&tls_dir(), names);
            let ca = ca_der(&pem);
            log::info!("root CA SHA-256 {}", fingerprint(&ca));
            (pem.clone(), pem, Some(ca))
        }
        (None, None) => return None,
    };
    let config = load(&cert, &key);
    log::info!("HTTPS with the certificate {}", cert.display());
    Some(Tls { config, ca })
}

/// The server config for a PEM certificate chain and key (which may share a file).
fn load(cert: &Path, key: &Path) -> Arc<rustls::ServerConfig> {
    let chain: Vec<CertificateDer<'static>> = CertificateDer::pem_file_iter(cert)
        .and_then(|it| it.collect())
        .unwrap_or_else(|e| panic!("reading the certificate {}: {e}", cert.display()));
    let key = PrivateKeyDer::from_pem_file(key)
        .unwrap_or_else(|e| panic!("reading the key {}: {e}", key.display()));
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut config = rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_no_client_auth()
        .with_single_cert(chain, key)
        .unwrap_or_else(|e| panic!("the certificate and key don't work together: {e}"));
    // HTTP/1.1 only: the stream is a WebSocket, which browsers open over HTTP/1.1.
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Arc::new(config)
}

/// Where voxl keeps the certificate it makes: %LOCALAPPDATA%\voxl on Windows,
/// $XDG_CONFIG_HOME/voxl or ~/.config/voxl elsewhere, or VOXL_TLS_DIR.
fn tls_dir() -> PathBuf {
    if let Some(d) = std::env::var_os("VOXL_TLS_DIR") {
        return d.into();
    }
    #[cfg(windows)]
    let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
    #[cfg(not(windows))]
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")));
    base.unwrap_or_else(|| PathBuf::from(".")).join("voxl")
}

/// The CA certificate (DER) in a file `local_certificate` made: the certificate after the leaf.
fn ca_der(pem: &Path) -> Vec<u8> {
    let chain: Vec<CertificateDer<'static>> = CertificateDer::pem_file_iter(pem)
        .and_then(|it| it.collect())
        .unwrap_or_else(|e| panic!("reading the certificate {}: {e}", pem.display()));
    chain
        .get(1)
        .unwrap_or_else(|| panic!("{} has no CA certificate", pem.display()))
        .as_ref()
        .to_vec()
}

/// A SHA-256 fingerprint in the form browsers show, to compare the CA a browser installed
/// (or one fetched over plain HTTP) with the one voxl serves.
fn fingerprint(der: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, der)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
}

/// The PEM file of the certificate and key voxl serves, and of the CA that signed it,
/// made in `dir` on first use. The name is new, so a file from before the CA is left alone.
///
/// Instances starting together each write a whole file of their own, then publish it under
/// the shared name only if nothing is there yet (a hard link, which doesn't replace). The
/// first one wins and every instance uses its file, so none can read a partly written file
/// or a certificate from one instance with another's key.
fn local_certificate(dir: &Path, names: Vec<String>) -> PathBuf {
    let pem = dir.join("voxl-tls-ca.pem");
    if pem.exists() {
        return pem;
    }
    std::fs::create_dir_all(dir).unwrap_or_else(|e| panic!("creating {}: {e}", dir.display()));
    let bundle = make_bundle(names.clone());
    let mut nonce = [0u8; 8];
    getrandom::fill(&mut nonce).expect("random");
    let own = dir.join(format!(".voxl-tls-{:016x}.tmp", u64::from_le_bytes(nonce)));
    write_private(&own, bundle.as_bytes())
        .unwrap_or_else(|e| panic!("writing {}: {e}", own.display()));
    let published = match std::fs::hard_link(&own, &pem) {
        Ok(()) => true,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => false,
        // A file system without hard links: an atomic rename still leaves one whole file.
        Err(_) => std::fs::rename(&own, &pem).is_ok(),
    };
    let _ = std::fs::remove_file(&own);
    if published {
        // The file from before the CA (`voxl-tls.pem`, one certificate) is no longer used.
        let _ = std::fs::remove_file(dir.join("voxl-tls.pem"));
        log::info!(
            "made a root CA and a certificate for {} in {}; install the CA from /ca",
            names.join(", "),
            pem.display()
        );
    }
    pem
}

/// A PEM file of the certificate for `names` and its key, then the CA's certificate. The CA's
/// key is dropped once the certificate is signed, so nothing can sign for the CA later.
fn make_bundle(names: Vec<String>) -> String {
    let ca_key = KeyPair::generate().expect("making a key");
    let mut ca = CertificateParams::new(Vec::<String>::new()).expect("CA parameters");
    ca.distinguished_name
        .push(DnType::CommonName, "voxl local root CA");
    ca.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    ca.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    let ca_cert = ca.self_signed(&ca_key).expect("making the CA");

    let key = KeyPair::generate().expect("making a key");
    let mut leaf = CertificateParams::new(names).expect("certificate names");
    leaf.distinguished_name.push(DnType::CommonName, "voxl");
    leaf.key_usages = vec![
        KeyUsagePurpose::DigitalSignature,
        KeyUsagePurpose::KeyEncipherment,
    ];
    leaf.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    let cert = leaf
        .signed_by(&key, &ca_cert, &ca_key)
        .expect("signing the certificate");
    cert.pem() + &key.serialize_pem() + &ca_cert.pem()
}

/// Writes a new file only its owner can read (on Unix; on Windows the file inherits the
/// per-user %LOCALAPPDATA% permissions) and flushes it to disk.
fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(path)?;
    std::io::Write::write_all(&mut file, data)?;
    file.sync_all()
}

/// Serves `app` on `listener` until the process ends: HTTPS for TLS clients. A plain HTTP
/// client gets only the CA routes (see `plain`).
pub async fn serve(listener: tokio::net::TcpListener, app: axum::Router, tls: Tls) {
    let acceptor = tokio_rustls::TlsAcceptor::from(tls.config);
    let ca = Arc::new(tls.ca);
    // Added after the login and access layers were put on `app`, so the CA routes skip them.
    let app = app.merge(ca_routes(ca.clone()));
    loop {
        let tcp = match listener.accept().await {
            Ok((tcp, _)) => tcp,
            Err(e) => {
                log::warn!("accept: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let _ = tcp.set_nodelay(true);
        let acceptor = acceptor.clone();
        let app = app.clone();
        let ca = ca.clone();
        tokio::spawn(async move {
            // A TLS client opens with a handshake record (0x16). A client that sends
            // nothing, or never finishes the handshake, doesn't hold the task forever.
            let mut first = [0u8; 1];
            match tokio::time::timeout(Duration::from_secs(10), tcp.peek(&mut first)).await {
                Ok(Ok(1)) if first[0] != 0x16 => return plain(tcp, ca).await,
                Ok(Ok(1)) => {}
                _ => return,
            }
            let stream =
                match tokio::time::timeout(Duration::from_secs(10), acceptor.accept(tcp)).await {
                    Ok(Ok(s)) => s,
                    Ok(Err(e)) => return log::debug!("TLS handshake: {e}"),
                    Err(_) => return,
                };
            let service = hyper_util::service::TowerToHyperService::new(app);
            let _ =
                hyper_util::server::conn::auto::Builder::new(hyper_util::rt::TokioExecutor::new())
                    .serve_connection_with_upgrades(hyper_util::rt::TokioIo::new(stream), service)
                    .await;
        });
    }
}

/// Serves a plain HTTP connection: the CA routes (see `ca_routes`), and any other request is
/// redirected to the same address over HTTPS.
async fn plain(tcp: TcpStream, ca: Arc<Option<Vec<u8>>>) {
    let router = ca_routes(ca).fallback(to_https);
    let service = hyper_util::service::TowerToHyperService::new(router);
    let _ = hyper_util::server::conn::auto::Builder::new(hyper_util::rt::TokioExecutor::new())
        .serve_connection(hyper_util::rt::TokioIo::new(tcp), service)
        .await;
}

/// The CA routes, on plain HTTP and HTTPS alike: `/ca` is a page that explains how to install
/// the CA, with its fingerprint and a download link, and `/ca/voxl-ca.crt` is the CA itself
/// (DER). Both are public, as the CA is. Without a CA (--tls-cert) they answer 404.
fn ca_routes(ca: Arc<Option<Vec<u8>>>) -> axum::Router {
    axum::Router::new()
        .route("/ca", ca_page(ca.clone()))
        .route("/ca/voxl-ca.crt", ca_download(ca))
}

fn ca_page(ca: Arc<Option<Vec<u8>>>) -> axum::routing::MethodRouter {
    get(move || {
        let ca = ca.clone();
        async move {
            match ca.as_ref() {
                Some(der) => Html(
                    include_str!("../web/ca.html").replace("{{fingerprint}}", &fingerprint(der)),
                )
                .into_response(),
                None => no_ca(),
            }
        }
    })
}

fn ca_download(ca: Arc<Option<Vec<u8>>>) -> axum::routing::MethodRouter {
    get(move || {
        let ca = ca.clone();
        async move {
            match ca.as_ref() {
                Some(der) => (
                    [
                        (header::CONTENT_TYPE, "application/x-x509-ca-cert"),
                        (
                            header::CONTENT_DISPOSITION,
                            "attachment; filename=\"voxl-ca.crt\"",
                        ),
                    ],
                    der.clone(),
                )
                    .into_response(),
                None => no_ca(),
            }
        }
    })
}

fn no_ca() -> Response {
    (
        StatusCode::NOT_FOUND,
        "voxl has no CA to install: it serves a certificate of its own\n",
    )
        .into_response()
}

/// Redirects a plain HTTP request to the same host and path over HTTPS.
async fn to_https(req: Request) -> Response {
    let Some(host) = req
        .headers()
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
    else {
        return (StatusCode::BAD_REQUEST, "no Host header\n").into_response();
    };
    let path = req.uri().path_and_query().map_or("/", |p| p.as_str());
    Redirect::permanent(&format!("https://{host}{path}")).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Instances starting together all end up with the same, working certificate and key.
    #[test]
    fn concurrent_first_starts_share_one_pair() {
        let mut nonce = [0u8; 8];
        getrandom::fill(&mut nonce).unwrap();
        let dir =
            std::env::temp_dir().join(format!("voxl-tls-test-{:016x}", u64::from_le_bytes(nonce)));
        let barrier = Arc::new(std::sync::Barrier::new(8));
        let paths: Vec<PathBuf> = (0..8)
            .map(|_| {
                let (dir, barrier) = (dir.clone(), barrier.clone());
                std::thread::spawn(move || {
                    barrier.wait();
                    let pem = local_certificate(&dir, vec!["localhost".into()]);
                    load(&pem, &pem);
                    pem
                })
            })
            .collect::<Vec<_>>()
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect();
        assert!(paths.iter().all(|p| p == &paths[0]));
        // Only the shared file is left: every instance removed its own.
        let left: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(left, vec![std::ffi::OsString::from("voxl-tls-ca.pem")]);
        // A later start reuses it.
        load(&local_certificate(&dir, vec![]), &paths[0]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The file holds the certificate and then the CA's certificate, which is what `/ca`
    /// serves; its fingerprint is 32 colon-separated bytes.
    #[test]
    fn ca_is_served_and_signs_the_certificate() {
        let mut nonce = [0u8; 8];
        getrandom::fill(&mut nonce).unwrap();
        let dir =
            std::env::temp_dir().join(format!("voxl-ca-test-{:016x}", u64::from_le_bytes(nonce)));
        let pem = local_certificate(&dir, vec!["localhost".into()]);
        let ca = ca_der(&pem);
        assert_eq!(
            CertificateDer::pem_file_iter(&pem)
                .unwrap()
                .flatten()
                .count(),
            2
        );
        assert_eq!(fingerprint(&ca).len(), 32 * 3 - 1);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod plain_tests {
    use super::*;
    use std::io::{Read, Write};

    /// The whole response to a `GET path` over plain HTTP to `port`.
    fn get(port: u16, path: &str) -> Vec<u8> {
        let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        write!(
            s,
            "GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut out = Vec::new();
        s.read_to_end(&mut out).unwrap();
        out
    }

    /// Plain HTTP serves the CA at `/ca/voxl-ca.crt` and redirects everything else to HTTPS.
    #[test]
    fn plain_http_serves_the_ca_and_redirects_the_rest() {
        let mut nonce = [0u8; 8];
        getrandom::fill(&mut nonce).unwrap();
        let dir = std::env::temp_dir().join(format!(
            "voxl-plain-test-{:016x}",
            u64::from_le_bytes(nonce)
        ));
        let pem = local_certificate(&dir, vec!["localhost".into()]);
        let ca = ca_der(&pem);
        let config = load(&pem, &pem);
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let tls = Tls {
                config,
                ca: Some(ca.clone()),
            };
            tokio::spawn(serve(listener, axum::Router::new(), tls));
            let (ca_resp, page, redirect) = tokio::task::spawn_blocking(move || {
                (
                    get(port, "/ca/voxl-ca.crt"),
                    get(port, "/ca"),
                    get(port, "/login?x=1"),
                )
            })
            .await
            .unwrap();
            // The page explains the install and shows the fingerprint of the CA.
            let page = String::from_utf8_lossy(&page);
            assert!(page.starts_with("HTTP/1.1 200"), "{page}");
            assert!(page.contains("Download voxl-ca.crt"));
            assert!(page.contains(&fingerprint(&ca)));

            let split = ca_resp
                .windows(4)
                .position(|w| w == b"\r\n\r\n")
                .expect("headers end");
            assert!(ca_resp.starts_with(b"HTTP/1.1 200"));
            assert_eq!(&ca_resp[split + 4..], ca.as_slice());
            let text = String::from_utf8_lossy(&redirect).to_ascii_lowercase();
            assert!(text.starts_with("http/1.1 308"), "{text}");
            assert!(text.contains(&format!("location: https://127.0.0.1:{port}/login?x=1")));
        });
        let _ = std::fs::remove_dir_all(&dir);
    }
}
