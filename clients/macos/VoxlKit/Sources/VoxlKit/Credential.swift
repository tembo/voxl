import Foundation

/// What signs this Mac in to a machine.
public enum Credential: Equatable, Sendable {
    /// Empty if the machine doesn't ask for one.
    case password(String)
    case deviceKey(DeviceKey)
}

/// The key a machine gave this Mac when they were paired, with the only certificate it may be
/// sent to. The two are never kept apart.
public struct DeviceKey: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// For `Authorization: Bearer`.
    let secret: String
    /// SHA-256 of the machine's certificate, as `Trust.fingerprint` writes it.
    public let certificate: String

    /// Nil unless both look exactly like what voxl makes: they come from the network, and the
    /// key goes into a header.
    init?(_ secret: String, certificate: String) {
        let digits = secret.utf8.dropFirst(5)
        guard secret.hasPrefix("voxl_"), digits.count == 64, digits.allSatisfy(Hex.isDigit),
              certificate.utf8.count == 95
        else { return nil }
        self.secret = secret
        self.certificate = certificate
    }

    // Never the key, whatever prints this.
    public var description: String { "DeviceKey" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Lowercase hex, as the pairing protocol writes bytes.
enum Hex {
    static func isDigit(_ c: UInt8) -> Bool { (48...57).contains(c) || (97...102).contains(c) }

    static func encode(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// Exactly 32 bytes.
    static func decode32(_ text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count == 64, digits.allSatisfy(isDigit) else { return nil }
        func value(_ c: UInt8) -> UInt8 { c < 58 ? c - 48 : c - 87 }
        return Data(stride(from: 0, to: 64, by: 2).map { value(digits[$0]) << 4 | value(digits[$0 + 1]) })
    }
}
