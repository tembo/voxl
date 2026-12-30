//! Opt-in mDNS/Bonjour advertising (`--advertise`).
//!
//! Publishes a `_voxl._tcp` DNS-SD service on the local network so native clients can
//! discover voxl servers without typing an IP address. Uses the pure-Rust `mdns-sd`
//! crate, so static musl builds work and no Avahi or Bonjour system service is needed.
//!
//! Only minimal hint metadata is published (`os`, `v`, `tls`, and `fp` when TLS is on).
//! Secrets (passwords, tokens, sign-in links, user names) are never advertised, and
//! clients treat TXT records as hints rather than proof of identity.

use mdns_sd::{DaemonStatus, IfKind, IfPredicate, RunningState, ServiceDaemon, ServiceInfo};
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::time::Duration;

/// DNS-SD service type with mDNS `.local.` domain.
pub const SERVICE_TYPE: &str = "_voxl._tcp.local.";

/// Maximum length in bytes of a single DNS label (RFC 1035 / RFC 6763).
const MAX_LABEL_BYTES: usize = 63;

/// Which addresses voxl should advertise on mDNS, derived from the bound TCP listener.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    /// Listening on `0.0.0.0`: advertise all non-loopback IPv4 addresses.
    AllV4,
    /// Listening on `::` with `IPV6_V6ONLY = 1`: advertise all non-loopback,
    /// non-link-local IPv6 addresses.
    AllV6,
    /// Listening on `::` dual-stack (`IPV6_V6ONLY = 0`): advertise all non-loopback
    /// IPv4 and non-link-local IPv6 addresses.
    AllV4AndV6,
    /// Listening on a specific address: advertise only that address.
    /// When `scope_id` is set (from a scoped IPv6 socket such as `fe80::123%lan2`),
    /// mDNS announces only on that interface index even if another interface shares
    /// the same address.
    Specific { ip: IpAddr, scope_id: Option<u32> },
}

impl Target {
    fn describe(&self) -> String {
        match self {
            Target::AllV4 => "non-loopback IPv4 addresses".into(),
            Target::AllV6 => "non-loopback IPv6 addresses".into(),
            Target::AllV4AndV6 => "non-loopback IPv4 and IPv6 addresses".into(),
            Target::Specific {
                ip,
                scope_id: Some(idx),
            } => format!("{ip} (interface index {idx})"),
            Target::Specific { ip, scope_id: None } => ip.to_string(),
        }
    }
}

/// Active mDNS advertiser handle. Call [`begin_withdraw`](Self::begin_withdraw) and
/// [`finish_shutdown`](Self::finish_shutdown) on a clean exit so goodbye packets go out.
pub struct Advertiser {
    daemon: ServiceDaemon,
    fullname: String,
}

impl Advertiser {
    /// Sends the mDNS goodbye packet (TTL 0) to withdraw the service from peer caches.
    /// `mdns-sd` also schedules a repeat goodbye 120 ms later while the daemon stays up.
    pub fn begin_withdraw(&self) {
        if let Ok(rx) = self.daemon.unregister(&self.fullname) {
            let _ = rx.recv_timeout(Duration::from_millis(150));
        }
    }

    /// Stops the background mDNS daemon thread cleanly.
    pub fn finish_shutdown(self) {
        if let Ok(rx) = self.daemon.shutdown() {
            let _ = rx.recv_timeout(Duration::from_millis(200));
        }
    }
}

fn loopback_refusal(addr: &str) -> String {
    format!(
        "--advertise cannot be used when listening on loopback ({addr}); \
         pass --addr=0.0.0.0 (or a specific LAN address) so other machines can reach voxl"
    )
}

/// Whether `ip` is a loopback address, including IPv4-mapped IPv6 loopback (`::ffff:127.0.0.0/104`).
pub fn is_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => {
            v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
    }
}

