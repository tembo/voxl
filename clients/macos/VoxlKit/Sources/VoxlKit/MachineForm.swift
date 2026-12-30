import Foundation
import Observation
import VoxlProtocol

/// A machine shows a certificate that has to be accepted first.
public struct CertificateChange: Equatable, Sendable {
    /// Host and port.
    public let host: String
    /// SHA-256 of the certificate accepted before, if there was one.
    public let trusted: String?
    /// SHA-256 of the one it shows now.
    public let presented: String

    public init(url: URL, trusted: String?, presented: String) {
        host = (url.host() ?? "") + (url.port.map { ":\($0)" } ?? "")
        self.trusted = trusted
        self.presented = presented
    }
}

/// What happens between "Add" or "Save" and a saved machine: finding the server, and the
/// questions to answer before it's sent a password.
@MainActor @Observable
public final class MachineForm {
    public enum Question: Equatable, Sendable {
        case certificate(CertificateChange)
        /// Others can read what's sent to this host.
        case unencrypted(host: String)
    }

    public private(set) var isBusy = false
    public private(set) var problem: String?
    public private(set) var question: Question?

    /// The machine to change; nil adds one.
    private let existing: Machine?
    private let find: @Sendable (ServerAddress) async -> ServerProbe.Found?
    /// A nil password leaves the saved one alone.
    private let save: @MainActor (Machine, String?) throws -> Void
    /// Called once, with the machine that was saved, or nil if it was cancelled.
    private let onClose: @MainActor (UUID?) -> Void

    private var savedPassword = ""
    /// The device key it signs in with, unless a password is entered.
    private var savedKey: DeviceKey?
    public var isPaired: Bool { savedKey != nil }
    /// What was submitted, to be saved once the question is answered.
    private var pending: (machine: Machine, password: String?)?
    private var probe: Task<Void, Never>?
    private var isClosed = false

    public init(
        existing: Machine?, find: @escaping @Sendable (ServerAddress) async -> ServerProbe.Found? = ServerProbe.find,
        save: @escaping @MainActor (Machine, String?) throws -> Void, onClose: @escaping @MainActor (UUID?) -> Void
    ) {
        self.existing = existing
        self.find = find
        self.save = save
        self.onClose = onClose
    }

    /// The saved password, to fill in. Empty if there's none, if it can't be read, or if the
    /// machine is paired: a key isn't shown.
    public func loadPassword(from secrets: any SecretStore) -> String {
        guard let existing else { return "" }
        do {
            switch try secrets.credential(for: existing.id) {
            case .password(let password): savedPassword = password
            case .deviceKey(let key): savedKey = key
            case nil: break
            }
        } catch {
            problem = "\(error.localizedDescription) It stays as it is unless you enter a new one."
        }
        return savedPassword
    }

    public func submit(address: String, name: String, password: String) {
        guard !isClosed, !isBusy, let parsed = ServerAddress(address) else { return }
        isBusy = true
        problem = nil
        let password = existing != nil && password == savedPassword ? nil : password
        probe = Task {
            let found = await find(parsed)
            guard !Task.isCancelled else { return }
            isBusy = false
            // One that doesn't answer may just be asleep: a change to it is kept.
            guard let url = found?.url ?? (existing == nil ? nil : parsed.candidates.first) else {
                problem = "No voxl found at \(parsed.host). Check that it’s running there and that this Mac can reach it."
                return
            }
            let known = url.scheme == "https" && existing?.url.host() == url.host() ? existing?.certificate : nil
            let typed = name.trimmingCharacters(in: .whitespaces)
            var machine = existing ?? Machine(name: "", url: url)
            machine.name = typed.isEmpty ? ServerAddress(url.absoluteString)?.suggestedName ?? "Machine" : typed
            machine.url = url
            machine.certificate = found == nil ? known : found?.certificate
            if password == nil, let savedKey {
                if let obstacle = obstacle(to: savedKey, at: url, found) {
                    problem = obstacle
                    return
                }
                pending = (machine, nil)
                return confirm()
            }
            pending = (machine, password)
            if let presented = found?.certificate, presented != known {
                question = .certificate(CertificateChange(url: url, trusted: known, presented: presented))
            } else if ServerProbe.isUnprotected(url) {
                question = .unencrypted(host: url.host() ?? "")
            } else {
                confirm()
            }
        }
    }

    /// Why the key can't be used at this address. Trusting another certificate isn't offered
    /// for a key, only pairing again.
    private func obstacle(to key: DeviceKey, at url: URL, _ found: ServerProbe.Found?) -> String? {
        let host = url.host() ?? ""
        if url.scheme != "https" {
            return "“\(host)” isn’t encrypted, so this Mac’s key isn’t sent there. Start voxl with --tls, or enter a password."
        }
        if let found, found.presented != key.certificate {
            return "“\(host)” doesn’t have the certificate this Mac was paired with, so its key isn’t sent there. Pair again, or enter a password."
        }
        return nil
    }

    /// The question's answer is yes.
    public func confirm() {
        guard !isClosed, let pending else { return }
        do {
            try save(pending.machine, pending.password)
            close()
            onClose(pending.machine.id)
        } catch {
            back()
            problem = "\(error.localizedDescription) Nothing was changed."
        }
    }

    /// The question's answer is no.
    public func back() {
        question = nil
        pending = nil
    }

    /// A field changed, so what was submitted no longer counts.
    public func edited() {
        probe?.cancel()
        isBusy = false
    }

    public func cancel() {
        guard !isClosed else { return }
        close()
        onClose(nil)
    }

    /// The sheet is going away: nothing may be saved after this.
    public func close() {
        isClosed = true
        edited()
        back()
    }
}
