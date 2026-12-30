import CryptoKit
import Foundation
import Network
import Security
import Synchronization

/// One HTTPS request that only goes out if the server shows the right certificate. Pairing
/// and everything with a device key use this instead of URLSession, which may resume a TLS
/// session without showing the certificate again, and may go through a proxy.
struct PinnedRequest: Sendable {
    enum Pin: Equatable, Sendable {
        /// Takes any and reports it, for the first request of a pairing.
        case any
        /// Only the certificate with this SHA-256, whatever the system thinks of it.
        case only(String)

        func accepts(_ fingerprint: String) -> Bool {
            switch self {
            case .any: true
            case .only(let pinned): pinned == fingerprint
            }
        }
    }

    enum Failure: Error, Equatable {
        /// Nothing was sent.
        case wrongCertificate
        /// Nothing was sent.
        case notEncrypted
        /// Nothing listens there.
        case connectionRefused
        /// No whole answer. The server may have handled the request all the same.
        case noAnswer
    }

    struct Reply: Equatable, Sendable {
        var status: Int
        var body: Data
        /// SHA-256 of the certificate it came with.
        var certificate: Data
    }

    let url: URL
    let pin: Pin
    let method: String
    let headers: [String]
    let body: Data

    /// A step of a pairing, which carries no password and no key from before.
    static func pairing(_ url: URL, json: Data, pin: Pin) -> PinnedRequest {
        PinnedRequest(url: url, pin: pin, method: "POST", headers: ["Content-Type: application/json"], body: json)
    }

    /// Asks for a page that needs signing in, with the key and so only from its own machine.
    static func stats(_ machine: URL, key: DeviceKey) -> PinnedRequest {
        PinnedRequest(
            url: machine.appending(path: "stats"), pin: .only(key.certificate), method: "GET",
            headers: ["Authorization: Bearer \(key.secret)"], body: Data())
    }

    /// The same page without signing in, which tells whether the machine asks for that.
    static func stats(_ machine: URL, pin: Pin) -> PinnedRequest {
        PinnedRequest(url: machine.appending(path: "stats"), pin: pin, method: "GET", headers: [], body: Data())
    }

    private init(url: URL, pin: Pin, method: String, headers: [String], body: Data) {
        self.url = url
        self.pin = pin
        self.method = method
        self.headers = headers
        self.body = body
    }

    /// The IP address or name, without the brackets of an IPv6 address.
    private var host: String { (url.host() ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }

    private var bytes: Data {
        let place = (host.contains(":") ? "[\(host)]" : host) + (url.port.map { ":\($0)" } ?? "")
        let length = method == "POST" ? ["Content-Length: \(body.count)"] : []
        let lines = ["\(method) \(url.path()) HTTP/1.1", "Host: \(place)", "Connection: close"] + headers + length
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }

    /// TLS that checks the certificate on every connection, and nothing else about it.
    static func tls(_ pin: Pin, on queue: DispatchQueue, seen: @escaping @Sendable (Data?) -> Void) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        // A resumed session wouldn't show the certificate.
        sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
            let digest = Trust.digest(sec_trust_copy_ref(trust).takeRetainedValue())
            seen(digest)
            done(digest.map { pin.accepts(Trust.fingerprint(of: $0)) } ?? false)
        }, queue)
        return options
    }

    func send(timeout: Duration = .seconds(8)) async throws -> Reply {
        guard url.scheme == "https" else { throw Failure.notEncrypted }
        let exchange = Exchange(self)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { exchange.start(timeout, $0) }
        } onCancel: {
            exchange.cancel()
        }
    }

    /// Everything here runs on `queue`.
    private final class Exchange: @unchecked Sendable {
        private static let maxReply = 64 << 10
        private let request: PinnedRequest
        private let queue = DispatchQueue(label: "voxl.request")
        private var connection: NWConnection?
        private var certificate: Data?
        private var received = Data()
        private var answer: CheckedContinuation<Reply, any Error>?
        private var isCancelled = false

        init(_ request: PinnedRequest) { self.request = request }

        func start(_ timeout: Duration, _ answer: CheckedContinuation<Reply, any Error>) {
            queue.async { [self] in
                self.answer = answer
                if isCancelled { return finish(.failure(CancellationError())) }
                let (seconds, attoseconds) = timeout.components
                let limit = Double(seconds) + Double(attoseconds) / 1e18
                queue.asyncAfter(deadline: .now() + limit) { [weak self] in self?.finish(.failure(Failure.noAnswer)) }
                connect()
            }
        }

        func cancel() {
            queue.async { [self] in
                isCancelled = true
                finish(.failure(CancellationError()))
            }
        }

        private func connect() {
            let tls = PinnedRequest.tls(request.pin, on: queue) { [weak self] in self?.certificate = $0 }
            let parameters = NWParameters(tls: tls)
            parameters.preferNoProxies = true
            let connection = NWConnection(
                host: .init(request.host), port: .init(rawValue: UInt16(clamping: request.url.port ?? 443)) ?? .https,
                using: parameters)
            self.connection = connection
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    connection.send(content: request.bytes, completion: .contentProcessed { _ in })
                    receive(connection)
                case .waiting(let error), .failed(let error):
                    finish(.failure(why(error)))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        private func why(_ error: NWError) -> Failure {
            if let certificate, !request.pin.accepts(Trust.fingerprint(of: certificate)) { return .wrongCertificate }
            if case .posix(.ECONNREFUSED) = error { return .connectionRefused }
            return .noAnswer
        }

        private func receive(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { [weak self] data, _, isComplete, error in
                guard let self, answer != nil else { return }
                received.append(data ?? Data())
                let isOver = isComplete || error != nil
                if let certificate, let reply = Self.parse(received, isOver: isOver, certificate: certificate) {
                    finish(.success(reply))
                } else if isOver || received.count > Self.maxReply {
                    finish(.failure(Failure.noAnswer))
                } else {
                    receive(connection)
                }
            }
        }

        private func finish(_ result: Result<Reply, any Error>) {
            guard let answer else { return }
            self.answer = nil
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            connection = nil
            answer.resume(with: result)
        }

        /// The answer, once all of it is there. voxl always says how long the body is; without
        /// that, it ends with the connection.
        private static func parse(_ data: Data, isOver: Bool, certificate: Data) -> Reply? {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let status = lines[0].split(separator: " ")
            guard status.count >= 2, status[0].hasPrefix("HTTP/1."), let code = Int(status[1]) else { return nil }
            var body = data[end.upperBound...]
            let length = lines.dropFirst().first { $0.lowercased().hasPrefix("content-length:") }
            if let length {
                guard let n = Int(length.dropFirst(15).trimmingCharacters(in: .whitespaces)), n >= 0, body.count >= n
                else { return nil }
                body = body.prefix(n)
            } else if !isOver {
                return nil
            }
            return Reply(status: code, body: Data(body), certificate: certificate)
        }
    }
}
