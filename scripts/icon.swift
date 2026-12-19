import AppKit
let path = CommandLine.arguments[1]
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let n = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(n) / 1024)
        transform.concat()
        let base = NSBezierPath(roundedRect: NSRect(x: 82, y: 82, width: 860, height: 860), xRadius: 194, yRadius: 194)
        NSGradient(starting: NSColor(srgbRed: 0.07, green: 0.26, blue: 0.28, alpha: 1),
                   ending: NSColor(srgbRed: 0.04, green: 0.07, blue: 0.13, alpha: 1))!.draw(in: base, angle: -55)
        func triangle(_ points: [(CGFloat,CGFloat)], color: NSColor) {
            let p = NSBezierPath()
            for (i,pt) in points.enumerated() {
                let point = NSPoint(x: pt.0, y: pt.1)
                if i == 0 { p.move(to: point) } else { p.line(to: point) }
            }
            p.close()
            p.lineWidth = 24
            p.lineJoinStyle = .round
            color.set()
            p.stroke()
            p.fill()
        }
        triangle([(218,567),(787,774),(417,454)],color: NSColor(srgbRed:0.71, green:1, blue:0.94, alpha:1))
        triangle([(464,410),(798,762),(590,203)],color: NSColor(srgbRed:0.14, green:0.86, blue:0.72, alpha:1))
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let url = URL(fileURLWithPath: path + "/icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to:url)
    }
}
