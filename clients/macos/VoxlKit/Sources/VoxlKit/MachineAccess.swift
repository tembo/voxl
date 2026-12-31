import Foundation
import Network
import Security
import Synchronization
import VoxlProtocol

/// How file requests reach a machine and sign in: the one place that has the password and
/// decides which certificate may get it. It goes by the same rules as `MachineConnection`.
public struct MachineAccess: Sendable, CustomStringConvertible, CustomReflectable {
    let machine: Machine
    private let password: String

    public init(machine: Machine, password: String) {
        self.machine = machine
        self.password = password
    }

    // Never the password, whatever prints this.
    public var description: String { "MachineAccess" }
    public var customMirror: Mirror { Mirror(self, children: []) }

    /// A connection that only gets ready if the machine shows a certificate the system trusts
    /// or the one the user accepted. Nothing is sent before that.
    /// `refused` is set if it shows another one.
    func connection(on queue: DispatchQueue, refused: Flag) -> NWConnection? {
        guard let host = machine.url.host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty, let scheme = machine.url.scheme, ["http", "https"].contains(scheme),
              let port = NWEndpoint.Port(rawValue: UInt16(clamping: machine.url.port ?? (scheme == "https" ? 443 : 80)))
        else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        // Notices a machine that's gone, whether this is waiting for data or for it to be taken.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 20
        var tls: NWProtocolTLS.Options?
        if scheme == "https" {
            let options = NWProtocolTLS.Options()
            // A resumed session wouldn't show the certificate.
            sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
            let pinned = machine.certificate
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
                let isTrusted = Trust.evaluate(sec_trust_copy_ref(trust).takeRetainedValue(), pinned: pinned) == .trusted
                if !isTrusted { refused.set() }
                done(isTrusted)
            }, queue)
            tls = options
        }
        return NWConnection(host: .init(host), port: port, using: NWParameters(tls: tls, tcp: tcp))
    }

    /// The request's first bytes, with the password in its header.
    func head(of request: FileRequest) throws -> Data {
        // One that would end the header line can't be right, and mustn't add another.
        guard !password.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw TransferProblem.signInRefused
        }
        let host = machine.url.host() ?? ""
        let place = (host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host) + (machine.url.port.map { ":\($0)" } ?? "")
        return request.head(host: place, authorization: password.isEmpty ? nil : "Authorization: Bearer \(password)")
    }
}

/// Something that happened, noted on one thread and read on another.
final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
