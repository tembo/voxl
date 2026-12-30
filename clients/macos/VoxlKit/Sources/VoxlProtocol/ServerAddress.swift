import Foundation

/// What someone types or pastes to add a machine: an IP address, a host name, a URL, or
/// the sign-in link voxl prints (`…/?token=…`).
public struct ServerAddress: Equatable, Sendable {
    /// Base URLs to try, best first.
    public let candidates: [URL]
    /// The password, when a sign-in link carried it.
    public let password: String?
    public let host: String

    /// 6901 is voxl's own port, 6443 what `tailscale serve --https=6443` uses.
    private static let ports: [(String, Int)] = [("https", 6901), ("https", 6443), ("https", 443), ("http", 6901)]

    public init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let hasScheme = text.contains("://")
        guard let c = URLComponents(string: hasScheme ? text : "https://" + Self.bracketed(text)),
              let scheme = c.scheme?.lowercased(), ["http", "https"].contains(scheme),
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
        if hasScheme {
            candidates = [url(scheme, c.port)].compactMap { $0 }
        } else if let port = c.port {
            candidates = [url("https", port), url("http", port)].compactMap { $0 }
        } else {
            candidates = Self.ports.compactMap { url($0.0, $0.1) }
        }
        if candidates.isEmpty { return nil }
    }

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
