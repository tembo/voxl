import Foundation
import Observation
import SystemConfiguration
import VoxlProtocol

/// Pairing with one machine, from the Pair button to Done. Until Done the key and the
/// certificate are only here, in memory.
@MainActor @Observable
public final class Pairing {
    public enum Step: Equatable, Sendable {
        case contacting
        /// To be typed on the other machine.
        case code(String)
        /// The machine is storing this Mac's key, which can take a while.
        case confirming
        /// The machine answered as if it's paired. Anything on the network can do that, so only
        /// the user, who sees the other machine, can say whether it is.
        case askUser
        case failed(PairingFailure)
        /// Cancelled when the machine may already list this Mac.
        case cancelled
    }

    /// Where to pair, and the saved machine to update, if there is one.
    public struct Target: Sendable {
        let address: ServerAddress
        let name: String
        let existing: UUID?

        public init(address: ServerAddress, name: String, existing: UUID? = nil) {
            self.address = address
            self.name = PeerName.clean(name) ?? address.suggestedName
            self.existing = existing
        }
    }

    /// What Done hands over to be saved.
    public struct Result: Sendable {
        public let target: Target
        public let url: URL
        public let key: DeviceKey
    }

    public private(set) var step = Step.contacting
    /// Why Done didn't work.
    public private(set) var problem: String?
    /// The other machine may list this Mac, though it isn't paired here.
    public private(set) var mayBeListed = false
    public var machine: String { target.name }
    /// What the other machine calls this Mac.
    public let device: String

    private let target: Target
    private let locate: @Sendable (ServerAddress) async throws -> URL
    private let client: @Sendable (URL, String) -> PairingClient
    private let save: @MainActor (Result) throws -> UUID
    /// Called once, with the machine that was saved, or nil if none was.
    private let onClose: @MainActor (UUID?) -> Void

    private var attempt: Task<Void, Never>?
    private var result: Result?
    private var isClosed = false

    public convenience init(
        _ target: Target, save: @escaping @MainActor (Result) throws -> UUID, onClose: @escaping @MainActor (UUID?) -> Void
    ) {
        self.init(
            target, device: Self.deviceName, locate: Self.locate, client: { PairingClient(machine: $0, name: $1) },
            save: save, onClose: onClose)
    }

    init(
        _ target: Target, device: String, locate: @escaping @Sendable (ServerAddress) async throws -> URL,
        client: @escaping @Sendable (URL, String) -> PairingClient,
        save: @escaping @MainActor (Result) throws -> UUID, onClose: @escaping @MainActor (UUID?) -> Void
    ) {
        self.target = target
        self.device = device
        self.locate = locate
        self.client = client
        self.save = save
        self.onClose = onClose
    }

    /// Contacts the machine. After a failure, starts over with a new nonce and code.
    public func start() {
        guard !isClosed else { return }
        forget()
        mayBeListed = false
        step = .contacting
        attempt = Task {
            do {
                let url = try await locate(target.address)
                try Task.checkCancellation()
                let client = client(url, device)
                let attempt = try await client.begin()
                try Task.checkCancellation()
                step = .code(attempt.code)
                let key = try await client.waitForKey(attempt)
                try Task.checkCancellation()
                mayBeListed = true
                step = .confirming
                try await client.confirm(key, attempt)
                try Task.checkCancellation()
                result = Result(target: target, url: url, key: key)
                step = .askUser
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? PairingFailure ?? .unexpected
                // The others say for certain that no key was stored.
                if ![.unknownOutcome, .certificateChanged, .machineFailed].contains(failure) { mayBeListed = false }
                step = .failed(failure)
            }
        }
    }

    /// The user says that the other machine says "Paired." Only now is anything saved or trusted.
    public func done() {
        guard !isClosed, step == .askUser, let result else { return }
        do {
            let id = try save(result)
            close()
            onClose(id)
        } catch {
            problem = "\(error.localizedDescription) Nothing was changed."
        }
    }

    /// Forgets the key and the certificate. If the machine may have stored the key, says so
    /// first, and closes the next time.
    public func cancel() {
        guard !isClosed else { return }
        let isNews = switch step { case .failed, .cancelled: false; default: mayBeListed }
        forget()
        if isNews { return step = .cancelled }
        close()
        onClose(nil)
    }

    /// The sheet is going away: nothing may be saved after this.
    public func close() {
        isClosed = true
        forget()
    }

    private func forget() {
        attempt?.cancel()
        attempt = nil
        result = nil
        problem = nil
    }

    /// This Mac's name, as in System Settings.
    static var deviceName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?).flatMap(PeerName.clean) ?? "Mac"
    }

    /// Finds voxl at an address, by its IP address and encrypted. Sends nothing but a question
    /// whether it's there.
    static func locate(_ address: ServerAddress) async throws -> URL {
        guard let ip = await Task.detached(operation: { resolve(address.host) }).value,
              let url = await ServerProbe.find(address.at(ip: ip))?.url
        else { throw PairingFailure.notFound }
        guard url.scheme == "https" else { throw PairingFailure.unencrypted }
        return url
    }

    /// An IP address for a name, IPv4 if there's one. Blocks.
    nonisolated static func resolve(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }
        var fallback: String?
        for info in sequence(first: list, next: { $0?.pointee.ai_next }).compactMap({ $0?.pointee }) {
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(info.ai_addr, info.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if info.ai_family == AF_INET { return ip }
            // A link-local address only means something together with an interface.
            if fallback == nil, !ip.contains("%") { fallback = ip }
        }
        return fallback
    }
}
