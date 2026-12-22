// Draws TrueLine's app icon and packs it into an .icns file.
// Usage: swift -O scripts/make-icon.swift [--dev] Resources/AppIcon.icns
//
// The icon is the face of a rotary telephone: an ivory finger plate with ten holes,
// in a steel rim, on a red body. It is a small 3D scene. Each part is a function that
// gives the distance to its surface, so a ray can step safely toward it, and the
// result is lit like an object in a photo studio: a big soft light above, a strip of
// light at the side, and color bouncing up from the body.
//
// The menu bar icon is the same dial in one color, in Sources/TrueLine/App/MenuBarIcon.swift.
// Dev builds (--dev) are graphite and amber and say DEV, so they can't be mistaken
// for the real app.
import AppKit
import simd
import SwiftUI

let isDev = CommandLine.arguments.contains("--dev")
let output = CommandLine.arguments.dropFirst().first { $0 != "--dev" } ?? "AppIcon.icns"

// MARK: - Color

typealias Vector = SIMD3<Float>

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// Light adds up in linear color, so the scene uses that and converts at the end.
func linear(_ hex: UInt32) -> Vector {
    func channel(_ shift: UInt32) -> Float {
        let value = Float((hex >> shift) & 255) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return Vector(channel(16), channel(8), channel(0))
}

func encoded(_ value: Float) -> Float {
    let value = clamp(value)
    return value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
}

struct Palette {
    var bodyTop: Vector, bodyBottom: Vector     // the tile, and the telephone's body
    var bounce: Vector                          // the color it throws back onto the dial
    var plate: Vector, well: Vector, hub: Vector
    var rim = Vector(0.93, 0.92, 0.91)
}

let palette = isDev
    ? Palette(bodyTop: linear(0x4A4A54), bodyBottom: linear(0x17171C), bounce: linear(0x2A2A32),
              plate: linear(0xF7EFE0), well: linear(0x1B1B20), hub: linear(0xFFA51F))
    : Palette(bodyTop: linear(0xFF5A3C), bodyBottom: linear(0xC0141A), bounce: linear(0xD0281F),
              plate: linear(0xF7EFE0), well: linear(0xA81218), hub: linear(0xE8322A))

// MARK: - Math

func clamp(_ value: Float) -> Float { min(max(value, 0), 1) }
func mix(_ a: Float, _ b: Float, _ amount: Float) -> Float { a + (b - a) * amount }
func mix(_ a: Vector, _ b: Vector, _ amount: Float) -> Vector { a + (b - a) * amount }

func smoothstep(_ from: Float, _ to: Float, _ value: Float) -> Float {
    let t = clamp((value - from) / (to - from))
    return t * t * (3 - 2 * t)
}

/// The larger of two distances with a soft corner between them: cuts one shape out of
/// another and leaves a rounded edge.
func softMax(_ a: Float, _ b: Float, _ softness: Float) -> Float {
    let overlap = max(softness - abs(a - b), 0) / softness
    return max(a, b) + overlap * overlap * softness / 4
}

/// Distance to a disc lying flat, with rounded edges.
func disc(_ point: Vector, height: Float, radius: Float, thickness: Float, edge: Float) -> Float {
    let across = simd_length(SIMD2(point.x, point.y)) - radius + edge
    let up = abs(point.z - height) - thickness + edge
    return min(max(across, up), 0) + simd_length(SIMD2(max(across, 0), max(up, 0))) - edge
}

/// Distance to a round-ended rod.
func rod(_ point: Vector, _ a: Vector, _ b: Vector, radius: Float) -> Float {
    let along = clamp(simd_dot(point - a, b - a) / simd_length_squared(b - a))
    return simd_length(point - a - (b - a) * along) - radius
}

// MARK: - The dial

/// Units are half the tile's width; the tile's surface is z = 0 and z points at the viewer.
struct Dial {
    var scale: Float = 1            // how big the dial is on the tile
    var lift: Float = 0             // how far above the tile's middle it sits
    var hole: Float = 0.108         // radius of a finger hole
    var ring: Float = 0.485         // radius of the circle the holes are on
    var hub: Float = 0.235
    var hasRim = true
    let holes: [SIMD2<Float>]

    enum Part { case well, plate, hub, rim, stop }

    static let top: Float = 0.30    // nothing is higher than this

    init(holes count: Int = 10, step: Float = 30) {
        // The gap in the ring, where the finger stop is, faces the lower right.
        let first = -52 + (360 - Float(count - 1) * step) / 2
        holes = (0..<count).map { index in
            let angle = (first + Float(index) * step) * .pi / 180
            return SIMD2(cos(angle), sin(angle))
        }
    }

    func distance(_ point: Vector) -> (Float, Part) {
        let flat = SIMD2(point.x, point.y)
        var nearest = (disc(point, height: 0.02, radius: 0.735, thickness: 0.035, edge: 0.02), Part.well)
        func add(_ distance: Float, _ part: Part) { if distance < nearest.0 { nearest = (distance, part) } }

        let toHole = holes.reduce(Float(9)) { min($0, simd_length(flat - $1 * ring)) }
        add(softMax(disc(point, height: 0.135, radius: 0.69, thickness: 0.045, edge: 0.04), hole - toHole, 0.035), .plate)

        // A shallow dome, cut from a large ball.
        let dome = simd_length(point - Vector(0, 0, -0.78)) - 1
        add(softMax(disc(point, height: 0.185, radius: hub, thickness: 0.05, edge: 0.03), dome, 0.02), .hub)

        guard hasRim else { return nearest }
        let ringShape = max(disc(point, height: 0.05, radius: 0.782, thickness: 0.065, edge: 0.045), 0.722 - simd_length(flat)) - 0.006
        add(ringShape, .rim)
        let angle = Float(-52) * .pi / 180, out = Vector(cos(angle), sin(angle), 0)
        let foot = out * 0.80 + Vector(0, 0, 0.20)
        add(min(rod(point, foot, out * 0.545 + Vector(0, 0, 0.205), radius: 0.032),
                rod(point, out * 0.80, foot, radius: 0.040)), .stop)
        return nearest
    }

    /// Fine details vanish at small sizes, so the dial gets bigger and simpler as it shrinks.
    static func forPixels(_ pixels: Int) -> Dial {
        switch pixels {
        case ...32:
            var dial = Dial(holes: 8, step: 36)
            (dial.scale, dial.hole, dial.ring, dial.hub, dial.hasRim) = (1.26, 0.118, 0.475, 0.20, false)
            return dial
        case ...64:
            var dial = Dial()
            (dial.scale, dial.hole) = (1.08, 0.113)
            return dial
        default:
            return Dial()
        }
    }
}

// MARK: - Light

let lightDirection = simd_normalize(Vector(-0.42, 0.78, 0.95))

/// What a shiny surface sees when it reflects in a direction.
func studio(_ direction: Vector, polish: Float, floor: Vector) -> Vector {
    let blur = mix(0.45, 0.06, polish)
    let depth = max(direction.z + 0.35, 0.05)
    let x = direction.x / depth, y = direction.y / depth
    func panel(_ centerX: Float, _ centerY: Float, _ halfWidth: Float, _ halfHeight: Float) -> Float {
        smoothstep(-blur, blur, halfWidth - abs(x - centerX)) * smoothstep(-blur, blur, halfHeight - abs(y - centerY))
    }
    let room = Vector(repeating: 0.22 + 0.30 * clamp(direction.y / 2 + 0.5))
    let light = room + Vector(1, 0.985, 0.96) * 2.6 * panel(-0.28, 0.98, 0.62, 0.34)
        + Vector(0.92, 0.96, 1) * 0.9 * panel(1.15, -0.05, 0.10, 0.9)
    return mix(light, floor * 0.7, smoothstep(0.15, -0.55, direction.y) * 0.8)
}

/// Polished steel mirrors the room around it, so it has bands of light and dark.
func steel(_ normal: Vector) -> Vector {
    let around = atan2(normal.y, normal.x), tilt = simd_length(SIMD2(normal.x, normal.y))
    let bands = 0.5 + 0.5 * cos(2 * (around - 2.15))
    return Vector(repeating: mix(0.62, 0.10 + 0.95 * bands * bands, smoothstep(0.05, 0.7, tilt)))
}

struct Scene {
    var dial: Dial

    func normal(at point: Vector) -> Vector {
        let corners = [Vector(1, -1, -1), Vector(-1, -1, 1), Vector(-1, 1, -1), Vector(1, 1, 1)]
        return simd_normalize(corners.reduce(Vector()) { $0 + $1 * dial.distance(point + $1 * 0.0012).0 })
    }

    /// 1 in full light, 0 in shadow. Rays that only just miss something are partly shaded.
    func light(at point: Vector, sharpness: Float) -> Float {
        var travelled: Float = 0.015, light: Float = 1
        for _ in 0..<40 {
            let distance = dial.distance(point + lightDirection * travelled).0
            light = min(light, 0.5 + 0.5 * sharpness * distance / travelled)
            travelled += max(distance * 0.7, 0.012)
            if light < 0 || point.z + lightDirection.z * travelled > Dial.top { break }
        }
        return smoothstep(0, 1, light)
    }

    /// How open the space around a point is: corners and holes get less light from the room.
    func openness(at point: Vector, _ normal: Vector) -> Float {
        var blocked: Float = 0, weight: Float = 1
        for step in 1...5 {
            let reach = 0.048 * Float(step)
            blocked += (reach - max(dial.distance(point + normal * reach).0, 0)) * weight
            weight *= 0.72
        }
        return clamp(1 - 1.9 * blocked)
    }

    /// The color seen looking straight down at a spot on the tile.
    func color(x: Float, y: Float) -> Vector {
        var point = Vector(x, y - dial.lift, 0) / dial.scale
        point.z = Dial.top
        var part: Dial.Part?
        for _ in 0..<90 where part == nil && point.z >= 0 {
            let (distance, nearest) = dial.distance(point)
            if distance < 0.0008 { part = nearest } else { point.z -= distance * 0.9 }
        }

        guard let part else {
            point.z = 0.003
            let up = Vector(0, 0, 1)
            let body = mix(palette.bodyBottom, palette.bodyTop, clamp(y / 2 + 0.5))
                * (1 + 0.25 * exp(-1.6 * simd_length_squared(SIMD2(x + 0.4, y - 1))))
            return body * mix(0.42, 1, light(at: point, sharpness: 3.2)) * mix(0.35, 1, openness(at: point, up))
        }

        let normal = normal(at: point)
        let lit = light(at: point + normal * 0.006, sharpness: 5), open = openness(at: point, normal)
        if part == .rim || part == .stop {
            return palette.rim * steel(normal) * mix(0.55, 1, lit) * mix(0.5, 1, open) + palette.bounce * 0.05
        }
        let (paint, polish): (Vector, Float) = switch part {
        case .plate: (palette.plate, 0.8)
        case .hub: (palette.hub, 0.85)
        default: (palette.well, 0.4)
        }
        let direct = clamp(simd_dot(normal, lightDirection) * 0.85 + 0.15) * mix(0.25, 1, lit) * 0.72
        let room = mix(palette.bounce * 0.55, Vector(0.92, 0.95, 1) * 0.62, clamp(normal.y / 2 + 0.62)) * open
        let reflected = Vector(0, 0, -1) + normal * 2 * normal.z
        let shine = (0.05 + 0.665 * pow(1 - clamp(normal.z), 5)) * (part == .well ? 0.4 : 0.9)
        return paint * (room + Vector(1, 0.98, 0.95) * direct) + studio(reflected, polish: polish, floor: palette.bounce) * mix(0.5, 1, open) * shine
    }

    func render(pixels: Int) -> CGImage {
        // Each pixel is the average of a grid of samples; small icons need more of them.
        let grid = pixels <= 128 ? 6 : 3, side = pixels * 4
        var bytes = [UInt8](repeating: 255, count: side * pixels)
        bytes.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let buffer = buffer
            DispatchQueue.concurrentPerform(iterations: pixels) { row in
                for column in 0..<pixels {
                    var sum = Vector()
                    for sample in 0..<(grid * grid) {
                        let across = Float(column) + (Float(sample % grid) + 0.5) / Float(grid)
                        let down = Float(row) + (Float(sample / grid) + 0.5) / Float(grid)
                        let toTile = Float(canvas) / Float(pixels), half = Float(bodyRect.width / 2)
                        let x = (across * toTile - Float(center.x)) / half, y = (Float(center.y) - down * toTile) / half
                        guard abs(x) < 1.02, abs(y) < 1.02 else { continue }
                        let color = color(x: x, y: y)
                        sum += Vector(encoded(color.x), encoded(color.y), encoded(color.z))
                    }
                    for channel in 0..<3 {
                        buffer[row * side + column * 4 + channel] = UInt8(sum[channel] / Float(grid * grid) * 255 + 0.5)
                    }
                }
            }
        }
        return CGImage(width: pixels, height: pixels, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }
}

// MARK: - The tile (1024 pt canvas, origin at the bottom left)

let canvas: CGFloat = 1024
let center = CGPoint(x: canvas / 2, y: canvas / 2)
/// Apple's icon grid: an 824 pt continuous-corner square inside the canvas.
let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: bodyRect).cgPath

