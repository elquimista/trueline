import SwiftUI
import TrueLineKit

/// Finds what can be clicked in a text: web and mail addresses, and phone numbers.
enum MessageText {
    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType([.link, .phoneNumber]).rawValue)

    static func links(in text: String) -> [(range: Range<String.Index>, url: URL)] {
        guard let detector else { return [] }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            if match.resultType == .phoneNumber {
                // Anything shorter is more likely a code than a number to call.
                guard text[range].filter(\.isNumber).count >= 7 else { return nil }
                return URL(string: "tel:" + PhoneNumber.dialString(String(text[range]))).map { (range, $0) }
            }
            // Texts come from anyone, so don't offer to open files, settings or other apps.
            guard let url = match.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return nil }
            return (range, url)
        }
    }

    // "Your code is 482913", but not "zip code 94105" or "discount code 2025".
    private static let codeWords = try? NSRegularExpression(
        pattern: #"(?<!\b(?:zip|area|post|postal|promo|discount|coupon|gift|dress|qr) ?)(?:\b|(?<=pass))codes?\b|\bpasscode\b|\bone[- ]time (?:password|pin)\b|\bverification\b|\bOTP\b|\bPIN\b"#,
        options: .caseInsensitive)
    // Four to eight digits on their own or split in half: not part of a price, date, time or longer number.
    private static let codeDigits = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\d$€£¥#+/:.,-])(?:[A-Z]-)?(\d{3}[- ]\d{3}|\d{4,8})(?![\p{L}\d%/:]|[-.,]\d| \d)"#)

    /// The code in a text that says it has one, such as a sign-in code.
    static func code(in text: String) -> String? {
        let all = NSRange(text.startIndex..., in: text)
        guard let words = codeWords?.matches(in: text, range: all).map(\.range), !words.isEmpty,
              let digits = codeDigits?.matches(in: text, range: all).map({ $0.range(at: 1) }), !digits.isEmpty else { return nil }
        let links = links(in: text).map { NSRange($0.range, in: text) }
        func distance(_ range: NSRange) -> Int {
            words.map { max($0.location - NSMaxRange(range), range.location - NSMaxRange($0)) }.min() ?? .max
        }
        let code = digits.filter { digits in !links.contains { NSIntersectionRange($0, digits).length > 0 } }
            .min { distance($0) < distance($1) }
        guard let code, let range = Range(code, in: text) else { return nil }
        return text[range].filter(\.isNumber)
    }

    /// This app's own link scheme. The system hands tel: links to whichever app it likes, and that's where
    /// a link goes when VoiceOver presses it.
    static let phoneScheme = Bundle.main.bundleIdentifier ?? "tel"

    static func attributed(_ text: String, phoneScheme: String = phoneScheme) -> AttributedString {
        var result = AttributedString(text)
        for (range, url) in links(in: text) {
            guard let range = Range(range, in: result) else { continue }
            result[range].link = url.scheme == "tel"
                ? URL(string: phoneScheme + url.absoluteString.dropFirst("tel".count)) : url
            result[range].underlineStyle = .single
        }
        return result
    }

    /// Marks what was searched for.
    static func highlight(_ query: String, in text: String, of result: inout AttributedString, color: Color, textColor: Color? = nil) {
        for range in MessageSearch.ranges(of: query, in: text) {
            guard let range = Range(range, in: result) else { continue }
            result[range].backgroundColor = color
            if let textColor { result[range].foregroundColor = textColor }
        }
    }
}
