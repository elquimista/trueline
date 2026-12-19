import Foundation
import os

let sipLog = Logger(subsystem: "app.trueline", category: "sip")
let mediaLog = Logger(subsystem: "app.trueline", category: "media")

extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Random identifiers used for SIP branches, tags and Call-IDs.
enum Random {
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    static func token(_ length: Int = 12) -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet[Int(rng.next(upperBound: UInt(alphabet.count)))] })
    }

    /// RFC 3261 magic-cookie branch.
    static func branch() -> String { "z9hG4bK" + token(18) }
    static func tag() -> String { token(10) }
    static func callID() -> String { token(24) }
}

/// Splits on `separator`, ignoring separators inside double quotes and, optionally, angle brackets.
func splitOutsideQuotes<S: StringProtocol>(_ s: S, separator: Character, respectAngles: Bool = false) -> [String] {
    var parts: [String] = []
    var current = ""
    var inQuotes = false
    var angleDepth = 0
    var escaped = false
    for ch in s {
        if escaped { current.append(ch); escaped = false; continue }
        if inQuotes && ch == "\\" { current.append(ch); escaped = true; continue }
        if ch == "\"" { inQuotes.toggle(); current.append(ch); continue }
        if !inQuotes && respectAngles {
            if ch == "<" { angleDepth += 1 } else if ch == ">" { angleDepth = max(0, angleDepth - 1) }
        }
        if ch == separator && !inQuotes && angleDepth == 0 {
            parts.append(current)
            current = ""
        } else {
            current.append(ch)
        }
    }
    parts.append(current)
    return parts.map { $0.trimmed }.filter { !$0.isEmpty }
}

/// Parses `host`, `host:port`, `[v6]` or `[v6]:port`.
func parseHostPort<S: StringProtocol>(_ s: S) -> (host: String, port: Int?)? {
    let t = s.trimmed
    guard !t.isEmpty else { return nil }
    if t.hasPrefix("[") {
        guard let close = t.firstIndex(of: "]") else { return nil }
        let host = String(t[t.index(after: t.startIndex)..<close])
        let rest = t[t.index(after: close)...]
        if rest.hasPrefix(":") {
            guard let p = Int(rest.dropFirst()), (1...65535).contains(p) else { return nil }
            return (host, p)
        }
        return (host, nil)
    }
    let colonCount = t.filter { $0 == ":" }.count
    if colonCount == 1, let c = t.firstIndex(of: ":") {
        guard let p = Int(t[t.index(after: c)...]), (1...65535).contains(p) else { return nil }
        return (String(t[..<c]), p)
    }
    return (t, nil)
}

func formatHostPort(_ host: String, _ port: Int?) -> String {
    let h = host.contains(":") ? "[\(host)]" : host
    if let port { return "\(h):\(port)" }
    return h
}

func isIPAddress(_ s: String) -> Bool {
    var v4 = in_addr()
    var v6 = in6_addr()
    return inet_pton(AF_INET, s, &v4) == 1 || inet_pton(AF_INET6, s, &v6) == 1
}

func quoteDisplayName(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

/// Helpers for turning what a person types into something dialable.
public enum PhoneNumber {
    /// Strips visual formatting from a typed number while keeping SIP user names intact.
    /// "+1 (555) 123-4567" -> "+15551234567", "alice" -> "alice".
    public static func dialString(_ input: String) -> String {
        let t = input.trimmed
        let formatting = CharacterSet(charactersIn: " ()-.\u{00A0}\u{2011}\u{2012}\u{2013}")
        let looksNumeric = t.unicodeScalars.allSatisfy {
            CharacterSet.decimalDigits.contains($0) || formatting.contains($0) || "+*#".unicodeScalars.contains($0)
        }
        guard looksNumeric else { return t }
        return String(t.unicodeScalars.filter { !formatting.contains($0) }.map(Character.init))
    }

    /// Digits only (and a leading +), used to match numbers that are formatted differently.
    public static func normalized(_ input: String) -> String {
        var user = input
        if let r = user.range(of: "@") { user = String(user[..<r.lowerBound]) }
        for prefix in ["sip:", "sips:", "tel:"] where user.lowercased().hasPrefix(prefix) {
            user = String(user.dropFirst(prefix.count))
        }
        let digits = user.filter { $0.isNumber }
        guard digits.count >= 3, digits.count * 2 >= user.filter({ !$0.isWhitespace }).count else {
            return user.lowercased()
        }
        return digits
    }

    /// The last 10 digits when longer, so "+1 555 123 4567" and "5551234567" match.
    public static func matchKey(_ input: String) -> String {
        let n = normalized(input)
        guard n.allSatisfy(\.isNumber) else { return n }
        return n.count > 10 ? String(n.suffix(10)) : n
    }

    /// Light-touch display formatting for North American numbers; everything else is shown as typed.
    public static func pretty(_ input: String) -> String {
        let digits = input.filter(\.isNumber)
        let hasPlus = input.trimmed.hasPrefix("+")
        if digits.count == 10, !hasPlus {
            let a = digits.prefix(3), b = digits.dropFirst(3).prefix(3), c = digits.suffix(4)
            return "(\(a)) \(b)-\(c)"
        }
        if digits.count == 11, digits.hasPrefix("1") {
            let d = digits.dropFirst()
            let a = d.prefix(3), b = d.dropFirst(3).prefix(3), c = d.suffix(4)
            return "+1 (\(a)) \(b)-\(c)"
        }
        return input
    }
}