func outline(_ path: CGPath, _ width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

/// "DEV" in strokes with round ends, centered on a point.
func devLettering(center: CGPoint, height: CGFloat, stroke: CGFloat) -> CGPath {
    let h = height, bowl = h / 2, eWidth = h * 0.6, vWidth = h * 0.86, space = h * 0.52
    let dWidth = h * 0.24 + bowl
    let letters = CGMutablePath()
    var x: CGFloat = 0
    letters.move(to: CGPoint(x: x, y: 0))
    letters.addLine(to: CGPoint(x: x, y: h))
    letters.addLine(to: CGPoint(x: x + dWidth - bowl, y: h))
    letters.addArc(center: CGPoint(x: x + dWidth - bowl, y: h / 2), radius: bowl, startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
    letters.closeSubpath()
    x += dWidth + space
    letters.addLines(between: [CGPoint(x: x + eWidth, y: h), CGPoint(x: x, y: h), CGPoint(x: x, y: 0), CGPoint(x: x + eWidth, y: 0)])
    letters.addLines(between: [CGPoint(x: x, y: h / 2), CGPoint(x: x + eWidth * 0.9, y: h / 2)])
    x += eWidth + space * 0.9
    letters.addLines(between: [CGPoint(x: x, y: h), CGPoint(x: x + vWidth / 2, y: 0), CGPoint(x: x + vWidth, y: h)])
    var place = CGAffineTransform(translationX: center.x - (x + vWidth) / 2, y: center.y - h / 2)
    return outline(letters.copy(using: &place)!, stroke)
}

func render(pixels: Int) -> CGImage {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / canvas
    context.scaleBy(x: scale, y: scale)

    // Shadows are measured in pixels, whatever the scale.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 26 * scale, color: rgb(0x000000, 0.32))
    context.addPath(bodyPath)
    context.setFillColor(isDev ? rgb(0x2A2A32) : rgb(0xD0281F))
    context.fillPath()
    context.restoreGState()

    context.addPath(bodyPath)
    context.clip()

    // The lettering is unreadable in the smallest sizes, so there the colors have to do.
    let label = isDev && pixels > 32
    let band = CGRect(x: bodyRect.minX, y: bodyRect.minY, width: bodyRect.width, height: 224)
    var dial = Dial.forPixels(pixels)
    if label {
        dial.scale *= 0.80
        dial.lift = Float(band.height / bodyRect.width)
    }
    context.draw(Scene(dial: dial).render(pixels: pixels), in: CGRect(x: 0, y: 0, width: canvas, height: canvas))
    if label {
        context.setFillColor(rgb(0xFFA51F))
        context.fill(band)
        context.addPath(devLettering(center: CGPoint(x: band.midX, y: band.midY + 4), height: 108, stroke: pixels > 128 ? 34 : 38))
        context.setFillColor(rgb(0x17171C))
        context.fillPath()
    }

    // Light catching the tile's edge, strongest along the top.
    context.addPath(outline(bodyPath, 6))
    context.clip()
    let edge = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.5), rgb(0xFFFFFF, 0.05), rgb(0x000000, 0.12)] as CFArray, locations: [0, 0.5, 1])!
    context.drawLinearGradient(edge, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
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
