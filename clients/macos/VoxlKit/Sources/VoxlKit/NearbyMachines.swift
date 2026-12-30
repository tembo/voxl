import dnssd
import Foundation
import Network
import Observation
import VoxlProtocol

/// A machine announcing itself with `voxl --advertise` or `voxl pair`. Anyone on the network can announce
/// anything, so this only fills in an address: the password and certificate steps, or
/// pairing, still apply.
public struct NearbyMachine: Identifiable, Hashable, Sendable {
    /// What it's announced as.
    public let id: String
    /// The same, fit to show.
    public let name: String
    /// IP address and port. voxl turns away requests for its `.local` name (src/access.rs).
    public let address: ServerAddress

    init(service: String, address: ServerAddress) {
        id = service
        name = PeerName.clean(service) ?? address.host
        self.address = address
    }
}

/// Finds machines announcing voxl on the local network over Bonjour.
@MainActor @Observable
public final class NearbyMachines {
    public private(set) var machines: [NearbyMachine] = []

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var lookup: Task<Void, Never>?

    private nonisolated static let type = "_voxl._tcp"

    public init() {}

    /// Looks for as long as the app runs. The first time, macOS asks the user for permission.
    public func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: Self.type, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.resolve(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard case .failed = state else { return }
            MainActor.assumeIsolated { self?.restart() }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func restart() {
        browser?.cancel()
        browser = nil
        Task {
            try? await Task.sleep(for: .seconds(5))
            start()
        }
    }

    private func resolve(_ results: Set<NWBrowser.Result>) {
        var services: [String: String] = [:]
        for case .service(let name, _, let domain, _) in results.map(\.endpoint) { services[name] = domain }
        lookup?.cancel()
        machines.removeAll { services[$0.id] == nil }
        lookup = Task {
            await withTaskGroup(of: (String, ServerAddress?).self) { group in
                for (name, domain) in services {
                    group.addTask { (name, await ServiceLookup.address(name: name, type: Self.type, domain: domain)) }
                }
                for await (name, address) in group {
                    guard !Task.isCancelled else { return }
                    machines.removeAll { $0.id == name }
                    if let address { machines.append(NearbyMachine(service: name, address: address)) }
                    machines.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
            }
        }
    }
}

/// Asks Bonjour for the IP address and port of a service. Network.framework only gives
/// those after connecting to it. Everything here runs on `queue`.
private final class ServiceLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "voxl.lookup")
    private var query: DNSServiceRef?
    private var port: UInt16 = 0
    /// Used if no IPv4 address turns up.
    private var fallback: ServerAddress?
    private var answer: CheckedContinuation<ServerAddress?, Never>?

    static func address(name: String, type: String, domain: String) async -> ServerAddress? {
        let lookup = ServiceLookup()
        return await withCheckedContinuation { answer in
            lookup.queue.async { lookup.start(name, type, domain, answer) }
        }
    }

    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    private static func from(_ context: UnsafeMutableRawPointer?) -> ServiceLookup? {
        context.map { Unmanaged<ServiceLookup>.fromOpaque($0).takeUnretainedValue() }
    }

    private func start(_ name: String, _ type: String, _ domain: String, _ answer: CheckedContinuation<ServerAddress?, Never>) {
        self.answer = answer
        // Also keeps this object alive for as long as a callback may use it.
        queue.asyncAfter(deadline: .now() + 5) { self.finish(self.fallback) }
        run { DNSServiceResolve(&$0, 0, 0, name, type, domain, { _, _, _, error, _, host, port, _, _, context in
            guard let me = ServiceLookup.from(context) else { return }
            guard error == kDNSServiceErr_NoError, let host else { return me.finish(nil) }
            me.port = UInt16(bigEndian: port)
            me.findAddress(of: String(cString: host))
        }, context) }
    }

    private func findAddress(of host: String) {
        let both = DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
        run { DNSServiceGetAddrInfo(&$0, 0, 0, both, host, { _, _, _, error, _, address, _, context in
            guard error == kDNSServiceErr_NoError, let address else { return }
            ServiceLookup.from(context)?.found(address)
        }, context) }
    }

    private func found(_ address: UnsafePointer<sockaddr>) {
        let isIPv4 = address.pointee.sa_family == sa_family_t(AF_INET)
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let size = socklen_t(address.pointee.sa_len)
        guard getnameinfo(address, size, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return }
        let ip = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        if isIPv4 { return finish(ServerAddress("\(ip):\(port)")) }
        // A link-local address only means something together with an interface.
        guard fallback == nil, !ip.contains("%") else { return }
        fallback = ServerAddress("[\(ip)]:\(port)")
        queue.asyncAfter(deadline: .now() + 0.5) { self.finish(self.fallback) }
    }

    /// Replaces the running query with the one `begin` makes.
    private func run(_ begin: (inout DNSServiceRef?) -> DNSServiceErrorType) {
        stop()
        guard begin(&query) == kDNSServiceErr_NoError, let query else { return finish(nil) }
        DNSServiceSetDispatchQueue(query, queue)
    }

    private func stop() {
        if let query { DNSServiceRefDeallocate(query) }
        query = nil
    }

    private func finish(_ address: ServerAddress?) {
        guard let answer else { return }
        self.answer = nil
        stop()
        answer.resume(returning: address)
    }
}
