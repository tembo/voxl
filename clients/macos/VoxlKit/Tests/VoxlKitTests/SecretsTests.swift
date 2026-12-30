import Foundation
import Security
import Synchronization
import Testing
@testable import VoxlKit

/// Passwords and keys in memory, failing on demand and noting what was asked of it.
final class FakeSecrets: SecretStore {
    struct State {
        var credentials: [UUID: Credential] = [:]
        var readFails = false
        var writeFails = false
        var writes = 0
    }
    let state = Mutex(State())

    func credential(for id: UUID) throws -> Credential? {
        try state.withLock { s in
            if s.readFails { throw KeychainError(.read, errSecInteractionNotAllowed) }
            return s.credentials[id]
        }
    }

    func setCredential(_ credential: Credential, for id: UUID) throws {
        try state.withLock { s in
            s.writes += 1
            if s.writeFails { throw KeychainError(credential == .password("") ? .delete : .save, errSecInteractionNotAllowed) }
            s.credentials[id] = credential == .password("") ? nil : credential
        }
    }
}

@Suite struct SecretsTests {
    private let id = UUID()

    /// A Keychain whose every function gives this status.
    private func keychain(_ status: OSStatus) -> Keychain {
        Keychain(calls: .init(
            copy: { _, _ in status }, add: { _, _ in status }, update: { _, _ in status }, delete: { _ in status }))
    }

    @Test func aFailedReadIsNotAMissingPassword() throws {
        #expect(try keychain(errSecItemNotFound).credential(for: id) == nil)
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled] {
            #expect(throws: KeychainError(.read, status)) { try keychain(status).credential(for: id) }
        }
    }

    @Test func failedWritesAndDeletesSayWhichAndWhy() throws {
        #expect(throws: KeychainError(.save, errSecAuthFailed)) { try keychain(errSecAuthFailed).setCredential(.password("a"), for: id) }
        #expect(throws: KeychainError(.delete, errSecAuthFailed)) { try keychain(errSecAuthFailed).setCredential(.password(""), for: id) }
        try keychain(errSecItemNotFound).setCredential(.password(""), for: id)
    }

    @Test func aNewPasswordIsAddedAndReadBack() throws {
        let item = Mutex<Data?>(nil)
        let keychain = Keychain(calls: .init(
            copy: { _, out in
                guard let data = item.withLock({ $0 }) else { return errSecItemNotFound }
                out?.pointee = data as CFData
                return errSecSuccess
            },
            add: { q, _ in
                item.withLock { $0 = (q as NSDictionary)[kSecValueData] as? Data }
                return errSecSuccess
            },
            update: { _, _ in errSecItemNotFound }, delete: { _ in errSecSuccess }))
        try keychain.setCredential(.password("pässword"), for: id)
        #expect(try keychain.credential(for: id) == .password("pässword"))
    }

    /// One item for either, so a new one takes the place of the other.
    @Test func aDeviceKeyIsKeptWithItsCertificate() throws {
        let item = Mutex<Data?>(nil)
        let keychain = Keychain(calls: .init(
            copy: { _, out in
                guard let data = item.withLock({ $0 }) else { return errSecItemNotFound }
                out?.pointee = data as CFData
                return errSecSuccess
            },
            update: { _, change in
                item.withLock { $0 = (change as NSDictionary)[kSecValueData] as? Data }
                return errSecSuccess
            }))
        let certificate = Array(repeating: "AB", count: 32).joined(separator: ":")
        let key = Credential.deviceKey(try #require(DeviceKey("voxl_" + String(repeating: "5a", count: 32), certificate: certificate)))
        try keychain.setCredential(key, for: id)
        #expect(try keychain.credential(for: id) == key)
        let stored = try #require(item.withLock { $0 })

        // A damaged one isn't taken for a password, which would go to other certificates too.
        item.withLock { $0 = stored.dropLast() }
        #expect(throws: KeychainError(.read, errSecDecode)) { try keychain.credential(for: id) }
        // Nor can a link's password pass for a key.
        #expect(throws: KeychainError(.save, errSecParam)) {
            try keychain.setCredential(.password(String(decoding: stored, as: UTF8.self)), for: id)
        }
        try keychain.setCredential(.password("secret"), for: id)
        #expect(try keychain.credential(for: id) == .password("secret"))
    }

    @Test func trustingACertificateLeavesThePasswordAlone() throws {
        let secrets = FakeSecrets()
        var library = Library()
        let machine = Machine(id: id, name: "pi", url: URL(string: "https://10.0.0.2:6901")!, certificate: "OLD")
        try library.save(machine, credential: .password("secret"), in: secrets)
        secrets.state.withLock { $0.readFails = true }

        #expect(library.trust("NEW", for: id)?.certificate == "NEW")
        var renamed = library.machines[0]
        renamed.name = "raspberry"
        try library.save(renamed, credential: nil, in: secrets)
        #expect(library.machines == [renamed])
        #expect(secrets.state.withLock { $0.credentials } == [id: .password("secret")])
        #expect(secrets.state.withLock { $0.writes } == 1)
    }

    @Test func aRefusedWriteOrDeleteChangesNothing() throws {
        let secrets = FakeSecrets()
        var library = Library()
        let machine = Machine(id: id, name: "pi", url: URL(string: "https://10.0.0.2:6901")!)
        try library.save(machine, credential: .password("secret"), in: secrets)
        secrets.state.withLock { $0.writeFails = true }
        let before = library
        var moved = machine
        moved.url = URL(string: "https://10.0.0.3:6901")!
        #expect(throws: KeychainError.self) { try library.save(moved, credential: .password("other"), in: secrets) }
        #expect(throws: KeychainError.self) { try library.remove(id, in: secrets) }
        #expect(library == before)
    }
}
