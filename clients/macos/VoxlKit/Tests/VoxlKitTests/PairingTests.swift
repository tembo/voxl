import CryptoKit
import Foundation
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

/// voxl's side of docs/pairing.md, as far as the Mac can see it.
private final class FakeMachine: Sendable {
    enum Trouble { case lost, lostAfterwards, certificate, reply(Int, String) }
    static let busy = Trouble.reply(409, #"{"error":"busy"}"#)
    struct State {
        var certificate = Data(repeating: 7, count: 32)
        /// What goes wrong with a step, once each, in order.
        var trouble: [String: [Trouble]] = [:]
        var typed = false
        /// Steps whose answer waits until the test lets it go.
        var held: Set<String> = []
        /// How long the answers to a step take, one each. voxl does what was asked all the same.
        var delays: [String: [Duration]] = [:]
        /// Passes only by waiting for answers and between requests.
        var now = ContinuousClock.now
        var wasCancelled = false
        var requests: [PinnedRequest] = []
        var timeouts: [Duration] = []
        var commitments: [String] = []
        var nonces: [String] = []
        var stored = false
        var isOpen = true
        var hasLogin = true
    }
    static let key = "voxl_" + String(repeating: "5a", count: 32)
    static let serverNonce = Data(repeating: 9, count: 32)
    let state = Mutex(State())

    var steps: [String] { state.withLock { $0.requests.map { $0.url.lastPathComponent } } }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    func client(_ url: URL, _ name: String) -> PairingClient {
        PairingClient(
            machine: url, name: name, send: send,
            pause: { [self] time in
                set { $0.now += time }
                try await Task.sleep(for: .milliseconds(1))
            },
            now: { [self] in state.withLock { $0.now } })
    }

    @Sendable func send(_ request: PinnedRequest, timeout: Duration) async throws -> PinnedRequest.Reply {
        let step = request.url.lastPathComponent
        let trouble: Trouble? = state.withLock { s in
            s.requests.append(request)
            s.timeouts.append(timeout)
            guard var list = s.trouble[step], !list.isEmpty else { return nil }
            defer { s.trouble[step] = list }
            return list.removeFirst()
        }
        do {
            while state.withLock({ $0.held.contains(step) }) { try await Task.sleep(for: .milliseconds(1)) }
        } catch {
            set { $0.wasCancelled = true }
            throw error
        }
        let isLate = state.withLock { s in
            guard var list = s.delays[step], !list.isEmpty else { return false }
            let delay = list.removeFirst()
            s.delays[step] = list
            s.now += min(delay, timeout)
            return delay > timeout
        }
        var status = 0, body = ""
        switch trouble {
        case .lost: throw PinnedRequest.Failure.noAnswer
        case .certificate: throw PinnedRequest.Failure.wrongCertificate
        case .reply(let s, let b): (status, body) = (s, b)
        case .lostAfterwards:
            _ = handle(step, request)
            throw PinnedRequest.Failure.noAnswer
        case nil: (status, body) = handle(step, request)
        }
        if isLate { throw PinnedRequest.Failure.noAnswer }
        return .init(status: status, body: Data(body.utf8), certificate: state.withLock { $0.certificate })
    }

    private func handle(_ step: String, _ request: PinnedRequest) -> (Int, String) {
        let fields = (try? JSONDecoder().decode([String: String].self, from: request.body)) ?? [:]
        return state.withLock { s in
            if step == "stats" {
                if !s.hasLogin { return (200, "{}") }
                return s.stored && request.headers == ["Authorization: Bearer \(Self.key)"] ? (200, "{}") : (401, "")
            }
            guard s.isOpen else { return (s.hasLogin ? 401 : 404, "") }
            switch step {
            case "start":
                s.commitments.append(fields["commitment"]!)
                return (200, #"{"pairing":"id\#(s.commitments.count)","nonce":"\#(Hex.encode(Self.serverNonce))","new":1}"#)
            case "reveal":
                let nonce = Hex.decode32(fields["nonce"]!)!
                guard Hex.encode(PairingCode.commitment(to: nonce)) == s.commitments.last else { return (410, #"{"error":"wrong_nonce"}"#) }
                s.nonces.append(fields["nonce"]!)
                return (200, #"{"status":"waiting"}"#)
            case "result":
                return (200, s.typed ? #"{"status":"approved","key":"\#(Self.key)"}"# : #"{"status":"waiting"}"#)
            default:
                guard fields["key"] == Self.key else { return (400, #"{"error":"bad_request"}"#) }
                (s.stored, s.isOpen) = (true, false)
                return (200, #"{"status":"paired"}"#)
            }
        }
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct PairingTests {
    @MainActor private final class Log {
        var library = Library()
        var closed: [UUID?] = []
    }
    private let log = Log()
    private let secrets = FakeSecrets()
    private let machine = FakeMachine()
    private let address = ServerAddress("192.0.2.1:6901")!
    private let url = URL(string: "https://192.0.2.1:6901")!

    private func pairing(existing: UUID? = nil, typed: String? = nil, locate: (@Sendable (ServerAddress) async throws -> URL)? = nil) -> Pairing {
        let url = url
        return Pairing(
            .init(address: typed.flatMap(ServerAddress.init) ?? address, name: "frame\u{202e}work", existing: existing), device: "Büro 💻",
            locate: locate ?? { _ in url }, client: machine.client,
            save: { [log, secrets] in try log.library.pair($0, in: secrets).id }, onClose: { [log] in log.closed.append($0) })
    }

    private func reach(_ p: Pairing, _ what: Comment, _ condition: (Pairing.Step) -> Bool) async throws {
        for _ in 0..<2000 {
            if condition(p.step) { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("\(what): \(p.step)")
    }

    private func isCode(_ s: Pairing.Step) -> Bool { if case .code = s { true } else { false } }
    private func hasFailed(_ s: Pairing.Step) -> Bool { if case .failed = s { true } else { false } }

    private var nothingStored: Bool {
        secrets.state.withLock { $0.writes == 0 && $0.credentials.isEmpty } && log.library == Library()
    }

    // MARK: The code

    private nonisolated static func run(_ from: UInt8) -> Data { Data((0..<32).map { from + $0 }) }

    @Test func theCommitmentIsTheOneInTheDocs() {
        #expect(Hex.encode(PairingCode.commitment(to: Self.run(0x20)))
            == "53b8163530012aafa129a7615a206260b5bc298bf2b731c2f17b1a75c6baf8e5")
    }

    @Test(arguments: [
        (run(0), run(0x20), run(0x40), "Darren's MacBook Pro", "480326"),
        (run(0), run(0x20), run(0x40), "Büro 💻", "990654"),
        (run(1), run(0x20), run(0x40), "Darren's MacBook Pro", "978491"),
        (Data(SHA256.hash(data: Data("abc".utf8))), Data(repeating: 0xff, count: 32), Data(count: 32), "Mac", "454094"),
        (run(0), run(0x20), run(0x40), "Mac 56", "000244"),
    ]) func theCodesAreTheOnesInTheDocs(certificate: Data, client: Data, server: Data, name: String, code: String) {
        #expect(PairingCode.digits(certificate: certificate, clientNonce: client, serverNonce: server, name: name) == code)
    }

    // MARK: The way to Done

    @Test func nothingIsKeptUntilDone() async throws {
        let p = pairing()
        #expect(machine.steps.isEmpty, "opening the sheet contacts nobody")
        p.start()
        try await reach(p, "no code", isCode)
        let nonce = try #require(machine.state.withLock { $0.nonces.first }.flatMap(Hex.decode32))
        #expect(p.step == .code(PairingCode.digits(
            certificate: Data(repeating: 7, count: 32), clientNonce: nonce, serverNonce: FakeMachine.serverNonce, name: "Büro 💻")))
        p.done()
        #expect(log.closed.isEmpty, "there's nothing to be done with yet")

        machine.set { $0.typed = true }
        try await reach(p, "no answer") { $0 == .askUser }
        try await Task.sleep(for: .milliseconds(100))
        #expect(p.step == .askUser && nothingStored && log.closed.isEmpty, "it waits for the user")

        p.done()
        let saved = try #require(log.library.machines.first)
        let certificate = Array(repeating: "07", count: 32).joined(separator: ":")
        #expect(saved.name == "framework" && saved.url == url && saved.certificate == certificate)
        #expect(secrets.state.withLock { $0.credentials } == [saved.id: .deviceKey(DeviceKey(FakeMachine.key, certificate: certificate)!)])
        #expect(log.closed == [saved.id])
        p.done()
        p.cancel()
        #expect(log.closed == [saved.id], "closed is closed")
    }

    @Test func pairingSendsNoCredentialAndPinsAfterTheFirstRequest() async throws {
        machine.set { $0.typed = true }
        let p = pairing()
        p.start()
        try await reach(p, "no answer") { $0 == .askUser }
        let requests = machine.state.withLock { $0.requests }
        #expect(requests.map(\.url.lastPathComponent) == ["start", "reveal", "result", "confirm"])
        #expect(requests.allSatisfy { $0.headers == ["Content-Type: application/json"] })
        #expect(requests.first?.pin == .any)
        #expect(requests.dropFirst().allSatisfy { $0.pin == .only(Array(repeating: "07", count: 32).joined(separator: ":")) })
    }

    @Test func aKeyTheKeychainRefusesChangesNothingAndDoneCanBeTriedAgain() async throws {
        machine.set { $0.typed = true }
        secrets.state.withLock { $0.writeFails = true }
        let p = pairing()
        p.start()
        try await reach(p, "no answer") { $0 == .askUser }
        p.done()
        #expect(p.problem != nil && p.step == .askUser && log.closed.isEmpty && log.library == Library())
        secrets.state.withLock { $0.writeFails = false }
        p.done()
        #expect(log.library.machines.count == 1 && log.closed.count == 1)
    }

    // MARK: Failures

    private nonisolated static let errors: [(String, Int, String, PairingFailure)] = [
        ("start", 401, "", .notOpen), ("start", 404, "", .notOpen),
        ("start", 409, "busy", .busy), ("start", 429, "slow_down", .tooManyRequests),
        ("start", 400, "bad_request", .unexpected), ("start", 408, "too_slow", .connectionLost),
        ("start", 413, "too_large", .unexpected), ("start", 500, "internal", .machineFailed),
        ("start", 403, "", .unexpected), ("reveal", 410, "wrong_nonce", .unexpected),
        ("reveal", 410, "timed_out", .timedOut), ("reveal", 401, "", .notOpen),
        ("result", 410, "wrong_code", .wrongCode), ("result", 410, "refused", .refused),
        ("result", 410, "timed_out", .timedOut), ("result", 410, "unknown_pairing", .notOpen),
        ("result", 410, "internal", .machineFailed), ("result", 401, "", .notOpen),
        ("confirm", 500, "internal", .machineFailed), ("confirm", 410, "timed_out", .timedOut),
        ("confirm", 400, "bad_request", .unexpected),
    ]

    @Test(arguments: errors) func everyErrorEndsTheAttempt(step: String, status: Int, error: String, failure: PairingFailure) async throws {
        machine.set {
            $0.typed = true
            $0.trouble[step] = [.reply(status, error.isEmpty ? "sign in" : #"{"error":"\#(error)"}"#)]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no failure", hasFailed)
        // Storing the key may have failed at the last moment, when it was already there.
        #expect(p.step == .failed(failure) && p.mayBeListed == (step == "confirm" && error == "internal"))
        p.done()
        #expect(nothingStored && log.closed.isEmpty)
    }

    @Test(arguments: [
        ("start", #"{"pairing":"p","nonce":"4040"}"#), ("start", #"{"pairing":"","nonce":"\#(String(repeating: "40", count: 32))"}"#),
        ("start", "not JSON"), ("reveal", #"{"status":"paired"}"#), ("result", #"{"status":"approved"}"#),
        ("result", #"{"status":"approved","key":"voxl_x\r\nHost: y"}"#), ("confirm", #"{"status":"waiting"}"#),
    ]) func answersOutsideTheProtocolEndTheAttempt(step: String, body: String) async throws {
        machine.set {
            $0.typed = true
            $0.trouble[step] = [.reply(200, body)]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no failure", hasFailed)
        #expect(p.step == .failed(.unexpected) && nothingStored)
    }

    @Test(arguments: [PairingFailure.notFound, .unencrypted])
    func aMachineThatCannotPairIsSentNothing(failure: PairingFailure) async throws {
        let p = pairing(locate: { _ in throw failure })
        p.start()
        try await reach(p, "no failure", hasFailed)
        #expect(p.step == .failed(failure) && machine.steps.isEmpty)
    }

    @Test(arguments: ["reveal", "result", "confirm"]) func anotherCertificateEndsTheAttempt(step: String) async throws {
        machine.set {
            $0.typed = true
            $0.trouble[step] = [.certificate]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no failure", hasFailed)
        #expect(p.step == .failed(.certificateChanged) && machine.steps.last == step && nothingStored)
    }

    @Test func tryingAgainUsesANewNonce() async throws {
        machine.set { $0.trouble["result"] = [.reply(410, #"{"error":"wrong_code"}"#)] }
        let p = pairing()
        p.start()
        try await reach(p, "no failure") { $0 == .failed(.wrongCode) }
        p.start()
        try await reach(p, "no second code", isCode)
        let s = machine.state.withLock { $0 }
        #expect(s.commitments.count == 2 && Set(s.commitments).count == 2 && Set(s.nonces).count == 2)
        p.cancel()
    }

    // MARK: Lost answers

    @Test(arguments: ["reveal", "result"]) func aLostAnswerIsAskedForAgain(step: String) async throws {
        machine.set {
            $0.typed = true
            $0.trouble[step] = [.lostAfterwards, .reply(429, #"{"error":"slow_down"}"#), .lost]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no answer") { $0 == .askUser }
        #expect(Set(machine.state.withLock { $0.nonces }).count == 1)
    }

    @Test func aLostStartIsNotRepeatedByItself() async throws {
        machine.set { $0.trouble["start"] = [.lost] }
        let p = pairing()
        p.start()
        try await reach(p, "no failure", hasFailed)
        #expect(p.step == .failed(.connectionLost) && machine.steps == ["start"])
    }

    @Test func aLostConfirmationIsSettledByTryingTheKey() async throws {
        machine.set {
            $0.typed = true
            $0.trouble["confirm"] = [.lost, .reply(409, #"{"error":"busy"}"#), .lostAfterwards]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no answer") { $0 == .askUser }
        #expect(machine.steps.suffix(6) == ["confirm", "confirm", "confirm", "confirm", "stats", "stats"] && nothingStored)
        #expect(machine.state.withLock { $0.requests.suffix(2).map(\.headers.isEmpty) } == [true, false])
    }

    /// Any key works there, so only the terminal can tell, and the user is asked.
    @Test func withoutALoginTheKeyIsNotTried() async throws {
        machine.set {
            $0.typed = true
            $0.hasLogin = false
            $0.trouble["confirm"] = [.lostAfterwards]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no answer") { $0 == .askUser }
        #expect(machine.steps.suffix(3) == ["confirm", "confirm", "stats"] && p.mayBeListed && nothingStored)
        #expect(machine.state.withLock { $0.requests.last?.headers.isEmpty } == true)
    }

    @Test func aConfirmationThatNeverArrivedPairsNothing() async throws {
        machine.set {
            $0.typed = true
            $0.trouble["confirm"] = [.reply(401, "")]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no failure", hasFailed)
        #expect(p.step == .failed(.connectionLost) && !p.mayBeListed && nothingStored)
    }

    /// Someone ran `voxl pair` again after a `confirm` was stored and its answer got lost. A 410
    /// ends the attempt: what `/stats` says doesn't matter anymore, whether or not it needs a login.
    @Test(arguments: [true, false], [true, false])
    func anUnknownPairingNeverLeadsToDone(hasLogin: Bool, isStored: Bool) async throws {
        machine.set {
            $0.typed = true
            $0.hasLogin = hasLogin
            $0.trouble["confirm"] = [isStored ? .lostAfterwards : .lost, .reply(410, #"{"error":"unknown_pairing"}"#)]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no failure") { $0 == .askUser || hasFailed($0) }
        #expect(p.step == .failed(.unknownOutcome) && p.mayBeListed)
        #expect(machine.steps.last == "confirm", "the key isn't tried")
        p.done()
        #expect(nothingStored && log.closed.isEmpty)
    }

    // MARK: A slow confirmation

    /// Pairs up to where `confirm` ended, and returns how long that took and the time each
    /// request from there on was given.
    private func confirm(_ p: Pairing) async throws -> (took: Duration, timeouts: [Duration]) {
        machine.set { $0.typed = true }
        let start = machine.state.withLock { $0.now }
        p.start()
        try await reach(p, "no end") { $0 == .askUser || hasFailed($0) }
        #expect(nothingStored)
        return machine.state.withLock { s in
            (s.now - start, Array(s.timeouts[s.requests.firstIndex { $0.url.lastPathComponent == "confirm" }!...]))
        }
    }

    @Test func aConfirmationMayTakeTenSeconds() async throws {
        machine.set { $0.delays["confirm"] = [.seconds(10)] }
        let p = pairing()
        let (took, timeouts) = try await confirm(p)
        #expect(p.step == .askUser && machine.steps == ["start", "reveal", "result", "confirm"])
        #expect(took == .seconds(10) && timeouts == [.seconds(15)])
        #expect(machine.state.withLock { $0.timeouts.dropLast() } == [.seconds(5), .seconds(5), .seconds(5)])
    }

    /// One wait, then `/stats`. If the key doesn't work by then, it may still be on its way.
    @Test(arguments: [true, false]) func aConfirmationThatIsNeverAnsweredIsWaitedForOnce(isStored: Bool) async throws {
        machine.set {
            $0.delays["confirm"] = [.seconds(3600)]
            if !isStored { $0.trouble["confirm"] = [.reply(200, "")] }
        }
        let p = pairing()
        let (took, timeouts) = try await confirm(p)
        #expect(p.step == (isStored ? .askUser : .failed(.unknownOutcome)) && p.mayBeListed)
        #expect(machine.steps.suffix(4) == ["result", "confirm", "stats", "stats"])
        #expect(took == .seconds(15) && timeouts == [.seconds(15), .seconds(5), .seconds(5)])
    }

    /// Storing the key took voxl too long. It may turn up later, so that isn't asked about.
    @Test func aConfirmationThatFailsAfterAWhileEndsTheAttempt() async throws {
        machine.set {
            $0.delays["confirm"] = [.seconds(6)]
            $0.trouble["confirm"] = [.reply(500, #"{"error":"internal"}"#)]
        }
        let p = pairing()
        _ = try await confirm(p)
        #expect(p.step == .failed(.machineFailed) && p.mayBeListed && machine.steps.last == "confirm")
        p.done()
        #expect(nothingStored && log.closed.isEmpty)
    }

    /// Repeats share the 15 seconds, whether voxl asks for them or the connection fails.
    @Test(arguments: [FakeMachine.busy, .lost]) private func repeatedConfirmationsHaveOneLimit(trouble: FakeMachine.Trouble) async throws {
        machine.set { $0.trouble["confirm"] = Array(repeating: trouble, count: 100) }
        let p = pairing()
        let (took, timeouts) = try await confirm(p)
        #expect(p.step == .failed(.unknownOutcome) && p.mayBeListed)
        #expect(took == .seconds(15) && timeouts == (1...15).reversed().map { .seconds($0) } + [.seconds(5), .seconds(5)])
    }

    /// The pause before a repeat counts too, and ends with the 15 seconds.
    @Test func aLateBusyDoesNotDelayWhatComesAfter() async throws {
        machine.set {
            $0.trouble["confirm"] = [FakeMachine.busy]
            $0.delays["confirm"] = [.milliseconds(14_800)]
        }
        let p = pairing()
        let (took, timeouts) = try await confirm(p)
        #expect(p.step == .failed(.unknownOutcome) && p.mayBeListed)
        #expect(took == .seconds(15) && timeouts == [.seconds(15), .seconds(5), .seconds(5)])
    }

    @Test func aSlowConfirmationAfterARepeatOnlyGetsWhatIsLeft() async throws {
        machine.set {
            $0.trouble["confirm"] = [FakeMachine.busy, .lost]
            $0.delays["confirm"] = [.zero, .zero, .seconds(3600)]
        }
        let p = pairing()
        let (took, timeouts) = try await confirm(p)
        #expect(p.step == .askUser && took == .seconds(15))
        #expect(timeouts == [15, 14, 13, 5, 5].map { .seconds($0) })
    }

    @Test func notKnowingWhetherItWasStoredIsSaid() async throws {
        machine.set {
            $0.typed = true
            $0.trouble["confirm"] = [.lostAfterwards, .lost, .lost, .lost]
            $0.trouble["stats"] = [.lost, .lost, .lost]
        }
        let p = pairing()
        p.start()
        try await reach(p, "no failure", hasFailed)
        #expect(p.step == .failed(.unknownOutcome) && p.mayBeListed && nothingStored)
        p.cancel()
        #expect(log.closed == [nil], "it was said already")
    }

    // MARK: Cancelling

    @Test(arguments: ["start", "reveal", "result"]) func cancellingBeforeTheKeyIsConfirmedJustCloses(step: String) async throws {
        machine.set {
            $0.typed = true
            $0.held = [step]
        }
        let p = pairing()
        p.start()
        for _ in 0..<1000 where machine.steps.last != step { try await Task.sleep(for: .milliseconds(2)) }
        p.cancel()
        #expect(log.closed == [nil])
        machine.set { $0.held = [] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.steps.last == step && nothingStored, "it went on")
        p.start()
        #expect(machine.steps.last == step, "closed is closed")
    }

    @Test(arguments: [true, false]) func cancellingOnceTheMachineMayListThisMacSaysSo(isWaiting: Bool) async throws {
        machine.set {
            $0.typed = true
            if isWaiting { $0.held = ["confirm"] }
        }
        let p = pairing()
        p.start()
        if isWaiting {
            for _ in 0..<1000 where machine.steps.last != "confirm" { try await Task.sleep(for: .milliseconds(2)) }
            #expect(p.step == .confirming)
        } else {
            try await reach(p, "no answer") { $0 == .askUser }
        }
        p.cancel()
        #expect(p.step == .cancelled && p.mayBeListed && log.closed.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.state.withLock { $0.wasCancelled } == isWaiting, "the request is dropped, not waited for")
        machine.set { $0.held = [] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.steps.last == "confirm", "it went on")
        p.done()
        #expect(p.step == .cancelled && nothingStored, "the key is forgotten")
        p.cancel()
        #expect(log.closed == [nil])
    }

    // MARK: Saved machines

    private func pairAndFinish(existing: UUID? = nil, typed: String? = nil) async throws {
        machine.set { $0.typed = true }
        let p = pairing(existing: existing, typed: typed)
        p.start()
        try await reach(p, "no answer") { $0 == .askUser }
        p.done()
    }

    @Test func pairingASavedMachineUpdatesIt() async throws {
        let certificate = Array(repeating: "07", count: 32).joined(separator: ":")
        let saved = Machine(name: "Mine", url: url, certificate: "OLD", os: "linux")
        try log.library.save(saved, credential: .password("old"), in: secrets)
        try await pairAndFinish()
        #expect(log.library.machines == [Machine(id: saved.id, name: "Mine", url: url, certificate: certificate, os: "linux")])
        #expect(secrets.state.withLock { $0.credentials.count } == 1)
        guard case .deviceKey = try secrets.credential(for: saved.id) else { return #expect(Bool(false), "still the password") }

        try log.library.remove(saved.id, in: secrets)
        #expect(secrets.state.withLock { $0.credentials.isEmpty }, "its key goes with it")
    }

    /// The machine the user chose is updated, wherever it answers now.
    @Test func theMachineChosenToPairAgainWins() async throws {
        let chosen = Machine(name: "Chosen", url: URL(string: "https://192.0.2.77:6901")!)
        let atTheAddress = Machine(name: "There", url: url)
        for m in [atTheAddress, chosen] { try log.library.save(m, credential: .password(m.name), in: secrets) }
        try await pairAndFinish(existing: chosen.id)
        #expect(log.library.machines.map(\.id) == [atTheAddress.id, chosen.id] && log.library.machines[1].url == url)
        #expect(try secrets.credential(for: atTheAddress.id) == .password("There"))
        guard case .deviceKey = try secrets.credential(for: chosen.id) else { return #expect(Bool(false), "still the password") }
    }

    /// Without a port, several are tried. Only the one that paired is the machine's.
    @Test(arguments: ["framework", "192.0.2.1"]) func onlyTheEndpointThatPairedIsUpdated(typed: String) async throws {
        let other = Machine(name: "Tailscale", url: URL(string: "https://\(typed):6443")!, certificate: "OTHER")
        try log.library.save(other, credential: .password("other"), in: secrets)
        try await pairAndFinish(typed: typed)
        #expect(log.library.machines.count == 2 && log.library.machines[0] == other)
        #expect(try secrets.credential(for: other.id) == .password("other"))
        let paired = try #require(log.library.machines.last)
        guard case .deviceKey = try secrets.credential(for: paired.id) else { return #expect(Bool(false), "no key") }
        #expect(paired.url == url)
    }

    /// A machine saved by its name is the same one, though pairing goes to its IP address.
    @Test func aMachineSavedByTheTypedNameIsUpdated() async throws {
        let saved = Machine(name: "Mine", url: URL(string: "https://framework:6901")!)
        try log.library.save(saved, credential: .password("old"), in: secrets)
        try await pairAndFinish(typed: "Framework")
        #expect(log.library.machines.map(\.id) == [saved.id] && log.library.machines[0].url == url)
    }

    /// Two machines made from one disk image have the same certificate.
    @Test func aCloneIsNotTakenForTheMachineItWasMadeFrom() async throws {
        let certificate = Array(repeating: "07", count: 32).joined(separator: ":")
        let original = Machine(name: "Original", url: URL(string: "https://192.0.2.77:6901")!, certificate: certificate)
        let key = Credential.deviceKey(try #require(DeviceKey("voxl_" + String(repeating: "11", count: 32), certificate: certificate)))
        try log.library.save(original, credential: key, in: secrets)
        try await pairAndFinish()
        #expect(log.library.machines.count == 2 && log.library.machines[0] == original)
        #expect(try secrets.credential(for: original.id) == key && secrets.state.withLock { $0.credentials.count } == 2)
    }

    @Test func anotherMachineIsNotTakenForASavedOne() async throws {
        let certificate = Array(repeating: "07", count: 32).joined(separator: ":")
        // A second voxl on the same computer has the same certificate and another port.
        let other = Machine(name: "Other", url: URL(string: "https://192.0.2.1:6902")!, certificate: certificate)
        try log.library.save(other, credential: .password("other"), in: secrets)
        try await pairAndFinish()
        #expect(log.library.machines.count == 2 && log.library.machines[0] == other)
        #expect(try secrets.credential(for: other.id) == .password("other"))
    }
}
