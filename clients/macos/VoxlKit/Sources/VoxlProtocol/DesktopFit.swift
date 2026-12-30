/// Where the remote desktop sits in a view: as large as fits, centred, never distorted.
public struct DesktopFit: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    private let desktopWidth: Int
    private let desktopHeight: Int

    /// nil when either has no size yet.
    public init?(desktopWidth: Int, desktopHeight: Int, viewWidth: Double, viewHeight: Double) {
        guard desktopWidth > 0, desktopHeight > 0, viewWidth > 0, viewHeight > 0 else { return nil }
        let scale = min(viewWidth / Double(desktopWidth), viewHeight / Double(desktopHeight))
        // Whole pixels, so a desktop shown at its own size stays sharp.
        width = (Double(desktopWidth) * scale).rounded()
        height = (Double(desktopHeight) * scale).rounded()
        x = ((viewWidth - width) / 2).rounded(.down)
        y = ((viewHeight - height) / 2).rounded(.down)
        self.desktopWidth = desktopWidth
        self.desktopHeight = desktopHeight
    }

    /// Desktop pixels per view unit.
    public var desktopPerView: Double { Double(desktopWidth) / width }

    /// The desktop pixel under a point in the view (origin top left), held to the desktop's
    /// edges so a drag can leave the picture.
    public func desktopPoint(x px: Double, y py: Double) -> (x: Int, y: Int) {
        let dx = Int(((px - x) * Double(desktopWidth) / width).rounded(.down))
        let dy = Int(((py - y) * Double(desktopHeight) / height).rounded(.down))
        return (min(max(dx, 0), desktopWidth - 1), min(max(dy, 0), desktopHeight - 1))
    }
}
