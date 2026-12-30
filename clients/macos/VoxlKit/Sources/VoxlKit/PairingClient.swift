import CryptoKit
import Foundation
import Security

/// Why this Mac wasn't paired.
public enum PairingFailure: Error, Equatable, Sendable {
    /// No voxl answers there.
    case notFound
    case unencrypted
    /// `voxl pair` isn't running, or this voxl doesn't have it. The two answer the same.
    case notOpen
    case wrongCode
    /// Turned down in the machine's terminal.
    case refused
    case timedOut
    /// Another device is being paired.
    case busy
    case tooManyRequests
    /// Another certificate than at the start: someone may be in the middle.
    case certificateChanged
    /// voxl couldn't make or store the key, and its terminal says why. After `confirm` the key
    /// may work even so.
    case machineFailed
    /// Nothing was paired.
    case connectionLost
    /// The connection was lost when the machine may already have stored the key.
    case unknownOutcome
    /// An answer that isn't in the protocol.
    case unexpected
}

/// The pairing code, as docs/pairing.md derives it.
enum PairingCode {
    static func commitment(to nonce: Data) -> Data {
        Data(SHA256.hash(data: Data("voxl-pair-commit-v1\0".utf8) + nonce))
    }

    static func digits(certificate: Data, clientNonce: Data, serverNonce: Data, name: String) -> String {
        let name = Data(name.utf8)
        var input = Data("voxl-pair-code-v1\0".utf8) + certificate + clientNonce + serverNonce
        withUnsafeBytes(of: UInt32(name.count).bigEndian) { input.append(contentsOf: $0) }
        input += name
        let number = SHA256.hash(data: input).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let digits = String(number % 1_000_000)
        return String(repeating: "0", count: 6 - digits.count) + digits
    }

    /// 32 bytes from the system's secure random generator.
    static func nonce() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PairingFailure.unexpected
        }
        return Data(bytes)
    }
}

/// This Mac's side of docs/pairing.md, from `/pair/start` to a confirmed key. Keeps nothing and
/// trusts nothing: that's up to the user (`Pairing.done`). Throws a `PairingFailure`, or a
/// `CancellationError`.
struct PairingClient: Sendable {
    /// The machine's address, with an IP address.
    let machine: URL
    /// What the machine is to call this Mac.
    let name: String
    /// How long one request may take.
    static let patience = Duration.seconds(5)
    /// How long `confirm` may take, with all its repeats. voxl may need 10 seconds to store the
    /// key, and drops one that isn't confirmed within 30.
    static let confirmWithin = Duration.seconds(15)

    /// Sends a request, and gives up on it after the time it's given.
    var send: @Sendable (PinnedRequest, Duration) async throws -> PinnedRequest.Reply = { try await $0.send(timeout: $1) }
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var now: @Sendable () -> ContinuousClock.Instant = { .now }

    /// One `/pair/start` and what follows from it.
    struct Attempt: Sendable {
        /// Six digits.
        let code: String
        fileprivate let id: String
        /// SHA-256 of the certificate every later request has to find.
        fileprivate let certificate: String
    }

    /// Commits to a new nonce, reveals it once the machine has sent its own, and works out the code.
    func begin() async throws -> Attempt {
        let nonce = try PairingCode.nonce()
        let commitment = Hex.encode(PairingCode.commitment(to: nonce))
        let (answer, certificate) = try await ask("start", ["name": name, "commitment": commitment], pin: .any)
        guard case .ok(let fields) = answer else { throw failure(answer) }
        guard let id = fields.pairing, (1...256).contains(id.utf8.count),
              let serverNonce = fields.nonce.flatMap(Hex.decode32)
        else { throw PairingFailure.unexpected }
        let code = PairingCode.digits(certificate: certificate, clientNonce: nonce, serverNonce: serverNonce, name: name)
        let attempt = Attempt(code: code, id: id, certificate: Trust.fingerprint(of: certificate))

        let revealed = try await insist("reveal", ["nonce": Hex.encode(nonce)], attempt)
        guard case .ok(let fields) = revealed else { throw failure(revealed) }
        guard fields.status == "waiting" else { throw PairingFailure.unexpected }
        return attempt
    }

    /// Asks once a second until the code was typed.
    func waitForKey(_ attempt: Attempt) async throws -> DeviceKey {
        // voxl gives up after two minutes; a machine that never does isn't waited for either.
        for _ in 0..<180 {
            let answer = try await insist("result", [:], attempt)
            guard case .ok(let fields) = answer else { throw failure(answer) }
            switch fields.status {
            case "waiting": try await pause(.seconds(1))
            case "approved":
                guard let key = fields.key.flatMap({ DeviceKey($0, certificate: attempt.certificate) }) else {
                    throw PairingFailure.unexpected
                }
                return key
            default: throw PairingFailure.unexpected
            }
        }
        throw PairingFailure.timedOut
    }

    // MARK: Requests

    private struct Fields: Decodable {
        var pairing, nonce, status, key, error: String?
    }

    private enum Answer {
        case ok(Fields)
        /// One of the protocol's errors.
        case error(String)
        /// What an unknown path gets, so pairing isn't open.
        case closed
    }

