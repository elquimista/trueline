import Foundation

/// A message and how it sits among the others: under a date, or in a group with its neighbors.
struct ThreadRow: Identifiable {
    var message: ChatMessage
    /// It follows a pause, so the time is shown above it.
    var showsDate: Bool
    /// The previous or next message belongs to the same group.
    var joinsPrevious = false
    var joinsNext = false

    var id: UUID { message.id }

    private static let pause: TimeInterval = 30 * 60
    private static let groupGap: TimeInterval = 90

    static func rows(for messages: [ChatMessage]) -> [ThreadRow] {
        var rows: [ThreadRow] = []
        rows.reserveCapacity(messages.count)
        for message in messages {
            guard let previous = rows.last?.message else {
                rows.append(ThreadRow(message: message, showsDate: true))
                continue
            }
            let gap = message.date.timeIntervalSince(previous.date)
            let joins = message.isOutgoing == previous.isOutgoing && gap <= groupGap
            rows[rows.count - 1].joinsNext = joins
            rows.append(ThreadRow(message: message, showsDate: gap > pause, joinsPrevious: joins))
        }
        return rows
    }
}
