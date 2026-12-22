import Foundation

/// What a search in Messages finds: people by name or number, and every text that says it.
struct MessageSearch {
    var conversations: [Conversation]
    /// Latest first, and no more than the limit.
    var messages: [ChatMessage]
    var messageCount: Int
    /// Every conversation by its key, for the names to show with the messages.
    var conversationsByKey: [String: Conversation]

    var isEmpty: Bool { conversations.isEmpty && messageCount == 0 }

    init(_ query: String, conversations: [Conversation], messages: [ChatMessage], limit: Int = 100, name: (Conversation) -> String) {
        conversationsByKey = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        self.conversations = conversations.filter { Self.person(name($0), number: $0.peer, matches: query) }
        let found = messages.filter { Self.contains(query, in: $0.text) }.sorted { $0.date > $1.date }
        messageCount = found.count
        self.messages = Array(found.prefix(limit))
    }

    /// Numbers match however they're written: "(415) 555" finds +14155550123.
    static func person(_ name: String, number: String, matches query: String) -> Bool {
        if contains(query, in: name) || contains(query, in: number) { return true }
        let digits = query.filter(\.isNumber)
        return !digits.isEmpty && !query.contains(where: \.isLetter) && number.filter(\.isNumber).contains(digits)
    }

    static func contains(_ query: String, in text: String) -> Bool {
        firstRange(of: query, in: text) != nil
    }

    /// Everywhere `text` says `query`, ignoring case, accents and the kind of quotation marks.
    static func ranges(of query: String, in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        while let range = firstRange(of: query, in: text, from: ranges.last?.upperBound), !range.isEmpty { ranges.append(range) }
        return ranges
    }

    private static let quotes: [Character: Character] = ["’": "'", "‘": "'", "“": "\"", "”": "\""]

    private static func firstRange(of query: String, in text: String, from start: String.Index? = nil) -> Range<String.Index>? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard query.contains(where: { "'\"’‘“”".contains($0) }) else {
            return text.range(of: query, options: options, range: (start ?? text.startIndex)..<text.endIndex, locale: .current)
        }
        // Phones write curly quotes. They are as long as straight ones, so the range fits both.
        let straight = String(text.map { quotes[$0] ?? $0 }) as NSString
        let from = start.map { NSRange(text.startIndex..<$0, in: text).length } ?? 0
        let range = straight.range(of: String(query.map { quotes[$0] ?? $0 }), options: options,
                                   range: NSRange(location: from, length: straight.length - from), locale: .current)
        return range.location == NSNotFound ? nil : Range(range, in: text)
    }

    /// The text on one line, starting close enough to what was found for it to show in a list.
    static func snippet(_ text: String, around query: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let match = firstRange(of: query, in: line),
              line.distance(from: line.startIndex, to: match.lowerBound) > 40 else { return line }
        let near = line.index(match.lowerBound, offsetBy: -24)
        let word = line[near..<match.lowerBound].firstIndex(of: " ").map { line.index(after: $0) } ?? near
        return "…" + line[word...]
    }
}
