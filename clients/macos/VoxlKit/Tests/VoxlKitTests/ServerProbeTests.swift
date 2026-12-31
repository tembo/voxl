import Foundation
import Network
import Synchronization
import Testing
@testable import VoxlKit

/// Asking a stand-in server whether voxl answers.
@Suite struct ServerProbeTests {
    /// Gives every request the same response, and keeps what was sent.
    private final class Server: Sendable {
        private let listener: NWListener
        private let received = Mutex<[String]>([])
        var requests: [String] { received.withLock { $0 } }

        init(_ status: String, _ body: String, headers: String = "") throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let response = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\(headers)\r\n\(body)"
            listener.newConnectionHandler = { [weak self] socket in
                socket.start(queue: .global())
                socket.receive(minimumIncompleteLength: 1, maximumLength: 10_000) { data, _, _, _ in
                    self?.received.withLock { $0.append(String(decoding: data ?? Data(), as: UTF8.self)) }
                    socket.send(content: Data(response.utf8), completion: .contentProcessed { _ in socket.cancel() })
                }
            }
            listener.start(queue: .global())
        }

        func stop() { listener.cancel() }
        deinit { stop() }

        func machine() async throws -> Machine {
            while listener.port == nil || listener.port == .any { try await Task.sleep(for: .milliseconds(10)) }
            return Machine(name: "test", url: URL(string: "http://127.0.0.1:\(listener.port!)")!)
        }
    }

    @Test(.timeLimit(.minutes(1))) func asksOnlyForTheHealthCheckAndSendsNothingSecret() async throws {
        let server = try Server("200 OK", "ok")
        #expect(await ServerProbe.problem(with: try server.machine()) == nil)
        #expect(server.requests.count == 1)
        let request = try #require(server.requests.first).lowercased()
        #expect(request.hasPrefix("get /healthz http/1.1\r\n"))
        for header in ["authorization", "cookie", "upgrade", "sec-websocket-key"] {
            #expect(!request.contains("\r\n\(header):"))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("200 OK", "<html>", ConnectionState.notRunning), ("502 Bad Gateway", "", .notRunning),
        ("403 Forbidden", "not this host", .refused("not this host")),
    ])
    func saysWhatIsWrong(status: String, body: String, expected: ConnectionState) async throws {
        let server = try Server(status, body)
        #expect(await ServerProbe.problem(with: try server.machine()) == expected)
    }

    @Test(.timeLimit(.minutes(1))) func aRedirectIsNotFollowed() async throws {
        let other = try Server("200 OK", "ok")
        let url = try await other.machine().url
        let server = try Server("302 Found", "", headers: "Location: \(url)/healthz\r\n")
        #expect(await ServerProbe.problem(with: try server.machine()) == .notRunning)
        #expect(other.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aMachineWithoutVoxlIsNotRunningIt() async throws {
        let server = try Server("200 OK", "ok")
        let machine = try await server.machine()
        server.stop()
        while await ServerProbe.problem(with: machine) == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await ServerProbe.problem(with: machine) == .notRunning)
    }
}
