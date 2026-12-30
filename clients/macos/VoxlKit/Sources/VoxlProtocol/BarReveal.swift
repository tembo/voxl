/// When the title bar shows over a desktop that fills the screen: once the pointer has
/// rested on the top edge, until it leaves the bar.
public struct BarReveal: Equatable, Sendable {
    /// Long enough to pass over the edge, or click on it, without the bar covering what's there.
    public static let showDelay = 0.4
    /// So that slipping off the bar for a moment doesn't make it flicker.
    public static let hideDelay = 0.25
    private static let edge = 1.0

    public private(set) var isShown = false
    /// Since when the pointer has been where the bar should change.
    private var since: Double?
    /// The edge was clicked, so the pointer is there for the remote until it leaves.
    private var isEdgeInUse = false

    public init() {}

    /// Nothing changes before the pointer moves again.
    public var isSettled: Bool { !isShown && since == nil }

    /// `depth` is how far the pointer is below the top of the window, nil outside it, and
    /// `bar` how far the bar reaches down. A held mouse button or an open menu holds the bar
    /// as it is.
    public mutating func update(depth: Double?, bar: Double, isHeld: Bool, at now: Double) {
        let isAtEdge = depth.map { $0 <= Self.edge } ?? false
        if !isAtEdge { isEdgeInUse = false }
        if isHeld, isAtEdge, !isShown { isEdgeInUse = true }
        let isLeaving = depth.map { $0 > bar } ?? true
        guard !isHeld, isShown ? isLeaving : isAtEdge && !isEdgeInUse else {
            since = nil
            return
        }
        let start = since ?? now
        since = start
        if now - start >= (isShown ? Self.hideDelay : Self.showDelay) {
            isShown.toggle()
            since = nil
        }
    }

    /// Shows the bar at once, for a menu in it.
    public mutating func show() {
        isShown = true
        since = nil
    }

    /// How far a menu bar of this height covers the top of a window. Beside a camera housing
    /// the menu bar has a strip of its own, and the window starts below that.
    public static func menuBarOverlap(windowTop: Double, screenTop: Double, menuBar: Double) -> Double {
        max(0, windowTop - (screenTop - menuBar))
    }
}
