// Renders TrueLine's app icon and packs it into an .icns file.
// Usage: swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"

func renderIcon(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = size / 1024

    // Body following the macOS icon grid (824 pt squircle inside a 1024 canvas).
    let body = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let path = NSBezierPath(roundedRect: body, xRadius: 186 * s, yRadius: 186 * s)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 24 * s, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    NSColor(calibratedRed: 0.05, green: 0.55, blue: 0.38, alpha: 1).setFill()
    path.fill()
    ctx.restoreGState()

    ctx.saveGState()
    path.addClip()
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.27, green: 0.88, blue: 0.58, alpha: 1),
        NSColor(calibratedRed: 0.10, green: 0.70, blue: 0.46, alpha: 1),
        NSColor(calibratedRed: 0.02, green: 0.50, blue: 0.36, alpha: 1),
    ], atLocations: [0, 0.55, 1], colorSpace: .deviceRGB)!
    gradient.draw(in: body, angle: -90)

    // Soft top sheen.
    let sheen = NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
    sheen.draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)

    // The "line": a quiet horizon running through the mark.
    let lineY = body.midY - 10 * s
    let line = NSBezierPath(roundedRect: NSRect(x: body.minX + 120 * s, y: lineY - 7 * s, width: body.width - 240 * s, height: 14 * s),
                            xRadius: 7 * s, yRadius: 7 * s)
    NSColor.white.withAlphaComponent(0.22).setFill()
    line.fill()

    // Handset glyph.
    let config = NSImage.SymbolConfiguration(pointSize: 400 * s, weight: .semibold)
    if let symbol = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let tinted = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        let glyph = NSRect(x: body.midX - symbol.size.width / 2, y: body.midY - symbol.size.height / 2 + 6 * s,
                           width: symbol.size.width, height: symbol.size.height)
        ctx.setShadow(offset: CGSize(width: 0, height: -6 * s), blur: 14 * s, color: NSColor.black.withAlphaComponent(0.22).cgColor)
        tinted.draw(in: glyph)
    }
    ctx.restoreGState()

    // Hairline edge.
    NSColor.white.withAlphaComponent(0.18).setStroke()
    let edge = NSBezierPath(roundedRect: body.insetBy(dx: 1.5 * s, dy: 1.5 * s), xRadius: 185 * s, yRadius: 185 * s)
    edge.lineWidth = 3 * s
    edge.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("TrueLine-\(getpid()).iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        let data = renderIcon(size: px).representation(using: .png, properties: [:])!
        try data.write(to: iconset.appendingPathComponent(name))
    }
}
let preview = renderIcon(size: 1024).representation(using: .png, properties: [:])!
try preview.write(to: URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("png"))

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
print(task.terminationStatus == 0 ? "Wrote \(output)" : "iconutil failed")
