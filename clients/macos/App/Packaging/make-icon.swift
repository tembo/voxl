// Draws the app icon at every size: `swift make-icon.swift <AppIcon.iconset>`.
import AppKit

let folder = CommandLine.arguments[1]
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func gray(_ level: Int, _ alpha: CGFloat = 1) -> CGColor {
    let w = CGFloat(level) / 255
    return CGColor(colorSpace: sRGB, components: [w, w, w, alpha])!
}

/// A rectangle with the continuous corners macOS uses, `top` and `bottom` being the radii.
func smooth(_ r: CGRect, top: CGFloat, bottom: CGFloat) -> CGPath {
    // One corner, as distances from it along each side in radii: a start, then three curves.
    let corner: [(CGFloat, CGFloat)] = [
        (1.528665, 0), (1.088493, 0), (0.868407, 0), (0.631494, 0.074911), (0.372824, 0.169060),
        (0.169060, 0.372824), (0.074911, 0.631494), (0, 0.868407), (0, 1.088493), (0, 1.528665),
    ]
    let path = CGMutablePath()
    func add(_ p: [CGPoint]) {
        if path.isEmpty { path.move(to: p[0]) } else { path.addLine(to: p[0]) }
        for i in [1, 4, 7] { path.addCurve(to: p[i + 2], control1: p[i], control2: p[i + 1]) }
    }
    add(corner.map { CGPoint(x: r.maxX - $0.0 * top, y: r.minY + $0.1 * top) })
    add(corner.map { CGPoint(x: r.maxX - $0.1 * bottom, y: r.maxY - $0.0 * bottom) })
    add(corner.map { CGPoint(x: r.minX + $0.0 * bottom, y: r.maxY - $0.1 * bottom) })
    add(corner.map { CGPoint(x: r.minX + $0.1 * top, y: r.minY + $0.0 * top) })
    path.closeSubpath()
    return path
}

func round(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ c: CGContext, _ path: CGPath, _ stops: [(CGFloat, CGColor)]) {
    let box = path.boundingBoxOfPath
    c.saveGState()
    c.addPath(path)
    c.clip()
    c.drawLinearGradient(
        CGGradient(colorsSpace: sRGB, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!,
        start: CGPoint(x: 0, y: box.minY), end: CGPoint(x: 0, y: box.maxY), options: [])
    c.restoreGState()
}

func fill(_ c: CGContext, _ path: CGPath, _ color: CGColor) {
    c.setFillColor(color)
    c.addPath(path)
    c.fillPath()
}

let tile = [(CGFloat(0), gray(0x22)), (1, gray(0x06))]
let lit = [(CGFloat(0), gray(0xff)), (0.35, gray(0xf2)), (0.7, gray(0xd1)), (1, gray(0xa3))]

/// A hairline of light just inside the tile's edge, brightest at the top.
func drawRim(_ c: CGContext, _ tile: CGRect, radius: CGFloat) {
    let edge = smooth(tile.insetBy(dx: 1.5, dy: 1.5), top: radius - 1.5, bottom: radius - 1.5)
    fill(
        c, edge.copy(strokingWithWidth: 3, lineCap: .butt, lineJoin: .miter, miterLimit: 10),
        [(0, gray(0xff, 0.36)), (0.22, gray(0xff, 0.12)), (1, gray(0xff, 0.05))])
}

// The machine on screen, lit, with two more waiting behind it. Drawn on a 1024 grid with y down.
func drawLarge(_ c: CGContext) {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    fill(c, smooth(body, top: 215, bottom: 215), tile)
    drawRim(c, body, radius: 215)
    // Only the top 58 of each screen behind shows. Its cut corners are rounded by shrinking
    // the shape by 14 and stroking it back out.
    for (x, y, radius, level) in [(242, 320, 76, 0x75), (296, 236, 68, 0x3d)] as [(CGFloat, CGFloat, CGFloat, Int)] {
        let width = 1024 - 2 * x
        let shown = smooth(CGRect(x: x, y: y, width: width, height: 432), top: radius, bottom: 90)
            .intersection(CGPath(rect: CGRect(x: x, y: y, width: width, height: 58), transform: nil))
        let core = shown.subtracting(shown.copy(strokingWithWidth: 28, lineCap: .round, lineJoin: .round, miterLimit: 10))
        fill(c, core.union(core.copy(strokingWithWidth: 28, lineCap: .round, lineJoin: .round, miterLimit: 10)), gray(level))
    }
    fill(c, smooth(CGRect(x: 188, y: 404, width: 648, height: 432), top: 84, bottom: 124), lit)
}

// The small sizes are simpler, with every edge on a whole pixel.
func draw32(_ c: CGContext) {
    c.scaleBy(x: 32, y: 32)
    let body = CGRect(x: 3, y: 3, width: 26, height: 26)
    fill(c, smooth(body, top: 6.8, bottom: 6.8), tile)
    c.saveGState()
    c.scaleBy(x: 1 / 32, y: 1 / 32)
    drawRim(c, CGRect(x: 96, y: 96, width: 832, height: 832), radius: 217.6)
    c.restoreGState()
    fill(c, smooth(CGRect(x: 6, y: 13, width: 20, height: 13), top: 2.4, bottom: 3.6), lit)
    fill(c, round(CGRect(x: 8, y: 10, width: 16, height: 2), 0.9), gray(0x80))
    fill(c, round(CGRect(x: 10, y: 7, width: 12, height: 2), 0.9), gray(0x45))
}

func draw16(_ c: CGContext) {
    c.scaleBy(x: 64, y: 64)
    fill(c, smooth(CGRect(x: 1, y: 1, width: 14, height: 14), top: 3.6, bottom: 3.6), tile)
    fill(c, round(CGRect(x: 3, y: 7, width: 10, height: 6), 1.6), [(0, gray(0xff)), (1, gray(0xc7))])
    fill(c, round(CGRect(x: 4, y: 5, width: 8, height: 1), 0.5), gray(0x94))
    fill(c, round(CGRect(x: 5, y: 3, width: 6, height: 1), 0.5), gray(0x57))
}

try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let pixels = points * scale
    let c = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(pixels) / 1024
    c.concatenate(CGAffineTransform(a: k, b: 0, c: 0, d: -k, tx: 0, ty: CGFloat(pixels)))
    switch pixels {
    case 16: draw16(c)
    case 32: draw32(c)
    default: drawLarge(c)
    }
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
}
