import Foundation
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

@MainActor @Suite struct MachineFormTests {
    /// What the form did, and a stand-in for the network that answers when it's told to.
    @MainActor private final class Log {
        var saved: [(machine: Machine, password: String?)] = []
        var closed: [UUID?] = []
        private var answers: [CheckedContinuation<ServerProbe.Found?, Never>] = []
        nonisolated func find(_: ServerAddress) async -> ServerProbe.Found? { await ask() }
        private func ask() async -> ServerProbe.Found? { await withCheckedContinuation { answers.append($0) } }

        /// Answers the oldest probe, and lets the form deal with it.
        func answer(_ found: ServerProbe.Found?) async {
            for _ in 0..<200 where answers.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            guard !answers.isEmpty else {
                Issue.record("nothing was looked for")
                return
            }
            answers.removeFirst().resume(returning: found)
            try? await Task.sleep(for: .milliseconds(20))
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

    @Test func anUnencryptedAddressThatDoesNotAnswerIsAskedAbout() async {
        let f = form(machine)
        f.submit(address: "http://10.0.0.9:6901", name: "pi", password: "secret")
        await log.answer(nil)
        #expect(f.question == .unencrypted(host: "10.0.0.9"))
        #expect(log.saved.isEmpty && log.closed.isEmpty)

        f.back()
        f.confirm()
        #expect(log.saved.isEmpty, "the answer was no")

        f.submit(address: "http://10.0.0.9:6901", name: "pi", password: "secret")
        await log.answer(nil)
        f.confirm()
        #expect(log.saved.map(\.machine.url.absoluteString) == ["http://10.0.0.9:6901"])
        #expect(log.closed == [machine.id])
    }

    /// What a link or a nearby machine fills in has no scheme, so it may turn out unencrypted.
    @Test func aLinkToAnUnencryptedMachineIsAskedAbout() async throws {
        let link = try #require(ServerAddress("voxl://10.0.0.9:6901/?token=secret"))
        let f = form(nil)
        f.submit(address: link.text, name: "", password: try #require(link.password))
        await log.answer(.init(url: try #require(link.candidates.last), certificate: nil))
        #expect(f.question == .unencrypted(host: "10.0.0.9"))
        #expect(log.saved.isEmpty && log.closed.isEmpty)

        f.confirm()
        #expect(log.saved.map(\.machine.url.absoluteString) == ["http://10.0.0.9:6901"])
        #expect(log.saved.map(\.password) == ["secret"])
    }

    @Test func aSleepingMachineWithEncryptionIsSavedAtOnce() async {
        let f = form(machine)
        f.submit(address: "https://10.0.0.2:7000", name: "pi", password: "secret")
        await log.answer(nil)
        #expect(f.question == nil && log.saved.map(\.machine.certificate) == ["OLD"])
    }

    @Test func aResultAfterCancelDoesNothing() async {
        let f = form(nil)
        f.submit(address: "https://10.0.0.2:6901", name: "", password: "secret")
        f.cancel()
        await log.answer(found("https://10.0.0.2:6901"))
        #expect(log.saved.isEmpty && log.closed == [nil])
        f.cancel()
        f.submit(address: "https://10.0.0.2:6901", name: "", password: "secret")
        #expect(!f.isBusy && log.closed == [nil], "closed is closed")
    }

    @Test func aResultForFieldsThatChangedDoesNothing() async {
        let f = form(nil)
        f.submit(address: "https://10.0.0.2:6901", name: "first", password: "one")
        f.edited()
        #expect(!f.isBusy)
        f.submit(address: "https://10.0.0.3:6901", name: "second", password: "two")
        await log.answer(found("https://10.0.0.2:6901"))
        #expect(log.saved.isEmpty && f.isBusy, "the second one is still being looked for")
        await log.answer(found("https://10.0.0.3:6901"))
        #expect(log.saved.map(\.machine.name) == ["second"] && log.saved.map(\.password) == ["two"])
    }

    @Test func aChangedCertificateIsShownNextToTheTrustedOne() async {
        let f = form(machine)
        f.submit(address: "10.0.0.2:6901", name: "pi", password: "secret")
        await log.answer(found("https://10.0.0.2:6901", certificate: "NEW"))
        #expect(f.question == .certificate(CertificateChange(url: machine.url, trusted: "OLD", presented: "NEW")))
        #expect(CertificateChange(url: machine.url, trusted: "OLD", presented: "NEW").host == "10.0.0.2:6901")
        #expect(log.saved.isEmpty)
        f.confirm()
        #expect(log.saved.map(\.machine.certificate) == ["NEW"])
    }

    @Test func aPasswordThatCannotBeReadIsNotReplaced() async {
        secrets.state.withLock { $0.readFails = true }
        let f = form(machine)
        #expect(f.loadPassword(from: secrets) == "")
        #expect(f.problem != nil)
        f.submit(address: "https://10.0.0.2:6901", name: "renamed", password: "")
        await log.answer(nil)
        #expect(log.saved.count == 1 && log.saved[0].password == nil)
    }

    @Test func aKeyIsOnlyKeptForTheCertificateItCameWith() async throws {
        let certificate = Array(repeating: "AB", count: 32).joined(separator: ":")
        let key = try #require(DeviceKey("voxl_" + String(repeating: "5a", count: 32), certificate: certificate))
        try secrets.setCredential(.deviceKey(key), for: machine.id)
        let f = form(machine)
        #expect(f.loadPassword(from: secrets) == "" && f.isPaired)

        // Another certificate, also one the system trusts, or none at all.
        for (url, presented) in [("https://10.0.0.2:6901", "OTHER"), ("http://10.0.0.2:6901", nil)] as [(String, String?)] {
            f.submit(address: url, name: "pi", password: "")
            await log.answer(.init(url: URL(string: url)!, certificate: nil, presented: presented))
            #expect(f.problem != nil && f.question == nil && log.saved.isEmpty, "trusting it isn't offered")
            f.confirm()
            #expect(log.saved.isEmpty)
        }
        // Its own, at a new address.
        f.submit(address: "https://10.0.0.3:6901", name: "pi", password: "")
        await log.answer(.init(url: URL(string: "https://10.0.0.3:6901")!, certificate: certificate, presented: certificate))
        #expect(log.saved.map(\.machine.url.absoluteString) == ["https://10.0.0.3:6901"] && log.saved[0].password == nil)
    }

    @Test func aRefusedSaveKeepsTheSheetOpenAndSaysSo() async {
        let f = MachineForm(
            existing: nil, find: log.find, save: { _, _ in throw KeychainError(.save, errSecAuthFailed) },
            onClose: { [log] in log.closed.append($0) })
        f.submit(address: "https://10.0.0.2:6901", name: "", password: "secret")
        await log.answer(found("https://10.0.0.2:6901"))
        #expect(f.problem != nil && !f.isBusy && log.closed.isEmpty)
    }
}
