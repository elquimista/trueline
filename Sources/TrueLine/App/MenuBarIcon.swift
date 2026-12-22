import AppKit

/// The menu bar icon: the app icon's telephone dial in one color. The dial is always
/// there; its middle, or a dot at the corner, tells the phone's state.
///
/// Drawn separately from the app icon (`scripts/make-icon.swift`), with fewer and larger
/// holes, because the real dial's details would vanish at this size.
enum MenuBarIcon: CaseIterable {
    case online, offline, incomingCall, inCall, doNotDisturb

    var image: NSImage { Self.images[self]! }

    private static let images = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.makeImage()) })

    private var label: String {
        switch self {
        case .online: "TrueLine"
        case .offline: "TrueLine, offline"
        case .incomingCall: "TrueLine, incoming call"
        case .inCall: "TrueLine, in a call"
        case .doNotDisturb: "TrueLine, Do Not Disturb"
        }
    }

    private func makeImage() -> NSImage {
        let path = dial
        // Dimmed is how the menu bar shows something that isn't working.
        let color = CGColor(gray: 0, alpha: self == .offline ? 0.4 : 1)
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(path)
            context.setFillColor(color)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label
        return image
    }

    // MARK: Shapes, on an 18 pt square with y pointing up

    private var dial: CGPath {
        let center = CGPoint(x: 9, y: 9)
        var dial = disc(at: center, radius: 8)
        // The gap between the first and last hole faces the lower right, as on the app icon.
        for index in 0..<8 {
            dial = dial.subtracting(disc(at: point(from: center, 5.7, degrees: 9 + CGFloat(index) * 34), radius: 1.2))
        }
        switch self {
        case .online, .offline:
            return dial.subtracting(disc(at: center, radius: 2.3))
        case .inCall:
            return dial.subtracting(handset)
        case .doNotDisturb:
            return dial.subtracting(moon(at: CGPoint(x: 8.9, y: 8.9), radius: 3.1))
        case .incomingCall:
            let corner = point(from: center, 6.6, degrees: -45)
            return dial.subtracting(disc(at: center, radius: 2.3))
                .subtracting(disc(at: corner, radius: 4.7))
                .union(disc(at: corner, radius: 3.4))
        }
    }

    private var handset: CGPath {
        let center = CGPoint(x: 11.2, y: 11.2), ends: [CGFloat] = [182, 268]
        let handle = CGMutablePath()
        handle.addArc(center: center, radius: 3.9, startAngle: ends[0] * .pi / 180, endAngle: ends[1] * .pi / 180, clockwise: false)
        return ends.reduce(handle.copy(strokingWithWidth: 1.6, lineCap: .round, lineJoin: .round, miterLimit: 10)) {
            $0.union(disc(at: point(from: center, 3.6, degrees: $1), radius: 1.25))
        }
    }

    private func moon(at center: CGPoint, radius: CGFloat) -> CGPath {
        let shadow = CGPoint(x: center.x + radius * 0.5, y: center.y + radius * 0.42)
        return disc(at: center, radius: radius).subtracting(disc(at: shadow, radius: radius * 0.82))
    }

    private func disc(at center: CGPoint, radius: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), transform: nil)
    }

    private func point(from center: CGPoint, _ distance: CGFloat, degrees: CGFloat) -> CGPoint {
        CGPoint(x: center.x + distance * cos(degrees * .pi / 180), y: center.y + distance * sin(degrees * .pi / 180))
    }
}
