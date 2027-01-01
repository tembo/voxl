import Foundation
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

@MainActor @Suite(.timeLimit(.minutes(1))) struct MachineFormTests {
    /// What the form did, and a stand-in for the network that answers when it's told to.
    @MainActor private final class Log {
        var saved: [(machine: Machine, password: String?)] = []
        var closed: [UUID?] = []
        private var answers: [CheckedContinuation<ServerProbe.Found?, Never>] = []
        nonisolated func find(_: ServerAddress) async -> ServerProbe.Found? { await ask() }
        private func ask() async -> ServerProbe.Found? { await withCheckedContinuation { answers.append($0) } }

        func waitForProbe() async throws {
            while answers.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        }

        /// Answers the oldest probe, and waits until `form` has dealt with it. Nothing tells when
        /// one drops an answer, so without a form this only gives it a moment.
        func answer(_ found: ServerProbe.Found?, to form: MachineForm? = nil) async throws {
            try await waitForProbe()
            answers.removeFirst().resume(returning: found)
            guard let form else { return try await Task.sleep(for: .milliseconds(20)) }
            while form.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private let log = Log()
    private let secrets = FakeSecrets()
    private let machine = Machine(name: "pi", url: URL(string: "https://10.0.0.2:6901")!, certificate: "OLD")

    private func form(_ existing: Machine?) -> MachineForm {
        MachineForm(
            existing: existing, find: log.find, save: { [log] in log.saved.append(($0, $1)) },
            onClose: { [log] in log.closed.append($0) })
    }

    private func found(_ url: String, certificate: String? = nil) -> ServerProbe.Found {
        .init(url: URL(string: url)!, certificate: certificate)
    }

    @Test func anUnencryptedAddressThatDoesNotAnswerIsAskedAbout() async throws {
        let f = form(machine)
        f.submit(address: "http://10.0.0.9:6901", name: "pi", password: "secret")
        try await log.answer(nil, to: f)
        #expect(f.question == .unencrypted(host: "10.0.0.9"))
        #expect(log.saved.isEmpty && log.closed.isEmpty)

        f.back()
        f.confirm()
        #expect(log.saved.isEmpty, "the answer was no")

        f.submit(address: "http://10.0.0.9:6901", name: "pi", password: "secret")
        try await log.answer(nil, to: f)
        f.confirm()
        #expect(log.saved.map(\.machine.url.absoluteString) == ["http://10.0.0.9:6901"])
        #expect(log.closed == [machine.id])
    }

    @Test func aSleepingMachineWithEncryptionIsSavedAtOnce() async throws {
        let f = form(machine)
        f.submit(address: "https://10.0.0.2:7000", name: "pi", password: "secret")
        try await log.answer(nil, to: f)
        #expect(f.question == nil && log.saved.map(\.machine.certificate) == ["OLD"])
    }

    @Test func aResultAfterCancelDoesNothing() async throws {
        let f = form(nil)
        f.submit(address: "https://10.0.0.2:6901", name: "", password: "secret")
        f.cancel()
        try await log.answer(found("https://10.0.0.2:6901"))
        #expect(log.saved.isEmpty && log.closed == [nil])
        f.cancel()
        f.submit(address: "https://10.0.0.2:6901", name: "", password: "secret")
        #expect(!f.isBusy && log.closed == [nil], "closed is closed")
    }

    @Test func aResultForFieldsThatChangedDoesNothing() async throws {
        let f = form(nil)
        f.submit(address: "https://10.0.0.2:6901", name: "first", password: "one")
        try await log.waitForProbe()
        f.edited()
        #expect(!f.isBusy)
        f.submit(address: "https://10.0.0.3:6901", name: "second", password: "two")
        try await log.answer(found("https://10.0.0.2:6901"))
        #expect(log.saved.isEmpty && f.isBusy, "the second one is still being looked for")
        try await log.answer(found("https://10.0.0.3:6901"), to: f)
        #expect(log.saved.map(\.machine.name) == ["second"] && log.saved.map(\.password) == ["two"])
    }

    @Test func aChangedCertificateIsShownNextToTheTrustedOne() async throws {
        let f = form(machine)
        f.submit(address: "10.0.0.2:6901", name: "pi", password: "secret")
        try await log.answer(found("https://10.0.0.2:6901", certificate: "NEW"), to: f)
        #expect(f.question == .certificate(CertificateChange(url: machine.url, trusted: "OLD", presented: "NEW")))
        #expect(CertificateChange(url: machine.url, trusted: "OLD", presented: "NEW").host == "10.0.0.2:6901")
        #expect(log.saved.isEmpty)
        f.confirm()
        #expect(log.saved.map(\.machine.certificate) == ["NEW"])
    }

    @Test func aPasswordThatCannotBeReadIsNotReplaced() async throws {
        secrets.state.withLock { $0.readFails = true }
        let f = form(machine)
        #expect(f.loadPassword(from: secrets) == "")
        #expect(f.problem != nil)
        f.submit(address: "https://10.0.0.2:6901", name: "renamed", password: "")
        try await log.answer(nil, to: f)
        #expect(log.saved.count == 1 && log.saved[0].password == nil)
    }

    @Test func aRefusedSaveKeepsTheSheetOpenAndSaysSo() async throws {
        let f = MachineForm(
            existing: nil, find: log.find, save: { _, _ in throw KeychainError(.save, errSecAuthFailed) },
            onClose: { [log] in log.closed.append($0) })
        f.submit(address: "https://10.0.0.2:6901", name: "", password: "secret")
        try await log.answer(found("https://10.0.0.2:6901"), to: f)
        #expect(f.problem != nil && !f.isBusy && log.closed.isEmpty)
    }
}