/// Early check on `--addr` before starting capture and video so loopback-only launches
/// fail fast with a clear message.
pub fn check_addr_arg(addr: &str) -> Result<(), String> {
    let trimmed = addr.trim().trim_matches(|c| c == '[' || c == ']');
    let without_scope = trimmed.split_once('%').map_or(trimmed, |(ip, _)| ip);
    let lower = without_scope.to_ascii_lowercase();
    if lower == "localhost"
        || lower.ends_with(".localhost")
        || without_scope.parse::<IpAddr>().is_ok_and(is_loopback_ip)
    {
        return Err(loopback_refusal(addr));
    }
    Ok(())
}

/// Picks which addresses to advertise from the listener's bound socket address (including
/// any IPv6 scope ID) and, for IPv6 wildcard listeners, whether `IPV6_V6ONLY` is enabled.
pub fn select_target(bound: SocketAddr, only_v6: bool) -> Result<Target, String> {
    if is_loopback_ip(bound.ip()) {
        return Err(loopback_refusal(&bound.ip().to_string()));
    }
    match bound {
        SocketAddr::V4(v4) if v4.ip().is_unspecified() => Ok(Target::AllV4),
        SocketAddr::V4(v4) => Ok(Target::Specific {
            ip: IpAddr::V4(*v4.ip()),
            scope_id: None,
        }),
        SocketAddr::V6(v6) if v6.ip().is_unspecified() => Ok(if only_v6 {
            Target::AllV6
        } else {
            Target::AllV4AndV6
        }),
        SocketAddr::V6(v6) => match v6.ip().to_ipv4_mapped() {
            Some(v4) => Ok(Target::Specific {
                ip: IpAddr::V4(v4),
                scope_id: None,
            }),
            None => Ok(Target::Specific {
                ip: IpAddr::V6(*v6.ip()),
                scope_id: (v6.scope_id() != 0).then_some(v6.scope_id()),
            }),
        },
    }
}

/// Whether `v6` is an IPv6 unicast link-local address (`fe80::/10`, RFC 4291).
/// Written explicitly because `Ipv6Addr::is_unicast_link_local` is unstable on Rust 1.86.
fn is_ipv6_link_local(v6: Ipv6Addr) -> bool {
    (v6.segments()[0] & 0xffc0) == 0xfe80
}

/// The `mdns-sd` interface selector for a specific bound address.
/// Preserves the IPv6 interface index when present so duplicate link-local addresses on
/// different interfaces cannot pick the wrong link.
fn specific_if_kind(ip: IpAddr, scope_id: Option<u32>) -> IfKind {
    match (ip, scope_id) {
        (IpAddr::V6(_), Some(idx)) => IfKind::IndexV6(idx),
        _ => IfKind::Addr(ip),
    }
}

/// Which interface addresses `enable_addr_auto()` may insert for a wildcard listener.
///
/// `mdns-sd` stores `ServiceInfo` addresses in an unscoped `HashSet<IpAddr>` and filters
/// per-interface announcements by subnet prefix (`fe80::/64`), which leaks one interface's
/// link-local IPv6 address into another interface's announcements. Excluding `fe80::/10` on
/// wildcard IPv6 listeners prevents cross-interface link-local leakage; a scoped `--addr`
/// (`fe80::...%iface`) still advertises its link-local address on that interface only.
fn wildcard_addr_allowed(target: &Target, ip: IpAddr) -> bool {
    match target {
        Target::AllV4 => ip.is_ipv4(),
        Target::AllV6 => matches!(ip, IpAddr::V6(v6) if !is_ipv6_link_local(v6)),
        Target::AllV4AndV6 => !matches!(ip, IpAddr::V6(v6) if is_ipv6_link_local(v6)),
        Target::Specific { .. } => false,
    }
}

