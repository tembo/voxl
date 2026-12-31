import Foundation
import Synchronization
import VoxlProtocol

/// Plain HTTP requests that find a server or explain why its socket was refused.
public enum ServerProbe {
    public struct Found: Equatable, Sendable {
        public let url: URL
        /// Set when the certificate is self-signed: show it before sending a password.
        public let certificate: String?
    }

    /// The connection is unencrypted and leaves this Mac.
    static func isUnprotected(_ url: URL) -> Bool {
        url.scheme == "http" && !["localhost", "127.0.0.1", "::1"].contains(url.host() ?? "")
    }

    enum Diagnosis: Equatable, Sendable {
        case fine
        case wrongPassword
        case refused(String)
        case notRunning
        case unknownCertificate(String)
        case unreachable
    }

    /// Tries the address's usual ports together and picks the best one voxl answers on.
    /// Sends no password.
    public static func find(_ address: ServerAddress) async -> Found? {
        await withTaskGroup(of: (Int, Found?).self) { group in
            for (i, url) in address.candidates.enumerated() {
                group.addTask {
                    let r = await get(url.appending(path: "healthz"), pinned: nil, acceptAny: true, timeout: 5)
                    let ok = r.status == 200 && r.body.trimmingCharacters(in: .whitespacesAndNewlines) == "ok"
                    return (i, ok ? Found(url: url, certificate: r.certificate) : nil)
                }
            }
            var found: [Int: Found] = [:]
            for await (i, f) in group { found[i] = f }
            return found.min { $0.key < $1.key }?.value
        }
    }

    /// What keeps voxl from answering on a machine, or nil if it does answer. Asks for the public
    /// health check only, without a password, and never opens a socket: that would turn a Mac's
    /// display on (server.rs `handle_socket`).
    public static func problem(with machine: Machine) async -> ConnectionState? {
        let r = await get(machine.url.appending(path: "healthz"), pinned: machine.certificate, timeout: 5)
        if let unknown = r.certificate { return .unknownCertificate(unknown) }
        switch r.status {
        case 200 where r.body.trimmingCharacters(in: .whitespacesAndNewlines) == "ok": return nil
        case 403: return .refused(r.body)
        case .some: return .notRunning
        case nil: return r.connectionRefused ? .notRunning : .unreachable
        }
    }

    /// Why a socket that failed to open did: Network.framework doesn't report the HTTP
    /// status of a refused handshake, so ask for a page that needs the password too.
    static func diagnose(_ url: URL, password: String, certificate: String?) async -> Diagnosis {
        let r = await get(url.appending(path: "stats"), password: password, pinned: certificate, timeout: 5)
        if let unknown = r.certificate { return .unknownCertificate(unknown) }
        switch r.status {
        case 200: return .fine
        case 401: return .wrongPassword
        case 403: return .refused(r.body)
        case .some: return .notRunning
        case nil: return r.connectionRefused ? .notRunning : .unreachable
        }
    }

    private struct Reply {
        var status: Int?
        var body = ""
        var certificate: String?
        var connectionRefused = false
    }

    private static func get(
        _ url: URL, password: String? = nil, pinned: String?, acceptAny: Bool = false, timeout: TimeInterval
    ) async -> Reply {
        let delegate = Delegate(pinned: pinned, acceptAny: acceptAny)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        if let password, !password.isEmpty { request.setValue("Bearer \(password)", forHTTPHeaderField: "Authorization") }
        var reply = Reply()
        do {
            let (data, response) = try await session.data(for: request)
            reply.status = (response as? HTTPURLResponse)?.statusCode
            reply.body = String(decoding: data.prefix(1000), as: UTF8.self)
        } catch {
            reply.connectionRefused = (error as? URLError)?.code == .cannotConnectToHost
        }
        reply.certificate = delegate.unknown.withLock { $0 }
        return reply
    }

    private final class Delegate: NSObject, URLSessionTaskDelegate, Sendable {
        let pinned: String?
        let acceptAny: Bool
        let unknown = Mutex<String?>(nil)

        init(pinned: String?, acceptAny: Bool) {
            self.pinned = pinned
            self.acceptAny = acceptAny
        }

        func urlSession(
            _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            if case .unknown(let fingerprint) = Trust.evaluate(trust, pinned: pinned) {
                unknown.withLock { $0 = fingerprint }
                if !acceptAny { return (.cancelAuthenticationChallenge, nil) }
            }
            return (.useCredential, URLCredential(trust: trust))
        }

        /// A redirect could carry the password to another host.
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }
}
