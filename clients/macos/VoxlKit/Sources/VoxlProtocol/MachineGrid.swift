import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where the overview's tiles go: rows of pictures of one height, each in its desktop's own
/// shape, as large as the space allows. The origin is at the top left.
public struct MachineGrid: Equatable, Sendable {
    public enum Direction: Sendable { case left, right, up, down }

    public static let sideMargin: CGFloat = 24
    public static let gap: CGFloat = 20
    /// Smaller pictures say nothing. With more machines than fit like this, the grid scrolls.
    public static let minHeight: CGFloat = 72
    /// A few machines leave black around them instead of filling the window.
    static let maxShare: CGFloat = 0.62

    /// The pictures, in order. The caption goes below each.
    public let pictures: [CGRect]
    /// The machines in each row.
    public let rows: [Range<Int>]
    /// More than the space when it has to scroll.
    public let height: CGFloat

    /// `aspects` are the desktops' widths over their heights.
    public init(aspects: [CGFloat], in space: CGSize, caption: CGFloat) {
        let aspects = aspects.map { min(max($0.isFinite ? $0 : 1.6, 0.25), 4) }
        let width = max(space.width - 2 * Self.sideMargin, 1)
        func total(_ rows: Int, _ height: CGFloat) -> CGFloat {
            CGFloat(rows) * (height + caption) + CGFloat(rows + 1) * Self.gap
        }
        // The tallest pictures whose rows still fit.
        var low = Self.minHeight, high = max(space.height * Self.maxShare, Self.minHeight)
        if !aspects.isEmpty, high > low {
            for _ in 0..<24 {
                let height = (low + high) / 2
                let rows = Self.split(aspects, height: height, width: width)
                let fits = total(rows.count, height) <= space.height
                    && rows.allSatisfy { Self.width(aspects[$0], height) <= width }
                if fits { low = height } else { high = height }
            }
        }
        let picture = low.rounded(.down)
        // As many rows as that takes, but evenly filled.
        let count = Self.split(aspects, height: picture, width: width).count
        var narrow: CGFloat = 0, wide = width
        for _ in 0..<24 {
            let middle = (narrow + wide) / 2
            if Self.split(aspects, height: picture, width: middle).count <= count { wide = middle } else { narrow = middle }
        }
        rows = Self.split(aspects, height: picture, width: wide)

        let used = total(rows.count, picture)
        height = max(used, space.height)
        var pictures: [CGRect] = []
        var y = ((height - used) / 2).rounded() + Self.gap
        for row in rows {
            var x = ((space.width - Self.width(aspects[row], picture)) / 2).rounded()
            for aspect in aspects[row] {
                let size = CGSize(width: (picture * aspect).rounded(), height: picture)
                pictures.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
                x += size.width + Self.gap
            }
            y += picture + caption + Self.gap
        }
        self.pictures = pictures
    }

    /// The machine an arrow key goes to: the next one in order, or the nearest in the row
    /// above or below. Stays at the ends.
    public func move(from index: Int, _ direction: Direction) -> Int {
        guard let row = rows.firstIndex(where: { $0.contains(index) }) else { return pictures.isEmpty ? index : 0 }
        switch direction {
        case .left: return max(index - 1, 0)
        case .right: return min(index + 1, pictures.count - 1)
        case .up, .down:
            let next = direction == .up ? row - 1 : row + 1
            guard rows.indices.contains(next) else { return index }
            let x = pictures[index].midX
            return rows[next].min { abs(pictures[$0].midX - x) < abs(pictures[$1].midX - x) } ?? index
        }
    }

    private static func width(_ aspects: ArraySlice<CGFloat>, _ height: CGFloat) -> CGFloat {
        aspects.reduce(0) { $0 + ($1 * height).rounded() } + CGFloat(max(aspects.count - 1, 0)) * gap
    }

    /// Fills rows in order, each up to `width`. One that's wider by itself has its own row.
    private static func split(_ aspects: [CGFloat], height: CGFloat, width: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        var start = 0
        for end in aspects.indices where end > start && Self.width(aspects[start...end], height) > width {
            rows.append(start..<end)
            start = end
        }
        if start < aspects.count { rows.append(start..<aspects.count) }
        return rows
    }
}
