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
    /// The Keychain didn't give the password, and says why. Nothing was sent.
    case passwordUnavailable(String)
    /// voxl turned the request away and says why.
    case refused(String)

    /// Trying again won't help until the user changes something.
    public var needsUser: Bool {
        switch self {
        case .wrongPassword, .unknownCertificate, .passwordUnavailable, .refused: true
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
        /// Video starts over; pictures of earlier streams are out of date.
        case stream(UInt64)
        case cursor(CursorImage)
        case clipboard(ClipboardItem)
        /// This client has the machine's microphone, or lost it to another one.
        case microphone(Bool)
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
    private let timeout: Duration
    private let onStream: @Sendable (VideoStream) -> Void
    private let onStreamEnd: @Sendable (_ stream: UInt64) -> Void
    private let decoder = VideoDecoder()
    /// The open socket, for sending from any thread. `NWConnection` keeps sends in order.
    private nonisolated let open = Mutex<NWConnection?>(nil)

    private var socket: NWConnection?
    /// What has to come within `timeout`, or the connection is given up.
    private enum Awaited { case hello, picture(stream: UInt64) }

    private var state = ConnectionState.disconnected
    private var running = false
    private var wantsVideo = false
    /// The desktop as this socket last described it.
    private var hello: Hello?
    private var awaited: Awaited?
    private var stream: UInt64?
    private var attempt = 0
    private var retry: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var wantsPreview = false
    /// Set while video is on for the overview alone.
    private var preview: PreviewPacer?
    private var rest: Task<Void, Never>?

    /// `onStream` is called before any frame of that stream, `onStreamEnd` when its video stops
    /// or the connection is gone. `onFrame` is called on the decoder's queue with the stripes
    /// that changed. Call `presented` when they're all on screen.
    public init(
        machine: Machine, password: String, timeout: Duration = .seconds(10),
        onStream: @escaping @Sendable (VideoStream) -> Void,
        onStreamEnd: @escaping @Sendable (_ stream: UInt64) -> Void = { _ in },
        onFrame: @escaping @Sendable (_ stream: UInt64, [DecodedStripe]) -> Void
    ) {
        self.machine = machine
        self.password = password
        self.timeout = timeout
        self.onStream = onStream
        self.onStreamEnd = onStreamEnd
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

    /// Tries again now instead of waiting for the next attempt or for a server that stalls.
    /// A connection that works is left alone.
    public func retryNow() {
        guard running, state != .connected || awaited != nil else { return }
        retry?.cancel()
        attempt = 0
        connect()
    }

    /// Only a machine on screen gets video; the server stops capturing for the others.
    public func setVideo(_ on: Bool) {
        guard wantsVideo != on else { return }
        wantsVideo = on
        endPreview()
        if hello != nil {
            if on { startStream() } else { endStream() }
        }
        send(.video(on))
        startPreview()
        if on, state == .unreachable || state == .notRunning || state == .reconnecting { retryNow() }
    }

    /// A machine in the overview gets a picture now and then, unless it's on screen anyway.
    /// No picture is not a lost connection here: connecting again would turn on the display of
    /// a Mac that sleeps. For the same reason a lost one isn't tried again any sooner.
    public func setPreview(_ on: Bool) {
        guard wantsPreview != on else { return }
        wantsPreview = on
        if on { return startPreview() }
        if preview != nil { send(.video(false)) }
        endPreview()
    }

    private func startPreview() {
        guard wantsPreview, !wantsVideo, hello != nil, preview == nil else { return }
        preview = PreviewPacer()
        startStream()
        send(.video(true))
    }

    /// The stream isn't ended: its last picture may still be on its way to the display.
    private func endPreview() {
        rest?.cancel()
        preview = nil
    }

    private func restPreview() {
        endPreview()
        send(.video(false))
        rest = Task { [weak self] in
            try? await Task.sleep(for: PreviewPacer.rest)
            guard !Task.isCancelled else { return }
            await self?.startPreview()
        }
    }

    /// A picture of this stream is on screen.
    public func presented(stream id: UInt64) {
        guard case .picture(stream: id)? = awaited else { return }
        expect(nil)
        attempt = 0
    }

    /// Sends a command, in the order called. Dropped while there's no connection.
    public nonisolated func send(_ command: Command) {
        send(Data(command.text.utf8), opcode: .text)
    }

    /// Client clipboard image frame, as in web/src/protocol.ts.
    public nonisolated func sendClipboardImage(_ png: Data) {
        send(Data([0x11]) + png, opcode: .binary)
    }

    /// 20 ms of sound: one mono Opus packet.
    public nonisolated func sendMicrophone(_ packet: Data) {
        send(Data([0x12]) + packet, opcode: .binary)
    }

    private nonisolated func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode) {
        guard let socket = open.withLock({ $0 }) else { return }
        let context = NWConnection.ContentContext(
            identifier: "command", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        socket.send(content: data, contentContext: context, completion: .idempotent)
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
        expect(.hello)
    }

    /// Starts the wait for the next sign that the server works, or ends it.
    private func expect(_ what: Awaited?) {
        watchdog?.cancel()
        awaited = what
        guard what != nil else { return }
        watchdog = Task { [weak self, timeout] in
            try? await Task.sleep(for: timeout)
            await self?.timedOut()
        }
    }

    private func changed(_ s: NWConnection, _ new: NWConnection.State) {
        guard s === socket else { return }
        switch new {
        case .ready:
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

    private func timedOut() {
        if !Task.isCancelled, awaited != nil { lost() }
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
            self.hello = hello
            publish.yield(.hello(hello))
            endPreview()
            startStream()
            set(.connected)
            startPreview()
        case .ping(let stamp):
            send(.pong(stamp))
        case .video(let packet):
            if wantsVideo || preview != nil { decoder.decode(packet) }
            if preview?.received(frame: packet.frame, parts: packet.parts) == true { restPreview() }
        case .cursor(let image):
            publish.yield(.cursor(image))
        case .microphone(let on):
            publish.yield(.microphone(on))
        case .close:
            lost()
        case .clipboard(let text):
            publish.yield(.clipboard(.text(text)))
        case .clipboardImage(let png):
            publish.yield(.clipboard(.png(png)))
        case .audio:
            break  // Not in this version yet.
        }
    }

    /// Video starts over from a keyframe. A tab that isn't shown gets none, so there's no
    /// picture to wait for.
    private func startStream() {
        guard let hello else { return }
        let stream = VideoStream(hello)
        self.stream = stream.id
        onStream(stream)
        decoder.reset(stream: stream.id)
        publish.yield(.stream(stream.id))
        if wantsVideo {
            expect(.picture(stream: stream.id))
        } else {
            expect(nil)
            attempt = 0
        }
    }

    private func endStream() {
        expect(nil)
        if let stream { onStreamEnd(stream) }
        stream = nil
    }

    // MARK: Losing it

    private func drop() {
        endPreview()
        endStream()
        hello = nil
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
        guard running, !Task.isCancelled, socket == nil, n == attempt else { return }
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
