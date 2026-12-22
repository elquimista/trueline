// Draws TrueLine's app icon and packs it into an .icns file.
// Usage: swift scripts/make-icon.swift Resources/AppIcon.icns
//
// The mark is one circle. Two discs, the people talking, sit just inside it and
// a band along the circle joins them into a handset; a fine line carries the
// same curve the rest of the way round. Everything is drawn from arcs here: no
// SF Symbols, which Apple doesn't license for app icons.
//
// The colors are for finding it in a full Dock: electric lime, which is brighter
// than its neighbors and far from the usual greens, blues, oranges and whites of
// chat and phone apps, with the mark in midnight blue for contrast.
import AppKit
import SwiftUI

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"

// MARK: - Color

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
}

let lime = gradient([rgb(0xEEFF75), rgb(0xD6FF3D), rgb(0xBDF52F)], [0, 0.5, 1])
let midnight = gradient([rgb(0x12355A), rgb(0x0C2443), rgb(0x0B1B38), rgb(0x1A1550)], [0, 0.42, 0.78, 1])
let markShadow = rgb(0x4A5A00, 0.28)

// MARK: - Geometry (1024 pt canvas, origin at the bottom left)

let canvas: CGFloat = 1024
let center = CGPoint(x: canvas / 2, y: canvas / 2)
/// Apple's icon grid: an 824 pt continuous-corner square inside the canvas.
let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: bodyRect).cgPath

func radians(_ degrees: CGFloat) -> CGFloat { degrees * .pi / 180 }

func outline(_ path: CGPath, _ width: CGFloat, cap: CGLineCap = .round) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: cap, lineJoin: .round, miterLimit: 10)
}

func arc(radius: CGFloat, from start: CGFloat, to end: CGFloat) -> CGPath {
    let path = CGMutablePath()
    path.addArc(center: center, radius: radius, startAngle: radians(start), endAngle: radians(end), clockwise: false)
    return path
}

struct Mark {
    var radius: CGFloat      // the circle everything follows
    var disc: CGFloat        // radius of the ear and mouth pieces
    var band: CGFloat        // thickness of the handle
    var span: CGFloat        // degrees between the two discs
    var fillet: CGFloat      // softness where the handle meets a disc
    var line: CGFloat = 0    // thickness of the line that closes the circle; 0 leaves it out
    var gap: CGFloat = 0     // degrees between a disc's center and the line's end

    /// The handset opens to the upper right, so it is centered on 225°.
    private var angles: (CGFloat, CGFloat) { (225 - span / 2, 225 + span / 2) }

    /// One unbroken run of arcs, each starting in the direction the last one ended.
    var handset: CGPath {
        let (start, end) = angles
        let inner = radius - band
        func polar(_ distance: CGFloat, _ degrees: CGFloat) -> CGPoint {
            CGPoint(x: center.x + distance * cos(radians(degrees)), y: center.y + distance * sin(radians(degrees)))
        }
        func heading(_ from: CGPoint, _ to: CGPoint) -> CGFloat { atan2(to.y - from.y, to.x - from.x) }

        // A fillet touches its disc from outside and the handle's inner edge from
        // within; the law of cosines gives how far round from the disc it sits.
        let toDisc = radius - disc, toFillet = inner - fillet, apart = disc + fillet
        let turn = acos((toDisc * toDisc + toFillet * toFillet - apart * apart) / (2 * toDisc * toFillet)) * 180 / .pi
        let ear = polar(toDisc, start), mouth = polar(toDisc, end)
        let earFillet = polar(toFillet, start + turn), mouthFillet = polar(toFillet, end - turn)

        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: radians(start), endAngle: radians(end), clockwise: false)
        path.addArc(center: mouth, radius: disc, startAngle: radians(end), endAngle: heading(mouth, mouthFillet), clockwise: false)
        path.addArc(center: mouthFillet, radius: fillet, startAngle: heading(mouthFillet, mouth), endAngle: radians(end - turn), clockwise: true)
        path.addArc(center: center, radius: inner, startAngle: radians(end - turn), endAngle: radians(start + turn), clockwise: true)
        path.addArc(center: earFillet, radius: fillet, startAngle: radians(start + turn), endAngle: heading(earFillet, ear), clockwise: true)
        path.addArc(center: ear, radius: disc, startAngle: heading(ear, earFillet), endAngle: radians(start), clockwise: false)
        path.closeSubpath()
        return path
    }

    var closingLine: CGPath? {
        guard line > 0 else { return nil }
        return outline(arc(radius: radius - line / 2, from: angles.1 + gap, to: angles.0 - gap + 360), line)
    }

    /// Thin details vanish at small sizes, so the mark gets bolder as it shrinks (128 is the Dock).
    static func forPixels(_ pixels: Int) -> Mark {
        switch pixels {
        case ...32: Mark(radius: 384, disc: 122, band: 112, span: 116, fillet: 60)
        case ...64: Mark(radius: 330, disc: 104, band: 96, span: 118, fillet: 60, line: 56, gap: 32)
        case ...128: Mark(radius: 326, disc: 102, band: 90, span: 120, fillet: 66, line: 50, gap: 30)
        default: Mark(radius: 322, disc: 96, band: 80, span: 122, fillet: 70, line: 40, gap: 27.5)
        }
    }
}

