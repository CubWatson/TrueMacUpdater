// Draws the TrueMacUpdater mark: two arrows chasing each other around a checkmark
// ("kept up to date, and verified"), white on a blue tile. Everything is drawn from
// plain shapes, so the artwork is original and scales to any size.
//
// Usage:
//   swift Scripts/make-icon.swift <output.iconset>        the full icon set for the app
//   swift Scripts/make-icon.swift --png <file.png> <px>   one image, for the README
import AppKit

/// Draws the mark into the current graphics context, filling a `size` x `size` canvas.
func drawMark(size: CGFloat, context: CGContext) {
    // macOS icon grid: the tile occupies about 80% of the canvas, with a soft drop shadow.
    let inset = size * 0.1
    let tile = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = tile.width * 0.225
    let shape = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)
    let space = CGColorSpaceCreateDeviceRGB()

    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [r / 255, g / 255, b / 255, a])!
    }

    // Shadow under the tile.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.03,
                      color: color(0, 0, 0, 0.30))
    context.addPath(shape)
    context.setFillColor(color(30, 72, 190))
    context.fillPath()
    context.restoreGState()

    // Tile: a blue gradient, lighter at the top-left, with a soft highlight along the top edge.
    context.saveGState()
    context.addPath(shape)
    context.clip()
    let fill = CGGradient(colorsSpace: space, colors: [color(74, 158, 255), color(26, 60, 176)] as CFArray,
                          locations: [0, 1])!
    context.drawLinearGradient(fill, start: CGPoint(x: tile.minX, y: tile.maxY),
                               end: CGPoint(x: tile.maxX, y: tile.minY), options: [])
    let glow = CGGradient(colorsSpace: space, colors: [color(255, 255, 255, 0.26), color(255, 255, 255, 0)] as CFArray,
                          locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: tile.midX, y: tile.maxY), startRadius: 0,
                               endCenter: CGPoint(x: tile.midX, y: tile.maxY), endRadius: tile.width * 0.8,
                               options: [])
    context.restoreGState()

    // The glyph, in white with a faint shadow to lift it off the tile.
    let center = CGPoint(x: tile.midX, y: tile.midY)
    let ring = tile.width * 0.285
    let stroke = tile.width * 0.082

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -size * 0.008), blur: size * 0.02,
                      color: color(8, 24, 90, 0.35))
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.setStrokeColor(color(255, 255, 255))
    context.setFillColor(color(255, 255, 255))
    context.setLineWidth(stroke)
    context.setLineCap(.round)
    context.setLineJoin(.round)

    func radians(_ degrees: CGFloat) -> CGFloat { degrees * .pi / 180 }

    /// One arrow: an arc travelling clockwise from `start` to `end`, with a head at `end`.
    func arrow(from start: CGFloat, to end: CGFloat) {
        let headLength = stroke * 1.75
        let headHalfWidth = stroke * 1.2
        // Stop the stroke where the head begins so the head's point stays sharp.
        let headSweep = headLength / ring * 180 / .pi
        context.addArc(center: center, radius: ring, startAngle: radians(start),
                       endAngle: radians(end + headSweep * 0.55), clockwise: true)
        context.strokePath()

        let angle = radians(end + headSweep * 0.55)
        let base = CGPoint(x: center.x + ring * cos(angle), y: center.y + ring * sin(angle))
        let outward = CGPoint(x: cos(angle), y: sin(angle))
        let forward = CGPoint(x: sin(angle), y: -cos(angle))     // direction of clockwise travel
        context.move(to: CGPoint(x: base.x + outward.x * headHalfWidth, y: base.y + outward.y * headHalfWidth))
        context.addLine(to: CGPoint(x: base.x + forward.x * headLength, y: base.y + forward.y * headLength))
        context.addLine(to: CGPoint(x: base.x - outward.x * headHalfWidth, y: base.y - outward.y * headHalfWidth))
        context.closePath()
        context.fillPath()
    }
    arrow(from: 158, to: 38)       // over the top, pointing down the right side
    arrow(from: 338, to: 218)      // under the bottom, pointing up the left side

    // The checkmark in the middle.
    let unit = tile.width
    context.setLineWidth(stroke * 0.95)
    context.move(to: CGPoint(x: center.x - unit * 0.100, y: center.y + unit * 0.004))
    context.addLine(to: CGPoint(x: center.x - unit * 0.030, y: center.y - unit * 0.066))
    context.addLine(to: CGPoint(x: center.x + unit * 0.104, y: center.y + unit * 0.078))
    context.strokePath()

    context.endTransparencyLayer()
    context.restoreGState()
}

func render(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    drawMark(size: CGFloat(pixels), context: NSGraphicsContext.current!.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.first == "--png", arguments.count == 3, let pixels = Int(arguments[2]) {
    try render(pixels: pixels).write(to: URL(fileURLWithPath: arguments[1]))
    print("Wrote \(arguments[1])")
} else {
    let output = URL(fileURLWithPath: arguments.first ?? "AppIcon.iconset")
    try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try render(pixels: points * scale).write(to: output.appendingPathComponent(name))
    }
    print("Wrote \(output.path)")
}
