import AppKit
import SwiftUI
import TrueLineKit

extension Color {
    static let callGreen = Color(red: 0.16, green: 0.74, blue: 0.40)
    static let callRed = Color(red: 0.94, green: 0.25, blue: 0.24)
}

// MARK: - Avatar

struct Avatar: View {
    var name: String
    var imageData: Data? = nil
    var size: CGFloat = 36

    var body: some View {
        Group {
            if let imageData, let image = NSImage(data: imageData) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: Self.palette(for: name), startPoint: .top, endPoint: .bottom)
                    if Self.initials(for: name).isEmpty {
                        Image(systemName: "person.fill")
                            .font(.system(size: size * 0.45, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                    } else {
                        Text(Self.initials(for: name))
                            .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    static func initials(for name: String) -> String {
        // Ignore parentheticals such as "Bob (Work)".
        let base = name.replacingOccurrences(of: "\\(.*?\\)", with: "", options: .regularExpression)
        let words = base.split(whereSeparator: { $0.isWhitespace }).filter { $0.first?.isLetter == true }
        guard let first = words.first?.first else { return "" }
        if words.count > 1, let last = words.last?.first { return "\(first)\(last)".uppercased() }
        return String(first).uppercased()
    }

    private static func palette(for name: String) -> [Color] {
        let palettes: [[Color]] = [
            [Color(red: 0.55, green: 0.60, blue: 0.68), Color(red: 0.42, green: 0.47, blue: 0.55)],
            [Color(red: 0.36, green: 0.62, blue: 0.94), Color(red: 0.20, green: 0.45, blue: 0.85)],
            [Color(red: 0.98, green: 0.62, blue: 0.35), Color(red: 0.92, green: 0.45, blue: 0.20)],
            [Color(red: 0.40, green: 0.78, blue: 0.55), Color(red: 0.22, green: 0.62, blue: 0.40)],
            [Color(red: 0.75, green: 0.52, blue: 0.92), Color(red: 0.58, green: 0.35, blue: 0.82)],
            [Color(red: 0.95, green: 0.45, blue: 0.55), Color(red: 0.85, green: 0.28, blue: 0.40)],
        ]
        guard !initials(for: name).isEmpty else { return palettes[0] }
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palettes[1 + hash % (palettes.count - 1)]
    }
}

// MARK: - Status

struct StatusDot: View {
    var state: RegistrationState?

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .overlay(Circle().strokeBorder(.black.opacity(0.08)))
            .accessibilityLabel(Self.text(for: state))
    }

    private var color: Color {
        switch state {
        case .registered: return .green
        case .connecting, .none: return .orange
        case .failed: return .red
        case .disabled, .unregistered: return .gray
        }
    }

    static func text(for state: RegistrationState?) -> String {
        switch state {
        case .registered: return "Online"
        case .connecting, .none: return "Connecting…"
        case .failed(let reason): return reason
        case .disabled: return "Off"
        case .unregistered: return "Signed out"
        }
    }
}

// MARK: - Buttons

/// A round in-call control with a caption, like the iPhone call screen.
struct CallControlButton: View {
    var title: String
    var symbol: String
    var isOn = false
    var isEnabled = true
    var tint: Color? = nil
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(fill)
                    Image(systemName: symbol)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(isOn ? Color.black.opacity(0.85) : (tint != nil ? .white : .primary))
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 46, height: 46)
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var fill: Color {
        if let tint { return hovering ? tint.opacity(0.85) : tint }
        if isOn { return .white.opacity(0.95) }
        return Color.primary.opacity(hovering ? 0.16 : 0.10)
    }
}

/// A large circular call / end button.
struct BigCallButton: View {
    enum Kind { case call, end, answer }
    var kind: Kind
    var size: CGFloat = 56
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(kind == .end ? Color.callRed : Color.callGreen)
                    .brightness(hovering ? 0.06 : 0)
                    .shadow(color: (kind == .end ? Color.callRed : Color.callGreen).opacity(0.35), radius: 6, y: 2)
                Image(systemName: kind == .end ? "phone.down.fill" : "phone.fill")
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(kind == .end ? "End call" : (kind == .answer ? "Answer" : "Call"))
    }
}

/// A capsule button used in incoming-call banners.
struct PillButton: View {
    var title: String
    var symbol: String
    var color: Color
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Capsule().fill(color).brightness(hovering ? 0.06 : 0))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Formatting

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func spokenDuration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : (seconds >= 60 ? [.minute, .second] : [.second])
        return formatter.string(from: seconds) ?? ""
    }

    static func relativeDay(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// "Today 9:41 AM", for the times in a conversation.
    static func dayAndTime(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        switch days {
        case 0: return "Today \(time)"
        case 1: return "Yesterday \(time)"
        case 2..<7: return "\(date.formatted(.dateTime.weekday(.wide))) \(time)"
        default:
            let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
            return "\(date.formatted(sameYear ? day : day.year())) at \(time)"
        }
    }

    static func dayHeader(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}

/// Live-updating "03:21" for a connected call.
struct CallTimer: View {
    var since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            Text(Format.duration(context.date.timeIntervalSince(since)))
                .monospacedDigit()
        }
    }
}

/// Signal-strength style bars for call quality.
struct QualityBars: View {
    var bars: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(1...3, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i <= bars ? color : Color.secondary.opacity(0.3))
                    .frame(width: 3, height: CGFloat(3 + i * 3))
            }
        }
        .accessibilityLabel("Call quality \(bars) of 3")
    }

    private var color: Color { bars >= 3 ? .green : (bars == 2 ? .yellow : .red) }
}

/// A thin live microphone level meter.
struct LevelMeter: View {
    var level: Float
    var height: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(Color.primary.opacity(0.1))
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.callGreen)
                        .frame(width: max(0, geo.size.width * CGFloat(min(1, level * 1.6))))
                        .animation(.linear(duration: 0.1), value: level)
                }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Runs when the view appears and whenever the user may have come back to it, because the app
    /// became active or a window was uncovered or restored.
    func onAppearOrReturn(perform action: @escaping () -> Void) -> some View {
        onAppear(perform: action)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in action() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in action() }
    }
}

// MARK: - Focus

extension View {
    /// Puts the cursor in this field when it appears, or once it's wanted there. The field it replaces can take the focus with it
    /// as it goes, so this makes sure for a moment that it stays.
    func focusOnAppear(_ focused: FocusState<Bool>.Binding, when wanted: Bool = true, then: @escaping @MainActor () -> Void = {}) -> some View {
        task(id: wanted) {
            guard wanted else { return }
            for _ in 0..<5 {
                if !focused.wrappedValue {
                    focused.wrappedValue = true
                    then()
                }
                guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
            }
        }
    }
}
