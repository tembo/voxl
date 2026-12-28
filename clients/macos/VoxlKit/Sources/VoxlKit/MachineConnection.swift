import Foundation
import Network
import Security
import Synchronization
import VoxlProtocol

public enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    /// It was connected and dropped, or the server restarted; trying again.
    case reconnecting
    /// Nothing answers: asleep, off, or on another network.
    case unreachable
    /// The machine answers, voxl doesn't.
    case notRunning
    case wrongPassword
    /// A self-signed certificate that isn't the one accepted for this machine.
    case unknownCertificate(String)
    /// voxl turned the request away and says why.
    case refused(String)

    /// Trying again won't help until the user changes something.
    public var needsUser: Bool {
        switch self {
        case .wrongPassword, .unknownCertificate, .refused: true
        default: false
        }
    }
}

/// One machine's connection: its WebSocket, its state and its decoder. Reconnects on its
/// own until it's stopped or needs the user.
public actor MachineConnection {
    public enum Event: Sendable {
        case state(ConnectionState)
        case hello(Hello)
        case cursor(CursorImage)
    }

    /// State changes and everything but video, in order.
    public nonisolated let events: AsyncStream<Event>
    private let publish: AsyncStream<Event>.Continuation

    // Network.framework calls back on the actor's own executor, so messages are handled
    // where they arrive, in order.
    private let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let machine: Machine
    private let password: String
    private let decoder = VideoDecoder()
    /// The open socket, for sending from any thread. `NWConnection` keeps sends in order.
    private nonisolated let open = Mutex<NWConnection?>(nil)

    private var socket: NWConnection?
    private var state = ConnectionState.disconnected
    private var running = false
    private var wantsVideo = false
    private var attempt = 0
    private var retry: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?

    /// `onFrame` is called on the decoder's queue with the stripes that changed.
    public init(machine: Machine, password: String, onFrame: @escaping @Sendable ([DecodedStripe]) -> Void) {
        self.machine = machine
        self.password = password
        queue = DispatchSerialQueue(label: "voxl.connection", qos: .userInteractive)
        (events, publish) = AsyncStream.makeStream()
        decoder.onFrame = onFrame
        decoder.onCommand = { [weak self] in self?.send($0) }
    }

    deinit {
        socket?.cancel()
        publish.finish()
    }

    public func start() {
        guard !running else { return }
        running = true
        attempt = 0
        connect()
    }

    public func stop() {
        running = false
        retry?.cancel()
        drop()
        set(.disconnected)
        publish.finish()
    }

    /// Tries again now instead of waiting for the next attempt.
    public func retryNow() {
        guard running, state != .connected, state != .connecting else { return }
        retry?.cancel()
        attempt = 0
        connect()
    }

    /// Only a machine on screen gets video; the server stops capturing for the others.
    public func setVideo(_ on: Bool) {
        guard wantsVideo != on else { return }
        wantsVideo = on
        if on { decoder.reset() }
        send(.video(on))
        if on, state == .unreachable || state == .notRunning || state == .reconnecting { retryNow() }
    }

    /// Sends a command, in the order called. Dropped while there's no connection.
    public nonisolated func send(_ command: Command) {
        guard let socket = open.withLock({ $0 }) else { return }
        let context = NWConnection.ContentContext(
            identifier: "command", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        socket.send(content: Data(command.text.utf8), contentContext: context, completion: .idempotent)
    }

    // MARK: Connecting

    private func connect() {
        drop()
        set(attempt == 0 || state == .disconnected ? .connecting : .reconnecting)

        guard var url = URLComponents(url: machine.url, resolvingAgainstBaseURL: false) else { return set(.unreachable) }
        let tls = url.scheme == "https"
        url.scheme = tls ? "wss" : "ws"
        url.path = "/ws"
        guard let endpoint = url.url else { return set(.unreachable) }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        // Notices a machine that went to sleep without closing the connection.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        let parameters: NWParameters
        if tls {
            let options = NWProtocolTLS.Options()
            let pinned = machine.certificate
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
                done(Trust.evaluate(sec_trust_copy_ref(trust).takeRetainedValue(), pinned: pinned) == .trusted)
            }, queue)
            parameters = NWParameters(tls: options, tcp: tcp)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcp)
        }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 64 << 20
        if !password.isEmpty { ws.setAdditionalHeaders([(name: "Authorization", value: "Bearer \(password)")]) }
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        let socket = NWConnection(to: .url(endpoint), using: parameters)
        self.socket = socket
        socket.stateUpdateHandler = { [weak self, weak socket] new in
            guard let self, let socket else { return }
            self.assumeIsolated { $0.changed(socket, new) }
        }
        socket.start(queue: queue)
        watchdog = Task { [weak self, weak socket] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, let socket else { return }
            await self.timedOut(socket)
        }
    }

    private func changed(_ s: NWConnection, _ new: NWConnection.State) {
        guard s === socket else { return }
        switch new {
        case .ready:
            watchdog?.cancel()
            open.withLock { $0 = s }
            receive(s)
            send(.video(wantsVideo))
        // `.waiting` means Network.framework would try again when the network changes. This
        // actor retries on its own schedule, and says what's wrong meanwhile.
        case .waiting, .failed:
            lost()
        default:
            break
        }
    }

    private func timedOut(_ s: NWConnection) {
        if s === socket, state != .connected { lost() }
    }

    private func receive(_ s: NWConnection) {
        s.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            self.assumeIsolated { me in
                guard s === me.socket else { return }
                let ws = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                guard error == nil, let ws, ws.opcode != .close else { return me.lost() }
                if let data {
                    let message = ws.opcode == .text
                        ? ServerMessage.parse(text: String(decoding: data, as: UTF8.self))
                        : ServerMessage.parse(binary: data)
                    if let message { me.handle(message) }
                }
                if s === me.socket { me.receive(s) }
            }
        }
    }

    private func handle(_ message: ServerMessage) {
        switch message {
        case .hello(let hello):
            attempt = 0
            decoder.reset()
            publish.yield(.hello(hello))
            set(.connected)
        case .ping(let stamp):
            send(.pong(stamp))
        case .video(let packet):
            if wantsVideo { decoder.decode(packet) }
        case .cursor(let image):
            publish.yield(.cursor(image))
        case .close:
            lost()
        case .clipboard, .clipboardImage, .audio:
            break  // Not in this version yet.
        }
    }

    // MARK: Losing it

    private func drop() {
        watchdog?.cancel()
        open.withLock { $0 = nil }
        socket?.stateUpdateHandler = nil
        socket?.cancel()
        socket = nil
    }

    private func lost() {
        let wasConnected = state == .connected
        drop()
        guard running else { return }
        if wasConnected { set(.reconnecting) }
        attempt += 1
        let n = attempt
        retry?.cancel()
        retry = Task { [weak self, machine, password] in
            let why = await ServerProbe.diagnose(machine.url, password: password, certificate: machine.certificate)
            guard !Task.isCancelled else { return }
            await self?.diagnosed(why, attempt: n)
        }
    }

    private func diagnosed(_ why: ServerProbe.Diagnosis, attempt n: Int) {
        guard running, socket == nil, n == attempt else { return }
        switch why {
        case .fine: break
        case .wrongPassword: return set(.wrongPassword)
        case .refused(let reason): return set(.refused(reason))
        case .unknownCertificate(let fingerprint): return set(.unknownCertificate(fingerprint))
        case .notRunning: set(.notRunning)
        case .unreachable: set(.unreachable)
        }
        // A machine in the background is checked less often. A Mac isn't at all until it's
        // selected: connecting to one turns its display on (server.rs `handle_socket`).
        if !wantsVideo && machine.os == "macos" && why != .fine { return }
        let delay = min(0.25 * pow(2, Double(n - 1)), wantsVideo ? 5 : 30)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.reconnect()
        }
    }

    private func reconnect() {
        guard running, socket == nil else { return }
        // Keep showing what's wrong while checking whether it still is.
        let shown = state
        connect()
        if shown == .unreachable || shown == .notRunning { set(shown) }
    }

    private func set(_ new: ConnectionState) {
        guard state != new else { return }
        state = new
        publish.yield(.state(new))
    }
}
