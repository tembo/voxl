import Foundation
import Testing
import VoxlProtocol
@testable import VoxlKit

/// Where a device key goes, over real TLS on this Mac.
@Suite struct PinnedRequestTests {
    private static let secret = "voxl_" + String(repeating: "5a", count: 32)

    private func key(_ identity: TestIdentity) throws -> DeviceKey {
        try #require(DeviceKey(Self.secret, certificate: identity.fingerprint))
    }

    /// Runs a connection until it needs the user.
    private func outcome(_ url: URL, _ key: DeviceKey) async -> ConnectionState? {
        // Also a certificate the user trusted for a password doesn't count for the key.
        let connection = MachineConnection(
            machine: Machine(name: "test", url: url, certificate: key.certificate), credential: .deviceKey(key),
            onStream: { _ in }, onFrame: { _, _ in })
        await connection.start()
        for await event in connection.events {
            if case .state(let state) = event, state.needsUser {
                await connection.stop()
                return state
            }
        }
        return nil
    }

    @Test(.timeLimit(.minutes(1))) func aKeyGoesToItsOwnMachineInTheHeaderOnly() async throws {
        let identity = try TestIdentity()
        let server = try TLSServer(identity)
        let url = try await server.url()
        let reply = try await PinnedRequest.stats(url, key: try key(identity)).send()
        #expect(reply.status == 200 && Trust.fingerprint(of: reply.certificate) == identity.fingerprint)
        let sent = try #require(server.received.first)
        #expect(sent.contains("\r\nAuthorization: Bearer \(Self.secret)\r\n"))
        #expect(sent.components(separatedBy: Self.secret).count == 2 && sent.hasPrefix("GET /stats HTTP/1.1\r\n"))
    }

    @Test(.timeLimit(.minutes(1))) func aKeyIsWithheldFromAnotherCertificate() async throws {
        let (own, other) = (try TestIdentity(), try TestIdentity())
        let server = try TLSServer(other)
        let url = try await server.url()
        await #expect(throws: PinnedRequest.Failure.wrongCertificate) {
            try await PinnedRequest.stats(url, key: try key(own)).send()
        }
        #expect(await outcome(url, try key(own)) == .keyWithheld(.certificateChanged))
        // It was asked for its certificate, and got nothing after that.
        #expect(server.connections >= 2 && server.received.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aKeyIsWithheldFromPlainHTTP() async throws {
        let identity = try TestIdentity()
        let server = try TLSServer(nil)
        let url = try await server.url()
        await #expect(throws: PinnedRequest.Failure.notEncrypted) {
            try await PinnedRequest.stats(url, key: try key(identity)).send()
        }
        #expect(await outcome(url, try key(identity)) == .keyWithheld(.unencrypted))
        #expect(server.connections == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aKeyTheMachineRemovedNeedsPairingAgain() async throws {
        let identity = try TestIdentity()
        let server = try TLSServer(identity) { _ in (401, "") }
        #expect(await outcome(try await server.url(), try key(identity)) == .keyRefused)
    }

    /// The same address, and another certificate for the second request of an attempt.
    @Test(.timeLimit(.minutes(1))) func pairingStopsWhenTheCertificateChanges() async throws {
        let (first, second) = (try TestIdentity(), try TestIdentity())
        let start = #"{"pairing":"p","nonce":"\#(String(repeating: "40", count: 32))"}"#
        let other = try TLSServer(second)
        let server = try TLSServer(first) { _ in (200, start) }
        let (url, elsewhere) = (try await server.url(), try await other.url())
        // The network sends every request but the first to someone else.
        let client = PairingClient(machine: url, name: "Mac", send: { request, _ in
            guard !request.url.path().hasSuffix("start") else { return try await request.send() }
            return try await PinnedRequest.pairing(elsewhere, json: request.body, pin: request.pin).send()
        }, pause: { _ in })
        await #expect(throws: PairingFailure.certificateChanged) { try await client.begin() }
        #expect(server.received.count == 1 && other.received.isEmpty, "the nonce wasn't revealed to it")
    }

    @Test func onlyWholeKeysAndCertificatesMakeADeviceKey() throws {
        let certificate = Array(repeating: "AB", count: 32).joined(separator: ":")
        let key = try #require(DeviceKey(Self.secret, certificate: certificate))
        for bad in ["", "voxl_", Self.secret + "0", String(Self.secret.dropLast()), Self.secret.uppercased(),
                    String(Self.secret.dropLast(2)) + "\r\n"] {
            #expect(DeviceKey(bad, certificate: certificate) == nil)
        }
        #expect(DeviceKey(Self.secret, certificate: "AB:CD") == nil)
        var dumped = ""
        dump(Credential.deviceKey(key), to: &dumped)
        #expect(![dumped, "\(key)", String(reflecting: Credential.deviceKey(key))].contains { $0.contains("5a5a") })
    }
}
