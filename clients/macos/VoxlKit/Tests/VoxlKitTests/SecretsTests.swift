import Foundation
import Security
import Synchronization
import Testing
@testable import VoxlKit

/// Passwords in memory, failing on demand and noting what was asked of it.
final class FakeSecrets: SecretStore {
    struct State {
        var passwords: [UUID: String] = [:]
        var readFails = false
        var writeFails = false
        var writes = 0
    }
    let state = Mutex(State())

    func password(for id: UUID) throws -> String? {
        try state.withLock { s in
            if s.readFails { throw KeychainError(.read, errSecInteractionNotAllowed) }
            return s.passwords[id]
        }
    }

    func setPassword(_ password: String, for id: UUID) throws {
        try state.withLock { s in
            s.writes += 1
            if s.writeFails { throw KeychainError(password.isEmpty ? .delete : .save, errSecInteractionNotAllowed) }
            s.passwords[id] = password.isEmpty ? nil : password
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
        #expect(try keychain(errSecItemNotFound).password(for: id) == nil)
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled] {
            #expect(throws: KeychainError(.read, status)) { try keychain(status).password(for: id) }
        }
    }

    @Test func failedWritesAndDeletesSayWhichAndWhy() throws {
        #expect(throws: KeychainError(.save, errSecAuthFailed)) { try keychain(errSecAuthFailed).setPassword("a", for: id) }
        #expect(throws: KeychainError(.delete, errSecAuthFailed)) { try keychain(errSecAuthFailed).setPassword("", for: id) }
        try keychain(errSecItemNotFound).setPassword("", for: id)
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
        try keychain.setPassword("pässword", for: id)
        #expect(try keychain.password(for: id) == "pässword")
    }

    @Test func trustingACertificateLeavesThePasswordAlone() throws {
        let secrets = FakeSecrets()
        var library = Library()
        let machine = Machine(id: id, name: "pi", url: URL(string: "https://10.0.0.2:6901")!, certificate: "OLD")
        try library.save(machine, password: "secret", in: secrets)
        secrets.state.withLock { $0.readFails = true }

        #expect(library.trust("NEW", for: id)?.certificate == "NEW")
        var renamed = library.machines[0]
        renamed.name = "raspberry"
        try library.save(renamed, password: nil, in: secrets)
        #expect(library.machines == [renamed])
        #expect(secrets.state.withLock { $0.passwords } == [id: "secret"])
        #expect(secrets.state.withLock { $0.writes } == 1)
    }

    @Test func aRefusedWriteOrDeleteChangesNothing() throws {
        let secrets = FakeSecrets()
        var library = Library()
        let machine = Machine(id: id, name: "pi", url: URL(string: "https://10.0.0.2:6901")!)
        try library.save(machine, password: "secret", in: secrets)
        secrets.state.withLock { $0.writeFails = true }
        let before = library
        var moved = machine
        moved.url = URL(string: "https://10.0.0.3:6901")!
        #expect(throws: KeychainError.self) { try library.save(moved, password: "other", in: secrets) }
        #expect(throws: KeychainError.self) { try library.remove(id, in: secrets) }
        #expect(library == before)
    }
}
