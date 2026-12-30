import Foundation

/// What someone types or pastes to add a machine: an IP address, a host name, a URL, or
/// the sign-in link voxl prints (`…/?token=…`). `voxl://host:port/?token=…` is the same link
/// for opening in the app; it doesn't say whether the server uses TLS, so both are tried.
public struct ServerAddress: Hashable, Sendable {
    /// Base URLs to try, best first.
    public let candidates: [URL]
    /// The password, when a sign-in link carried it.
    public let password: String?
    public let host: String
    /// The address to show and edit, without the password.
    public let text: String

    /// 6901 is voxl's own port, 6443 what `tailscale serve --https=6443` uses.
    private static let ports: [(String, Int)] = [("https", 6901), ("https", 6443), ("https", 443), ("http", 6901)]

    public init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let hasScheme = text.contains("://")
        guard let c = URLComponents(string: hasScheme ? text : "https://" + Self.bracketed(text)),
              let scheme = c.scheme?.lowercased(), ["http", "https", "voxl"].contains(scheme),
              let host = c.host, !host.isEmpty
        else { return nil }
        self.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        password = c.queryItems?.first { $0.name == "token" }?.value.flatMap { $0.isEmpty ? nil : $0 }

        func url(_ scheme: String, _ port: Int?) -> URL? {
            var u = URLComponents()
            u.scheme = scheme
            u.host = host
            u.port = port == (scheme == "https" ? 443 : 80) ? nil : port
            return u.url
        }
        if hasScheme, scheme != "voxl" {
            candidates = [url(scheme, c.port)].compactMap { $0 }
        } else if let port = c.port {
            candidates = [url("https", port), url("http", port)].compactMap { $0 }
        } else {
            candidates = Self.ports.compactMap { url($0.0, $0.1) }
        }
        guard let first = candidates.first else { return nil }
        self.text = hasScheme && scheme != "voxl" ? first.absoluteString : host + (c.port.map { ":\($0)" } ?? "")
    }

    private init(_ original: ServerAddress, host: String) {
        self.host = host
        let host = Self.bracketed(host)
        candidates = original.candidates.compactMap {
            var u = URLComponents(url: $0, resolvingAgainstBaseURL: false)
            u?.host = host
            return u?.url
        }
        password = nil
        text = original.text.replacingOccurrences(of: Self.bracketed(original.host), with: host)
    }

    /// The same place by its IP address: voxl turns away requests for a `.local` name.
    public func at(ip: String) -> ServerAddress { ServerAddress(self, host: ip) }

    /// Whether a machine saved with this URL is the one meant here.
    public func matches(_ url: URL) -> Bool { candidates.contains { Self.place($0) == Self.place(url) } }

    /// Whether a machine saved with this URL is the one that answered at `endpoint`, by the
    /// host typed here. The other ports that were tried don't count.
    public func names(_ url: URL, at endpoint: URL) -> Bool {
        candidates.contains { Self.place($0) == Self.place(url) } && Self.port(url) == Self.port(endpoint)
    }

    private static func port(_ u: URL) -> Int { u.port ?? (u.scheme == "http" ? 80 : 443) }
    private static func place(_ u: URL) -> String { "\(u.host()?.lowercased() ?? ""):\(port(u))" }

    /// A short name for the machine: a host name's first label, or the whole IP address.
    public var suggestedName: String {
        let isIP = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        return isIP ? host : String(host.split(separator: ".").first ?? Substring(host))
    }

    /// Puts a bare IPv6 address in the brackets a URL needs.
    private static func bracketed(_ s: String) -> String {
        s.filter { $0 == ":" }.count > 1 && !s.hasPrefix("[") ? "[\(s)]" : s
    }
}