/// Whether a bound IPv6 `TcpListener` only accepts IPv6 connections (`IPV6_V6ONLY = 1`).
#[cfg(unix)]
pub fn listener_only_v6(listener: &tokio::net::TcpListener) -> bool {
    use std::os::fd::AsRawFd;
    let mut val: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
    // SAFETY: `listener` owns a valid socket fd; `val` and `len` match `IPV6_V6ONLY`.
    let rc = unsafe {
        libc::getsockopt(
            listener.as_raw_fd(),
            libc::IPPROTO_IPV6,
            libc::IPV6_V6ONLY,
            (&mut val as *mut libc::c_int).cast(),
            &mut len,
        )
    };
    rc == 0 && val != 0
}

/// On Windows, Winsock defaults `IPV6_V6ONLY` to 1 on newly created `AF_INET6` sockets,
/// and `TcpListener::bind` leaves that default in place.
#[cfg(windows)]
pub fn listener_only_v6(_listener: &tokio::net::TcpListener) -> bool {
    true
}

/// Builds the minimal DNS-SD TXT properties for `_voxl._tcp`.
///
/// Only `os`, `v`, `tls` (`0`/`1`), and (when TLS is on) `fp` (first 16 lowercase hex
/// digits of the leaf certificate's SHA-256) are included.
pub fn txt_properties(
    os: &str,
    version: &str,
    tls_fingerprint: Option<&str>,
) -> Vec<(&'static str, String)> {
    let mut props = vec![
        ("os", os.to_string()),
        ("v", version.to_string()),
        (
            "tls",
            if tls_fingerprint.is_some() { "1" } else { "0" }.to_string(),
        ),
    ];
    if let Some(fp) = tls_fingerprint {
        props.push(("fp", fp.to_string()));
    }
    props
}

/// Starts advertising `_voxl._tcp` on `port` for `target`.
///
/// Returns `Err` if mDNS cannot start (for example, port 5353 is unavailable); the caller
/// should log a warning and keep serving.
pub fn start(
    target: Target,
    port: u16,
    tls_fingerprint: Option<&str>,
) -> Result<Advertiser, String> {
    let daemon = ServiceDaemon::new().map_err(|e| format!("starting mDNS daemon: {e}"))?;
    match configure_and_register(&daemon, &target, port, tls_fingerprint) {
        Ok(fullname) => Ok(Advertiser { daemon, fullname }),
        Err(e) => {
            if let Ok(rx) = daemon.shutdown() {
                let _ = rx.recv_timeout(Duration::from_millis(200));
            }
            Err(e)
        }
    }
}

