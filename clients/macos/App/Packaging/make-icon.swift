// Draws the app icon at every size: `swift make-icon.swift <AppIcon.iconset>`.
import AppKit

let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let pixels = points * scale
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let k = CGFloat(pixels) / 1024
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x * k, y: y * k, width: w * k, height: h * k), xRadius: r * k, yRadius: r * k)
    }
    func gray(_ w: CGFloat) -> NSColor { NSColor(white: w, alpha: 1) }
    // The app in miniature: a black window, a lifted tab, a lit screen.
    let body = box(100, 100, 824, 824, 186)
    NSGradient(starting: gray(0.02), ending: gray(0.15))!.draw(in: body, angle: 90)
    NSGradient(starting: gray(0.50), ending: gray(0.98))!.draw(in: box(222, 238, 580, 402, 70), angle: 90)
    NSGradient(starting: gray(0.80), ending: gray(0.98))!.draw(in: box(222, 698, 236, 82, 41), angle: 90)
    gray(0.30).setFill()
    box(486, 698, 150, 82, 41).fill()
    NSGraphicsContext.current?.flushGraphics()
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
}
