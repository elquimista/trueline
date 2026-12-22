import Foundation
import TrueLineKit

/// Someone you texted or talked to, suggested when writing a new message.
struct RecentPerson: Identifiable, Equatable {
    var accountID: UUID
    var peer: String
    var name: String
    var date: Date
    /// The last contact was a call, not a text.
    var wasCall: Bool

    var id: String { PhoneNumber.matchKey(peer) }

    /// "texted yesterday"
    func lastContact(now: Date = Date()) -> String {
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        let when: String
        switch days {
        case 0: when = "today"
        case 1: when = "yesterday"
        case 2..<7: when = "on \(date.formatted(.dateTime.weekday(.wide)))"
        default: when = "on \(date.formatted(date: .numeric, time: .omitted))"
        }
        return (wasCall ? "called " : "texted ") + when
    }

    private static let withheld: Set<String> = ["anonymous", "unknown", "unavailable", "restricted", "private"]

    /// People whose name or number contains `query`, latest first, each of them once.
    static func matching(_ query: String, conversations: [Conversation], history: [CallRecord], limit: Int,
                         name: (_ peer: String, _ peerName: String?) -> String) -> [RecentPerson] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let digits = query.filter(\.isNumber)
        let looksLikeNumber = !digits.isEmpty && !query.contains(where: \.isLetter)

        let texted = conversations.map { (account: $0.accountID, peer: $0.peer, name: $0.peerName, date: $0.lastMessage.date, call: false) }
        let called = history.map { (account: $0.accountID, peer: $0.remoteUser, name: $0.remoteName, date: $0.startedAt, call: true) }
        var found: [RecentPerson] = []
        var seen = Set<String>()
        for person in (texted + called).sorted(by: { $0.date > $1.date }) {
            guard !withheld.contains(person.peer.lowercased()), seen.insert(PhoneNumber.matchKey(person.peer)).inserted else { continue }
            let shown = name(person.peer, person.name)
            let matches = looksLikeNumber
                ? person.peer.filter(\.isNumber).contains(digits)
                : shown.localizedCaseInsensitiveContains(query) || person.peer.localizedCaseInsensitiveContains(query)
            guard matches else { continue }
            found.append(RecentPerson(accountID: person.account, peer: person.peer, name: shown, date: person.date, wasCall: person.call))
            if found.count == limit { break }
        }
        return found
    }
}