fn configure_and_register(
    daemon: &ServiceDaemon,
    target: &Target,
    port: u16,
    tls_fingerprint: Option<&str>,
) -> Result<String, String> {
    match target {
        Target::AllV4 => {
            daemon
                .disable_interface(vec![IfKind::LoopbackV4, IfKind::LoopbackV6, IfKind::IPv6])
                .map_err(|e| format!("configuring mDNS interfaces: {e}"))?;
        }
        Target::AllV6 => {
            daemon
                .disable_interface(vec![IfKind::LoopbackV4, IfKind::LoopbackV6, IfKind::IPv4])
                .map_err(|e| format!("configuring mDNS interfaces: {e}"))?;
        }
        Target::AllV4AndV6 => {
            daemon
                .disable_interface(vec![IfKind::LoopbackV4, IfKind::LoopbackV6])
                .map_err(|e| format!("configuring mDNS interfaces: {e}"))?;
        }
        Target::Specific { ip, scope_id } => {
            daemon
                .disable_interface(IfKind::All)
                .map_err(|e| format!("configuring mDNS interfaces: {e}"))?;
            daemon
                .enable_interface(specific_if_kind(*ip, *scope_id))
                .map_err(|e| format!("enabling mDNS interface for {ip}: {e}"))?;
        }
    }

    // Verify that the socket family we need actually bound to port 5353.
    let status = daemon
        .status()
        .map_err(|e| format!("querying mDNS daemon status: {e}"))?
        .recv_timeout(Duration::from_secs(2))
        .map_err(|e| format!("waiting for mDNS daemon status: {e}"))?;
    let DaemonStatus::Running(state) = status else {
        return Err("mDNS daemon exited during startup".into());
    };
    check_required_sockets(target, &state)?;
    if let Target::Specific { ip, .. } = target {
        if state.enabled_intfs().is_empty() {
            log::warn!(
                "mDNS advertising: no multicast-capable interface has address {ip}; \
                 service may not be discoverable on the LAN"
            );
        }
    }

    let (instance, host_name) = format_names(&system_hostname().unwrap_or_default());
    let props = txt_properties(
        std::env::consts::OS,
        env!("CARGO_PKG_VERSION"),
        tls_fingerprint,
    );
    let prop_refs: Vec<(&str, &str)> = props.iter().map(|(k, v)| (*k, v.as_str())).collect();

    let info = match target {
        Target::AllV4 => {
            let mut info = ServiceInfo::new(
                SERVICE_TYPE,
                &instance,
                &host_name,
                (),
                port,
                prop_refs.as_slice(),
            )
            .map_err(|e| format!("building mDNS service info: {e}"))?
            .enable_addr_auto();
            info.set_interfaces(vec![IfKind::IPv4]);
            info
        }
        Target::AllV6 | Target::AllV4AndV6 => {
            let mut info = ServiceInfo::new(
                SERVICE_TYPE,
                &instance,
                &host_name,
                (),
                port,
                prop_refs.as_slice(),
            )
            .map_err(|e| format!("building mDNS service info: {e}"))?
            .enable_addr_auto();
            let pred_target = target.clone();
            info.set_interfaces(vec![IfKind::Predicate(IfPredicate::new(move |intf| {
                wildcard_addr_allowed(&pred_target, intf.ip())
            }))]);
            info
        }
        Target::Specific { ip, .. } => ServiceInfo::new(
            SERVICE_TYPE,
            &instance,
            &host_name,
            *ip,
            port,
            prop_refs.as_slice(),
        )
        .map_err(|e| format!("building mDNS service info: {e}"))?,
    };

    let fullname = info.get_fullname().to_string();
    daemon
        .register(info)
        .map_err(|e| format!("registering mDNS service: {e}"))?;
    log::info!(
        "advertising _voxl._tcp as {:?} on port {} ({})",
        instance,
        port,
        target.describe()
    );
    Ok(fullname)
}

fn check_required_sockets(target: &Target, state: &RunningState) -> Result<(), String> {
    let need_v4 = matches!(
        target,
        Target::AllV4
            | Target::Specific {
                ip: IpAddr::V4(_),
                ..
            }
    );
    let need_v6 = matches!(
        target,
        Target::AllV6
            | Target::Specific {
                ip: IpAddr::V6(_),
                ..
            }
    );
    if need_v4 && !state.ipv4_socket().is_bound() {
        return Err(format!(
            "IPv4 mDNS socket unavailable: {}",
            state.ipv4_socket().bind_error().unwrap_or("unknown error")
        ));
    }
    if need_v6 && !state.ipv6_socket().is_bound() {
        return Err(format!(
            "IPv6 mDNS socket unavailable: {}",
            state.ipv6_socket().bind_error().unwrap_or("unknown error")
        ));
    }
    Ok(())
}

/// The name this machine is announced under.
pub fn machine_name() -> String {
    format_names(&system_hostname().unwrap_or_default()).0
}

/// This machine's addresses that `target` covers, IPv4 first.
pub fn addresses(target: &Target) -> Vec<IpAddr> {
    if let Target::Specific { ip, .. } = target {
        return vec![*ip];
    }
    let mut ips: Vec<IpAddr> = if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .map(|i| i.ip())
        .filter(|&ip| !is_loopback_ip(ip) && wildcard_addr_allowed(target, ip))
        .collect();
    ips.sort_by_key(|ip| ip.is_ipv6());
    ips.dedup();
    ips
}

