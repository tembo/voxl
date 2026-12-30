import Synchronization

/// One start of a machine's video: after a hello, or when a hidden tab is shown again. What
/// belongs to an earlier one is out of date, whichever connection it came over.
public struct VideoStream: Equatable, Sendable {
    /// Later streams have higher numbers, across all connections.
    public let id: UInt64
    public let width: Int
    public let height: Int
    public let stripes: [Hello.Stripe]

    private static let last = Atomic<UInt64>(0)

    public init(_ hello: Hello) {
        id = Self.last.add(1, ordering: .relaxed).newValue
        width = hello.width
        height = hello.height
        stripes = hello.stripes
    }
}

/// The latest picture of each stripe of the current stream: a frame only has the ones that
/// changed.
public struct StreamCanvas<Picture> {
    public private(set) var stream: VideoStream?
    private var pictures: [Int: Picture] = [:]
    private var isPresented = false
    private var isEnded = false
    private var isRetryPending = false

    /// What to do after a draw.
    public enum AfterDrawing: Equatable, Sendable {
        case nothing
        /// The stream's first whole picture went to the display.
        case presented
        /// The first picture isn't whole yet, and on a still screen no frame would come to
        /// draw it with. Ask `retry` after this many seconds.
        case retry(after: Double)
    }

    public init() {}

    /// Starts over for a new stream. Its frames can't come before this.
    public mutating func begin(_ new: VideoStream) {
        guard new.id > stream?.id ?? 0 else { return }
        stream = new
        pictures.removeAll()
        isPresented = false
        isEnded = false
        isRetryPending = false
    }

    /// Takes a decoded stripe. False if it's from another stream or not in this one's layout.
    @discardableResult
    public mutating func add(_ picture: Picture, stripe: Int, stream id: UInt64) -> Bool {
        guard let stream, stream.id == id, stream.stripes.indices.contains(stripe) else { return false }
        pictures[stripe] = picture
        return true
    }

    /// Every stripe from the top down, once there's a picture of each.
    public var picture: [Picture]? {
        guard let stream, pictures.count == stream.stripes.count else { return nil }
        return stream.stripes.indices.compactMap { pictures[$0] }
    }

    /// A draw of this stream is over: how many stripes it had, and whether the GPU finished
    /// it. Only matters until the first whole picture.
    public mutating func drew(stream id: UInt64, stripes: Int, completed: Bool) -> AfterDrawing {
        guard let stream, stream.id == id, !isPresented, !isEnded else { return .nothing }
        if completed, stripes == stream.stripes.count {
            isPresented = true
            return .presented
        }
        guard picture != nil, !isRetryPending else { return .nothing }
        isRetryPending = true
        return .retry(after: 0.1)
    }

    /// The time for a retry has come. False if there's no use for it any more.
    public mutating func retry(stream id: UInt64) -> Bool {
        guard stream?.id == id else { return false }
        isRetryPending = false
        return !isPresented && !isEnded
    }

    /// Video stopped or the connection is gone, so nobody waits for the first picture.
    public mutating func end(stream id: UInt64) {
        if stream?.id == id { isEnded = true }
    }
}

/// Whether what's on screen is the machine as it is now. The stream's start and its first
/// picture are reported from different threads, so they can come in either order.
public struct StreamReadiness: Equatable, Sendable {
    private var current: UInt64?
    private var latestPresented: UInt64 = 0
    /// There's a picture from this connection. It may be from before the tab was hidden.
    public private(set) var hasPicture = false

    public init() {}

    /// Clicks and keys land where the user sees them.
    public var takesInput: Bool { current != nil && current == latestPresented }

    public mutating func began(_ id: UInt64) {
        current = id
        if takesInput { hasPicture = true }
    }

    public mutating func presented(_ id: UInt64) {
        latestPresented = max(latestPresented, id)
        if takesInput { hasPicture = true }
    }

    /// Video stopped or is starting again; the last picture stays up meanwhile.
    public mutating func paused() { current = nil }

    public mutating func disconnected() {
        current = nil
        hasPicture = false
    }
}
