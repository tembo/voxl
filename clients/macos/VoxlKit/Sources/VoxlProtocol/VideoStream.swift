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

    public init() {}

    /// Starts over for a new stream. Its frames can't come before this.
    public mutating func begin(_ new: VideoStream) {
        guard new.id > stream?.id ?? 0 else { return }
        stream = new
        pictures.removeAll()
        isPresented = false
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

    /// A picture of this stream went to the screen. True only the first time.
    public mutating func presented(stream id: UInt64) -> Bool {
        guard stream?.id == id, !isPresented else { return false }
        isPresented = true
        return true
    }

    public var needsPresenting: Bool { !isPresented && picture != nil }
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