/// Derives the DNS-SD instance name and `.local.` host name from the OS host name.
///
/// Strips any trailing `.` and `.local` suffix (common on macOS) and ensures both
/// labels stay within DNS's 63-byte label limit.
pub(crate) fn format_names(raw: &str) -> (String, String) {
    let trimmed = raw.trim().trim_matches('.');
    // Compare on raw bytes so multi-byte UTF-8 characters before the last 6 bytes can
    // never be sliced mid-character; when the ASCII `.local` suffix matches, `len - 6`
    // is guaranteed to be a UTF-8 char boundary.
    let suffix = b".local";
    let without_local = if trimmed.len() > suffix.len()
        && trimmed.as_bytes()[trimmed.len() - suffix.len()..].eq_ignore_ascii_case(suffix)
    {
        &trimmed[..trimmed.len() - suffix.len()]
    } else if trimmed.eq_ignore_ascii_case("local") {
        ""
    } else {
        trimmed
    };
    let without_local = without_local.trim_matches('.');

    let instance = truncate_utf8(without_local, MAX_LABEL_BYTES);
    let instance = if instance.is_empty() {
        "voxl".to_string()
    } else {
        instance.to_string()
    };

    // mDNS host names are `<label>.local.` (RFC 6762). Take the first dot-separated
    // segment and keep valid ASCII host-label characters.
    let first_label = without_local.split('.').next().unwrap_or("");
    let cleaned: String = first_label
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let cleaned = cleaned.trim_matches('-');
    let host_label = truncate_utf8(cleaned, MAX_LABEL_BYTES).trim_end_matches('-');
    let host_label = if host_label.is_empty() {
        "voxl"
    } else {
        host_label
    };
    (instance, format!("{host_label}.local."))
}

fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

