import Foundation

/// When a text was sent. Services hold texts while we're offline, so that can be long before it gets here.
enum SentTime {
    /// The first of these times that makes sense for a late text, or else when it arrived. Clocks differ a
    /// little, and going by them for every text could put an answer above its question.
    static func best(of times: [Date?], arrived: Date) -> Date {
        times.lazy.compactMap { $0 }.first { (120...30 * 86400).contains(arrived.timeIntervalSince($0)) } ?? arrived
    }

    /// SIP's Date header: "Sat, 13 Nov 2010 23:29:00 GMT".
    static func header(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value.trimmed)
    }

    /// CPIM's DateTime: "2010-11-13T15:29:00-08:00", with or without fractions of a second.
    static func cpim(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value.trimmed) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value.trimmed)
    }
}
