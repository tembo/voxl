//! HTTPS. Browsers only decode video on secure pages, so a viewer on another machine needs
//! voxl over HTTPS. With `--tls-cert` and `--tls-key` voxl serves the given PEM certificate
//! chain and key; with `--tls` alone it makes a self-signed certificate once, keeps it (so a
//! browser's exception for it lasts across restarts) and serves that.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio_rustls::rustls;
use tokio_rustls::rustls::pki_types::pem::PemObject;
use tokio_rustls::rustls::pki_types::{CertificateDer, PrivateKeyDer};

/// Loaded TLS server configuration and the leaf certificate's short SHA-256 fingerprint.
pub struct Tls {
    pub config: Arc<rustls::ServerConfig>,
    /// First 16 lowercase hex digits of the SHA-256 of the leaf certificate voxl serves
    /// (same bytes as `openssl x509 -fingerprint -sha256`).
    pub fingerprint: String,
    /// The whole SHA-256 of that certificate.
    pub sha256: [u8; 32],
}

/// The TLS settings the flags ask for, or `None` to serve plain HTTP.
/// `names` go into a newly made self-signed certificate.
pub fn from_args(a: &HashMap<String, String>, names: Vec<String>) -> Option<Tls> {
    let (cert, key) = match (a.get("tls-cert"), a.get("tls-key")) {
        (Some(c), Some(k)) => (PathBuf::from(c), PathBuf::from(k)),
        (Some(_), None) | (None, Some(_)) => {
            panic!("--tls-cert and --tls-key go together: give both, or --tls for a self-signed certificate")
        }
        (None, None) if crate::truthy(a.get("tls"), false) => {
            // One file holds both the certificate and its key.
            let pem = self_signed(&tls_dir(), names);
            (pem.clone(), pem)
        }
        (None, None) => return None,
    };
    let tls = load(&cert, &key);
    log::info!("HTTPS with the certificate {}", cert.display());
    Some(tls)
}

/// SHA-256, from the provider voxl already has for TLS.
pub(crate) fn sha256(data: &[u8]) -> [u8; 32] {
    let suite = rustls::crypto::ring::cipher_suite::TLS13_AES_128_GCM_SHA256
        .tls13()
        .expect("TLS13_AES_128_GCM_SHA256");
    let digest = suite.common.hash_provider.hash(data);
    digest.as_ref().try_into().expect("32 bytes")
}

/// First 16 lowercase hex digits of the SHA-256 of a DER-encoded X.509 certificate.
pub(crate) fn cert_fingerprint(cert: &CertificateDer<'_>) -> String {
    sha256(cert.as_ref())[..8]
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// The server config for a PEM certificate chain and key (which may share a file).
fn load(cert: &Path, key: &Path) -> Tls {
    let chain: Vec<CertificateDer<'static>> = CertificateDer::pem_file_iter(cert)
        .and_then(|it| it.collect())
        .unwrap_or_else(|e| panic!("reading the certificate {}: {e}", cert.display()));
    let leaf = chain.first().expect("non-empty certificate chain");
    let (fingerprint, sha256) = (cert_fingerprint(leaf), sha256(leaf));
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
    Tls {
        config: Arc::new(config),
        fingerprint,
        sha256,
    }
}

/// Where voxl keeps the certificate it makes and its paired devices: %LOCALAPPDATA%\voxl on Windows,
/// $XDG_CONFIG_HOME/voxl or ~/.config/voxl elsewhere, or VOXL_TLS_DIR.
pub(crate) fn tls_dir() -> PathBuf {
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

/// The kept self-signed certificate and key, as one PEM file in `dir`, made on first use.
///
/// Instances starting together each write a whole pair to a file of their own, then
/// publish it under the shared name only if nothing is there yet (a hard link, which
/// doesn't replace). The first one wins and every instance uses its file, so none can
/// read a partly written pair or a certificate from one instance with another's key.
fn self_signed(dir: &Path, names: Vec<String>) -> PathBuf {
    let pem = dir.join("voxl-tls.pem");
    if pem.exists() {
        return pem;
    }
    std::fs::create_dir_all(dir).unwrap_or_else(|e| panic!("creating {}: {e}", dir.display()));
    let made = rcgen::generate_simple_self_signed(names.clone()).expect("making a certificate");
    let pair = made.cert.pem() + &made.key_pair.serialize_pem();
    let mut nonce = [0u8; 8];
    getrandom::fill(&mut nonce).expect("random");
    let own = dir.join(format!(".voxl-tls-{:016x}.tmp", u64::from_le_bytes(nonce)));
    write_private(&own, pair.as_bytes())
        .unwrap_or_else(|e| panic!("writing {}: {e}", own.display()));
    let published = match std::fs::hard_link(&own, &pem) {
        Ok(()) => true,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => false,
        // A file system without hard links: an atomic rename still leaves one whole pair.
        Err(_) => std::fs::rename(&own, &pem).is_ok(),
    };
    let _ = std::fs::remove_file(&own);
    if published {
        log::info!(
            "made a self-signed certificate for {} in {}; browsers warn about it once",
            names.join(", "),
            pem.display()
        );
    }
    pem
}

/// Writes a new file only its owner can read (on Unix; on Windows the file inherits the
/// per-user %LOCALAPPDATA% permissions) and flushes it to disk.
pub(crate) fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let mut file = create_private(path)?;
    std::io::Write::write_all(&mut file, data)?;
    file.sync_all()
}

/// Makes the new file for [`write_private`].
pub(crate) fn create_private(path: &Path) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

/// Serves `app` over TLS on `listener` until the process ends.
pub async fn serve(
    listener: tokio::net::TcpListener,
    app: axum::Router,
    config: Arc<rustls::ServerConfig>,
) {
    let acceptor = tokio_rustls::TlsAcceptor::from(config);
    loop {
        let (tcp, peer) = match listener.accept().await {
            Ok(conn) => conn,
            Err(e) => {
                log::warn!("accept: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let _ = tcp.set_nodelay(true);
        let acceptor = acceptor.clone();
        let app = app.clone();
        tokio::spawn(async move {
            // A client that never finishes the handshake doesn't hold the task forever.
            let stream =
                match tokio::time::timeout(Duration::from_secs(10), acceptor.accept(tcp)).await {
                    Ok(Ok(s)) => s,
                    Ok(Err(e)) => return log::debug!("TLS handshake: {e}"),
                    Err(_) => return,
                };
            // The peer's address, which pairing limits requests by.
            let app = app.layer(axum::Extension(axum::extract::ConnectInfo(peer)));
            let service = hyper_util::service::TowerToHyperService::new(app);
            let _ =
                hyper_util::server::conn::auto::Builder::new(hyper_util::rt::TokioExecutor::new())
                    .serve_connection_with_upgrades(hyper_util::rt::TokioIo::new(stream), service)
                    .await;
        });
    }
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
                    let pem = self_signed(&dir, vec!["localhost".into()]);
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
        assert_eq!(left, vec![std::ffi::OsString::from("voxl-tls.pem")]);
        // A later start reuses it.
        let tls = load(&self_signed(&dir, vec![]), &paths[0]);
        assert_eq!(tls.fingerprint.len(), 16);
        assert!(tls
            .fingerprint
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cert_fingerprint_is_first_16_hex_digits_of_sha256() {
        // SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223...
        let cert = CertificateDer::from(b"abc".as_slice());
        assert_eq!(cert_fingerprint(&cert), "ba7816bf8f01cfea");
    }
}
