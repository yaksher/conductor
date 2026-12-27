import AppKit
import Foundation

// Render the native mark at each backing resolution. The rounded-square icon
// uses the standard macOS icon grid with a transparent margin.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let side = size * scale
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: image)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: CGFloat(side)/1024, y: CGFloat(side)/1024)
        let tile = NSBezierPath(roundedRect: NSRect(x: 99, y: 99, width: 826, height: 826), xRadius: 192, yRadius: 192)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
        shadow.shadowOffset = NSSize(width: 0, height: -CGFloat(side) * 0.024)
        shadow.shadowBlurRadius = CGFloat(side) * 0.036
        shadow.set()
        NSColor.black.setFill()
        tile.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(srgbRed: 0.07, green: 0.08, blue: 0.14, alpha: 1),
                   ending: NSColor(srgbRed: 0.19, green: 0.20, blue: 0.29, alpha: 1))!.draw(in: tile, angle: 68)
        tile.lineWidth = 4
        NSColor.white.withAlphaComponent(0.22).setStroke()
        tile.stroke()
        for (i, segment) in [(287.0, 332.0, 595.0), (435, 248, 776), (655, 430, 694)].enumerated() {
            let (x, y0, y1) = segment
            let path = NSBezierPath()
            path.lineCapStyle = .round
            path.lineWidth = side <= 32 ? 118 : 112
            path.move(to: NSPoint(x: x, y: y0))
            path.line(to: NSPoint(x: x + (y1 - y0) * 0.30, y: y1))
            [NSColor(srgbRed: 0.38, green: 0.48, blue: 1, alpha: 1),
             NSColor(srgbRed: 0.61, green: 0.69, blue: 1, alpha: 1), .white][i].setStroke()
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try image.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
