import Foundation
import Network
import Security
import Synchronization
@testable import VoxlKit

/// A certificate made for one test.
struct TestIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let fingerprint: String

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "voxl-tls-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func openssl(_ arguments: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = arguments
            p.currentDirectoryURL = dir
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        }
        try openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=voxl", "-keyout", "k", "-out", "c")
        try openssl("pkcs12", "-export", "-inkey", "k", "-in", "c", "-out", "p", "-passout", "pass:synthetic")
        // In memory: the tests leave the Keychain alone.
        let options = [kSecImportExportPassphrase: "synthetic", kSecImportToMemoryOnly: true] as CFDictionary
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: dir.appending(path: "p")) as CFData, options, &items)
        guard status == errSecSuccess, let item = (items as? [[CFString: Any]])?.first,
              let identity = item[kSecImportItemIdentity], let trust = item[kSecImportItemTrust]
        else { throw KeychainError(.read, status) }
        self.identity = identity as! SecIdentity
        fingerprint = Trust.fingerprint(trust as! SecTrust)
    }
}

/// An HTTP server on a free loopback port, encrypted if it has a certificate. Notes all it's sent.
final class TLSServer: Sendable {
    private struct State {
        var connections = 0
        var received: [String] = []
    }
    private let listener: NWListener
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "test.tls")
    private let isEncrypted: Bool
    /// Connections opened, also those that were given up before they said anything.
    var connections: Int { state.withLock { $0.connections } }
    var received: [String] { state.withLock { $0.received } }

    init(_ identity: TestIdentity?, port: NWEndpoint.Port = .any, answer: @escaping @Sendable (String) -> (Int, String) = { _ in (200, "{}") }) throws {
        let parameters: NWParameters
        if let identity, let secret = sec_identity_create(identity.identity) {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, secret)
            parameters = NWParameters(tls: options)
        } else {
            parameters = .tcp
        }
        isEncrypted = identity != nil
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            state.withLock { $0.connections += 1 }
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, _, _ in
                guard let self, let data else { return c.cancel() }
                let text = String(decoding: data, as: UTF8.self)
                state.withLock { $0.received.append(text) }
                let (status, body) = answer(text)
                let reply = "HTTP/1.1 \(status) X\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
        }
        listener.start(queue: queue)
    }

    deinit { listener.cancel() }
    func stop() { listener.cancel() }

    func url() async throws -> URL {
        for _ in 0..<500 {
            if let port = listener.port, port != .any {
                return URL(string: "\(isEncrypted ? "https" : "http")://127.0.0.1:\(port)")!
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }
}