    /// Sends one step once.
    private func ask(
        _ step: String, _ body: [String: String], pin: PinnedRequest.Pin, timeout: Duration = patience
    ) async throws -> (Answer, Data) {
        let json = try JSONEncoder().encode(body)
        let reply: PinnedRequest.Reply
        do {
            reply = try await send(.pairing(machine.appending(path: "pair/\(step)"), json: json, pin: pin), timeout)
        } catch PinnedRequest.Failure.wrongCertificate {
            throw PairingFailure.certificateChanged
        } catch PinnedRequest.Failure.notEncrypted {
            throw PairingFailure.unencrypted
        } catch is PinnedRequest.Failure {
            try Task.checkCancellation()
            throw PairingFailure.connectionLost
        }
        try Task.checkCancellation()
        guard pin.accepts(Trust.fingerprint(of: reply.certificate)) else { throw PairingFailure.certificateChanged }
        let fields = try? JSONDecoder().decode(Fields.self, from: reply.body)
        if reply.status == 200, let fields { return (.ok(fields), reply.certificate) }
        if let error = fields?.error { return (.error(error), reply.certificate) }
        return ([401, 404].contains(reply.status) ? .closed : .error(""), reply.certificate)
    }

    /// Sends a later step again while its answer gets lost or voxl asks for patience. The same
    /// request twice does no harm in any of them. Tries four times, or with a limit for as long
    /// as that allows, where one slow request can take up all of it.
    private func insist(
        _ step: String, _ body: [String: String], _ attempt: Attempt, within limit: Duration? = nil
    ) async throws -> Answer {
        let body = body.merging(["pairing": attempt.id]) { $1 }
        var last = PairingFailure.connectionLost
        let end = limit.map { now() + $0 }
        for i in 0..<(limit == nil ? 4 : .max) {
            if let end, now() >= end { break }
            if i > 0 { try await pause(min(.seconds(1), end.map { $0 - now() } ?? .seconds(1))) }
            let timeout = end.map { $0 - now() } ?? Self.patience
            guard timeout > .zero else { break }
            do {
                let (answer, _) = try await ask(step, body, pin: .only(attempt.certificate), timeout: timeout)
                guard case .error(let error) = answer, ["busy", "slow_down", "too_slow"].contains(error) else { return answer }
                last = failure(answer)
            } catch PairingFailure.connectionLost {
                last = .connectionLost
            }
        }
        throw last
    }

    private func failure(_ answer: Answer) -> PairingFailure {
        switch answer {
        case .closed: .notOpen
        case .ok: .unexpected
        case .error("wrong_code"): .wrongCode
        case .error("refused"): .refused
        case .error("timed_out"): .timedOut
        case .error("busy"): .busy
        case .error("slow_down"): .tooManyRequests
        case .error("too_slow"): .connectionLost
        case .error("unknown_pairing"): .notOpen
        case .error("internal"): .machineFailed
        case .error: .unexpected
        }
    }
}

// MARK: - Confirming

// The part of docs/pairing.md that may still change: how `confirm` can end. What the user is
// told about a cancelled or unfinished pairing is `Pairing.mayBeListed`.
extension PairingClient {
    /// Shows the machine that the key arrived, which makes the machine store it. Returning
    /// means it's time to ask the user: the machine says it's paired, or only its terminal can
    /// tell. Neither is proof of anything.
    func confirm(_ key: DeviceKey, _ attempt: Attempt) async throws {
        // Whether voxl is through with it. If not, it may still be storing the key.
        var isOver = false
        do {
            let answer = try await insist("confirm", ["key": key.secret], attempt, within: Self.confirmWithin)
            switch answer {
            case .ok(let fields) where fields.status == "paired": return
            // Pairing closes with the first `confirm` that works, so this may be the second.
            case .closed: isOver = true
            // Another `voxl pair` is open by now. This attempt is over, but a `confirm` whose
            // answer got lost may have been stored before.
            case .error("unknown_pairing"): throw PairingFailure.unknownOutcome
            default: throw failure(answer)
            }
        } catch PairingFailure.connectionLost, PairingFailure.busy, PairingFailure.tooManyRequests {
            // It may have arrived.
        }
        guard let needsLogin = try await status(of: .stats(machine, pin: .only(attempt.certificate))).map({ $0 == 401 }) else {
            throw PairingFailure.unknownOutcome
        }
        // Without a login every key works, so trying this one says nothing.
        guard needsLogin else { return }
        switch try await status(of: .stats(machine, key: key)) {
        case 200: return
        case 401: throw isOver ? PairingFailure.connectionLost : .unknownOutcome
        default: throw PairingFailure.unknownOutcome
        }
    }

    /// 200 or 401, or nil if there's no such answer.
    private func status(of request: PinnedRequest) async throws -> Int? {
        for i in 0..<3 {
            if i > 0 { try await pause(.seconds(1)) }
            do {
                let status = try await send(request, Self.patience).status
                if [200, 401].contains(status) { return status }
            } catch PinnedRequest.Failure.wrongCertificate {
                throw PairingFailure.certificateChanged
            } catch is PinnedRequest.Failure {}
        }
        return nil
    }
}