// MARK: - Drawing

func render(pixels: Int) -> CGImage {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / canvas
    context.scaleBy(x: scale, y: scale)
    context.interpolationQuality = .high

    // Shadows are measured in pixels, whatever the scale.
    func filled(_ path: CGPath, _ color: CGColor, shadow: CGColor, drop: CGFloat, blur: CGFloat) {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -drop * scale), blur: blur * scale, color: shadow)
        context.addPath(path)
        context.setFillColor(color)
        context.fillPath()
        context.restoreGState()
    }
    func clipped(to path: CGPath, _ draw: () -> Void) {
        context.saveGState()
        context.addPath(path)
        context.clip()
        draw()
        context.restoreGState()
    }
    func glow(_ color: CGColor, at point: CGPoint, radius: CGFloat) {
        context.drawRadialGradient(gradient([color, color.copy(alpha: color.alpha * 0.35)!, color.copy(alpha: 0)!], [0, 0.45, 1]),
                                   startCenter: point, startRadius: 0, endCenter: point, endRadius: radius, options: [])
    }

    filled(bodyPath, rgb(0xD6FF3D), shadow: rgb(0x000000, 0.32), drop: 10, blur: 26)

    clipped(to: bodyPath) {
        context.drawLinearGradient(lime, start: CGPoint(x: 420, y: 924), end: CGPoint(x: 604, y: 100),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        glow(rgb(0xFFFFFF, 0.50), at: CGPoint(x: 330, y: 940), radius: 620)
        glow(rgb(0x8DEB3A, 0.45), at: CGPoint(x: 860, y: 90), radius: 640)

        var mark = Mark.forPixels(pixels)
        var handset = mark.handset
        var area = CGRect(x: center.x - mark.radius, y: center.y - mark.radius, width: mark.radius * 2, height: mark.radius * 2)
        if mark.line == 0 {
            // Without its line the handset is centered by itself.
            let box = handset.boundingBoxOfPath
            var shift = CGAffineTransform(translationX: center.x - box.midX, y: center.y - box.midY)
            handset = handset.copy(using: &shift)!
            area = handset.boundingBoxOfPath
            mark.gap = 0
        }
        func paint(_ path: CGPath) {
            clipped(to: path) {
                context.drawLinearGradient(midnight, start: CGPoint(x: area.minX + area.width * 0.06, y: area.maxY - area.height * 0.12),
                                           end: CGPoint(x: area.maxX - area.width * 0.08, y: area.minY + area.height * 0.10),
                                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
        if let line = mark.closingLine {
            filled(line, rgb(0x0B1B38), shadow: markShadow, drop: 12, blur: 34)
            paint(line)
        }
        filled(handset, rgb(0x0B1B38), shadow: markShadow, drop: 12, blur: 34)
        paint(handset)
    }

    // Light catching the rim, strongest along the top.
    clipped(to: bodyPath) {
        clipped(to: outline(bodyPath, 5)) {
            context.drawLinearGradient(gradient([rgb(0xFFFFFF, 0.34), rgb(0xFFFFFF, 0.03), rgb(0xFFFFFF, 0.10)], [0, 0.5, 1]),
                                       start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
        }
    }
    return context.makeImage()!
}

func png(_ image: CGImage) -> Data { NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])! }

// MARK: - Output

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("TrueLine-\(getpid()).iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try png(render(pixels: base * scale)).write(to: iconset.appendingPathComponent(name))
    }
}
try png(render(pixels: 1024)).write(to: URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("png"))

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
print(task.terminationStatus == 0 ? "Wrote \(output)" : "iconutil failed")
exit(task.terminationStatus)
