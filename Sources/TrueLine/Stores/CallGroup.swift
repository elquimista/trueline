import Foundation
import TrueLineKit

/// Calls in a row that went the same way, shown as one: "Dana Reed (3)", missed.
struct CallGroup: Identifiable {
    /// Latest first, and never empty.
    private(set) var calls: [CallRecord]

    var latest: CallRecord { calls[0] }
    var callIDs: [UUID] { calls.map(\.id) }
    /// The oldest call's, so the row stays the same one (and selected) when they call again.
    var id: UUID { calls[calls.count - 1].id }

    func title(_ name: String) -> String { calls.count > 1 ? "\(name) (\(calls.count))" : name }

    /// Groups records that are sorted latest first. A group stays within a day, and what the row says
    /// is true for all of it. Answered calls stay apart, as each has its own length.
    static func groups(_ records: [CallRecord]) -> [CallGroup] {
        var groups: [CallGroup] = []
        for record in records {
            if let last = groups.last?.latest, last.direction == record.direction, last.outcome == record.outcome, record.outcome != .answered,
               last.isFromBlockedCaller == record.isFromBlockedCaller,
               last.accountID == record.accountID, Calendar.current.isDate(last.startedAt, inSameDayAs: record.startedAt),
               PhoneNumber.matchKey(last.remoteUser) == PhoneNumber.matchKey(record.remoteUser) {
                groups[groups.count - 1].calls.append(record)
            } else {
                groups.append(CallGroup(calls: [record]))
            }
        }
        return groups
    }
}
