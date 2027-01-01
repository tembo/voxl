import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import VoxlProtocol
@testable import VoxlKit

/// A stand-in for voxl's file API that says exactly what a test wants, on a free loopback
/// port. Encrypted if it has a certificate. Notes all it's sent.
final class FileServer: Sendable {
    /// A certificate made for one test. The Keychain has no part in it.
    struct Identity: @unchecked Sendable {
        let identity: SecIdentity
        let fingerprint: String

        init() throws {
            let dir = FileManager.default.temporaryDirectory.appending(path: "voxl-files-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            for arguments in [
                "req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=voxl -keyout k -out c",
                "pkcs12 -export -inkey k -in c -out p -passout pass:synthetic",
            ] {
                let p = Process()
                p.executableURL = URL(filePath: "/usr/bin/openssl")
                p.arguments = arguments.split(separator: " ").map(String.init)
                p.currentDirectoryURL = dir
                p.standardError = FileHandle.nullDevice
                try p.run()
                p.waitUntilExit()
            }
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

    struct Request: Sendable {
        var head = ""
        var bodyLength = 0
        var bodyDigest = ""
        var isWhole = false
        var target: String { head.split(separator: " ").dropFirst().first.map(String.init) ?? "" }
    }

    enum Ending { case close, hold }

    private struct State {
        var requests: [Request] = []
        var held: [NWConnection] = []
    }

    private let listener: NWListener
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "test.files")
    private let isEncrypted: Bool
    private let bodyLimit: Int
    private let answer: @Sendable (Request) -> (Data, Ending)

    var requests: [Request] { state.withLock { $0.requests } }

    /// Answers once it has the whole request, or `bodyLimit` bytes of its body.
    init(_ identity: Identity? = nil, bodyLimit: Int = .max, answer: @escaping @Sendable (Request) -> (Data, Ending)) throws {
        var tls: NWProtocolTLS.Options?
        if let identity, let secret = sec_identity_create(identity.identity) {
            tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls!.securityProtocolOptions, secret)
        }
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        isEncrypted = identity != nil
        (self.bodyLimit, self.answer) = (bodyLimit, answer)
        listener.newConnectionHandler = { [weak self, queue] connection in
            connection.start(queue: queue)
            self?.read(connection, Data(), Request(), SHA256(), index: nil)
        }
        listener.start(queue: queue)
    }

    deinit { listener.cancel() }

    static func reply(_ status: Int = 200, _ body: String = "{}", headers: String = "") -> Data {
        Data("HTTP/1.1 \(status) X\r\nContent-Length: \(body.utf8.count)\r\n\(headers)\r\n\(body)".utf8)
    }

    func machine(pinned: String? = nil) async throws -> Machine {
        while listener.port == nil || listener.port == .any { try await Task.sleep(for: .milliseconds(5)) }
        return Machine(
            name: "test", url: URL(string: "\(isEncrypted ? "https" : "http")://127.0.0.1:\(listener.port!)")!, certificate: pinned)
    }

    private func read(_ c: NWConnection, _ pending: Data, _ request: Request, _ hash: SHA256, index: Int?) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 256 << 10) { [weak self] data, _, isOver, error in
            guard let self else { return c.cancel() }
            var pending = pending + (data ?? Data()), request = request, hash = hash, index = index
            if request.head.isEmpty, let end = pending.range(of: Data("\r\n\r\n".utf8)) {
                request.head = String(decoding: pending[..<end.lowerBound], as: UTF8.self)
                pending = Data(pending[end.upperBound...])
                index = state.withLock { s in
                    s.requests.append(request)
                    return s.requests.count - 1
                }
            }
            if let index {
                hash.update(data: pending)
                request.bodyLength += pending.count
                pending = Data()
                let line = request.head.components(separatedBy: "\r\n").first { $0.hasPrefix("Content-Length: ") }
                let length = line.flatMap { Int($0.dropFirst(16)) } ?? 0
                request.isWhole = request.bodyLength >= length
                request.bodyDigest = hash.finalize().description
                state.withLock { [request] in $0.requests[index] = request }
                if request.isWhole || request.bodyLength >= bodyLimit {
                    let (bytes, ending) = answer(request)
                    if ending == .hold { state.withLock { $0.held.append(c) } }
                    return c.send(content: bytes, completion: .contentProcessed { _ in if ending == .close { c.cancel() } })
                }
            }
            if isOver || error != nil { return c.cancel() }
            read(c, pending, request, hash, index: index)
        }
    }
}