#[cfg(unix)]
fn system_hostname() -> Option<String> {
    let mut buf = [0u8; 256];
    // SAFETY: `buf` is writable for `buf.len()` bytes.
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc == 0 {
        let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        let s = String::from_utf8_lossy(&buf[..end]).trim().to_string();
        if !s.is_empty() {
            return Some(s);
        }
    }
    std::env::var("HOSTNAME")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

#[cfg(windows)]
fn system_hostname() -> Option<String> {
    use windows::core::PWSTR;
    use windows::Win32::System::SystemInformation::{ComputerNameDnsHostname, GetComputerNameExW};
    let mut len = 0u32;
    // SAFETY: querying the required buffer length with a null output pointer is documented.
    let _ = unsafe { GetComputerNameExW(ComputerNameDnsHostname, None, &mut len) };
    if len > 0 {
        let mut buf = vec![0u16; len as usize];
        // SAFETY: `buf` holds `len` UTF-16 code units.
        if unsafe {
            GetComputerNameExW(
                ComputerNameDnsHostname,
                Some(PWSTR(buf.as_mut_ptr())),
                &mut len,
            )
        }
        .is_ok()
        {
            let s = String::from_utf16_lossy(&buf[..len as usize])
                .trim()
                .to_string();
            if !s.is_empty() {
                return Some(s);
            }
        }
    }
    std::env::var("COMPUTERNAME")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{Ipv4Addr, Ipv6Addr, SocketAddrV4, SocketAddrV6};

    #[test]
    fn txt_records_without_tls_are_minimal_and_omit_fp() {
        let props = txt_properties("linux", "0.4.1", None);
        assert_eq!(
            props,
            vec![
                ("os", "linux".to_string()),
                ("v", "0.4.1".to_string()),
                ("tls", "0".to_string()),
            ]
        );
        assert!(!props.iter().any(|(k, _)| *k == "fp"));
    }

    #[test]
    fn txt_records_with_tls_include_only_expected_keys_and_fp() {
        let fp = "ba7816bf8f01cfea";
        let props = txt_properties("macos", "0.4.1", Some(fp));
        assert_eq!(
            props,
            vec![
                ("os", "macos".to_string()),
                ("v", "0.4.1".to_string()),
                ("tls", "1".to_string()),
                ("fp", fp.to_string()),
            ]
        );
    }

    #[test]
    fn address_selection_matches_listener_reachability() {
        assert_eq!(
            select_target(
                SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 6901)),
                false
            ),
            Ok(Target::AllV4)
        );
        assert_eq!(
            select_target(
                SocketAddr::V6(SocketAddrV6::new(Ipv6Addr::UNSPECIFIED, 6901, 0, 0)),
                false
            ),
            Ok(Target::AllV4AndV6)
        );
        assert_eq!(
            select_target(
                SocketAddr::V6(SocketAddrV6::new(Ipv6Addr::UNSPECIFIED, 6901, 0, 0)),
                true
            ),
            Ok(Target::AllV6)
        );

        let lan_v4 = IpAddr::V4(Ipv4Addr::new(192, 168, 1, 42));
        assert_eq!(
            select_target(SocketAddr::new(lan_v4, 6901), false),
            Ok(Target::Specific {
                ip: lan_v4,
                scope_id: None
            })
        );

        let lan_v6: Ipv6Addr = "fd00::42".parse().unwrap();
        assert_eq!(
            select_target(SocketAddr::V6(SocketAddrV6::new(lan_v6, 6901, 0, 0)), true),
            Ok(Target::Specific {
                ip: IpAddr::V6(lan_v6),
                scope_id: None
            })
        );

        // IPv4-mapped IPv6 address resolves to its IPv4 equivalent for A records.
        let mapped: Ipv6Addr = "::ffff:192.168.1.42".parse().unwrap();
        assert_eq!(
            select_target(SocketAddr::V6(SocketAddrV6::new(mapped, 6901, 0, 0)), false),
            Ok(Target::Specific {
                ip: lan_v4,
                scope_id: None
            })
        );
    }

    #[test]
    fn scoped_ipv6_listener_preserves_interface_index() {
        let ll: Ipv6Addr = "fe80::123".parse().unwrap();
        let scoped = SocketAddr::V6(SocketAddrV6::new(ll, 6901, 0, 7));
        assert_eq!(
            select_target(scoped, false),
            Ok(Target::Specific {
                ip: IpAddr::V6(ll),
                scope_id: Some(7),
            })
        );
        assert!(matches!(
            specific_if_kind(IpAddr::V6(ll), Some(7)),
            IfKind::IndexV6(7)
        ));
        assert!(matches!(
            specific_if_kind(IpAddr::V6(ll), None),
            IfKind::Addr(ip) if ip == IpAddr::V6(ll)
        ));
        let v4 = IpAddr::V4(Ipv4Addr::new(192, 168, 1, 42));
        assert!(matches!(
            specific_if_kind(v4, None),
            IfKind::Addr(ip) if ip == v4
        ));
        assert!(check_addr_arg("fe80::123%lan2").is_ok());
    }

    #[test]
    fn wildcard_ipv6_excludes_link_local_addresses() {
        let v4 = IpAddr::V4(Ipv4Addr::new(192, 168, 1, 42));
        let ula = IpAddr::V6("fd00:1::111".parse().unwrap());
        let gua = IpAddr::V6("2001:db8::1".parse().unwrap());
        let ll1 = IpAddr::V6("fe80::111".parse().unwrap());
        let ll2 = IpAddr::V6("febf::222".parse().unwrap());

        for target in [Target::AllV6, Target::AllV4AndV6] {
            assert!(!wildcard_addr_allowed(&target, ll1), "{target:?}");
            assert!(!wildcard_addr_allowed(&target, ll2), "{target:?}");
            assert!(wildcard_addr_allowed(&target, ula), "{target:?}");
            assert!(wildcard_addr_allowed(&target, gua), "{target:?}");
        }
        assert!(!wildcard_addr_allowed(&Target::AllV6, v4));
        assert!(wildcard_addr_allowed(&Target::AllV4AndV6, v4));
        assert!(wildcard_addr_allowed(&Target::AllV4, v4));
        assert!(!wildcard_addr_allowed(&Target::AllV4, ula));
    }

    #[test]
    fn loopback_addresses_are_refused_with_actionable_message() {
        for arg in [
            "127.0.0.1",
            "127.0.0.2",
            "127.255.255.254",
            "::1",
            "[::1]",
            "::1%lo",
            "::ffff:127.0.0.1",
            "localhost",
            "LOCALHOST",
            "box.localhost",
        ] {
            let err = check_addr_arg(arg).expect_err(arg);
            assert!(
                err.contains("--addr=0.0.0.0"),
                "expected actionable flag hint for {arg}, got: {err}"
            );
        }

        for arg in [
            "0.0.0.0",
            "::",
            "192.168.1.42",
            "10.0.2.15",
            "fd00::1",
            "fe80::123%lan2",
        ] {
            assert!(check_addr_arg(arg).is_ok(), "{arg}");
        }

        for ip in [
            IpAddr::V4(Ipv4Addr::LOCALHOST),
            IpAddr::V4(Ipv4Addr::new(127, 1, 2, 3)),
            IpAddr::V6(Ipv6Addr::LOCALHOST),
            "::ffff:127.0.0.1".parse().unwrap(),
        ] {
            let err = select_target(SocketAddr::new(ip, 6901), false).expect_err(&ip.to_string());
            assert!(
                err.contains("--addr=0.0.0.0"),
                "expected actionable flag hint for {ip}, got: {err}"
            );
        }
    }

    #[test]
    fn hostname_formatting_strips_local_suffix_and_bounds_label_length() {
        assert_eq!(
            format_names("devbox"),
            ("devbox".to_string(), "devbox.local.".to_string())
        );
        assert_eq!(
            format_names("My-MacBook.local"),
            ("My-MacBook".to_string(), "My-MacBook.local.".to_string())
        );
        assert_eq!(
            format_names("My-MacBook.LOCAL."),
            ("My-MacBook".to_string(), "My-MacBook.local.".to_string())
        );
        assert_eq!(
            format_names("workstation.corp.example.com"),
            (
                "workstation.corp.example.com".to_string(),
                "workstation.local.".to_string()
            )
        );
        assert_eq!(
            format_names(""),
            ("voxl".to_string(), "voxl.local.".to_string())
        );
        assert_eq!(
            format_names("   .local.  "),
            ("voxl".to_string(), "voxl.local.".to_string())
        );

        let long = "é".repeat(40); // 80 UTF-8 bytes
        let (inst, host) = format_names(&long);
        assert!(inst.len() <= MAX_LABEL_BYTES);
        assert!(!inst.is_empty());
        assert_eq!(host, "voxl.local.");

        let long_ascii = "a".repeat(80);
        let (inst, host) = format_names(&long_ascii);
        assert_eq!(inst.len(), MAX_LABEL_BYTES);
        assert_eq!(host, format!("{}.local.", "a".repeat(MAX_LABEL_BYTES)));
    }

    #[test]
    fn format_names_handles_non_ascii_hostnames_without_panicking() {
        // 7 UTF-8 bytes (`é` is 2 bytes), so `len - ".local".len() == 1` falls inside `é`.
        assert_eq!(
            format_names("éabcde"),
            ("éabcde".to_string(), "abcde.local.".to_string())
        );
        // 4-byte emoji + 5 ASCII bytes: `len - 6 == 3` falls inside `🎉`.
        assert_eq!(
            format_names("🎉abcde"),
            ("🎉abcde".to_string(), "abcde.local.".to_string())
        );
        // Non-ASCII prefix with a real `.local` suffix still strips `.local`.
        assert_eq!(
            format_names("café.local"),
            ("café".to_string(), "caf.local.".to_string())
        );
        assert_eq!(
            format_names("café.LOCAL."),
            ("café".to_string(), "caf.local.".to_string())
        );
        assert_eq!(
            format_names("é.local"),
            ("é".to_string(), "voxl.local.".to_string())
        );
    }
}
