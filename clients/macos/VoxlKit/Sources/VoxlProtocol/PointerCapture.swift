#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// The steps by which a stream takes over the Mac's pointer.
public enum PointerCapture {
    /// Whether the machine takes relative motion and the stream has the keyboard.
    public static func isAllowed(hello: Hello?, acceptsInput: Bool, isKeyWindow: Bool, isFocused: Bool) -> Bool {
        guard let hello else { return false }
        return acceptsInput && hello.relativePointer && !hello.readOnly && isKeyWindow && isFocused
    }

    public enum Start: Equatable, Sendable {
        /// The pointer is over the picture already.
        case here
        /// To a point in Core Graphics' coordinates, which start at the top left of the first screen.
        case moving(to: CGPoint)
    }

    /// Where capture starts, or nil when none of the picture is on a screen. From elsewhere the
    /// pointer goes to the middle of what shows of the picture on one screen, so that Escape
    /// leaves it there. All arguments are in AppKit's screen coordinates, whose origin is the
    /// bottom left of the first screen, `firstScreenHeight` high.
    public static func start(pointer: CGPoint, picture: CGRect, screens: [CGRect], firstScreenHeight: Double) -> Start? {
        if picture.contains(pointer) { return .here }
        let shown = screens.map { $0.intersection(picture) }.filter { !$0.isEmpty }
        guard let largest = shown.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        return .moving(to: CGPoint(x: largest.midX, y: firstScreenHeight - largest.midY))
    }

    /// Holds the pointer still, then moves it if it has to: a failure of either leaves it as it was.
    public static func begin(_ start: Start, associate: (Bool) -> Bool, warp: (CGPoint) -> Bool) -> Bool {
        guard associate(false) else { return false }
        if case .moving(let point) = start, !warp(point) {
            _ = associate(true)
            return false
        }
        return true
    }

    /// Picks the motion to forward. macOS adds the distance the app moved the pointer to the
    /// next motion event, which the machine must not see.
    public struct Motion: Sendable {
        private var movedAt: TimeInterval?

        /// `movedAt`: when the app moved the pointer, on the clock of the events' timestamps.
        public init(movedAt: TimeInterval? = nil) { self.movedAt = movedAt }

        public mutating func forwards(eventAt time: TimeInterval) -> Bool {
            guard let movedAt else { return true }
            // One from before the move is still to come out of the queue.
            if time > movedAt { self.movedAt = nil }
            return false
        }
    }
}
