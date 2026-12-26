import AppKit
let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let p = CGFloat(pixels)
        let box = NSRect(x: p*0.06, y: p*0.06, width: p*0.88, height: p*0.88)
        NSColor(calibratedRed: 0.055, green: 0.12, blue: 0.17, alpha: 1).setFill()
        NSBezierPath(roundedRect: box, xRadius: p*0.2, yRadius: p*0.2).fill()
        NSColor(calibratedRed: 0.12, green: 0.78, blue: 0.71, alpha: 1).setStroke()
        let line = NSBezierPath()
        line.lineWidth = max(1, p*0.045); line.lineCapStyle = .round; line.lineJoinStyle = .round
        line.move(to: NSPoint(x: p*0.2, y: p*0.48))
        for (x,y) in [(0.34,0.48),(0.42,0.66),(0.52,0.31),(0.61,0.54),(0.68,0.48),(0.8,0.48)] {
            line.line(to: NSPoint(x: p*x, y: p*y))
        }
        line.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/icon_\(size)x\(size)\(suffix).png"))
    }
}
