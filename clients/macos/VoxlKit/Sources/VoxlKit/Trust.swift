import CryptoKit
import Foundation
import Security

/// Decides whether to talk to a server: a certificate the system trusts, or the
/// self-signed one the user accepted for this machine.
enum Trust {
    enum Verdict: Equatable {
        case trusted
        /// Self-signed (`voxl --tls`) and not the certificate accepted before.
        case unknown(fingerprint: String)
    }

    static func evaluate(_ trust: SecTrust, pinned: String?) -> Verdict {
        let fingerprint = fingerprint(trust)
        if let pinned, pinned == fingerprint { return .trusted }
        if SecTrustEvaluateWithError(trust, nil) { return .trusted }
        return .unknown(fingerprint: fingerprint)
    }

    /// SHA-256 of the server's certificate, as `openssl x509 -fingerprint -sha256` prints it.
    static func fingerprint(_ trust: SecTrust) -> String {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return "" }
        return SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
