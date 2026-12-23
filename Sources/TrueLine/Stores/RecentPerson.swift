import Foundation
import TrueLineKit

/// Someone you texted or talked to, suggested when calling or writing.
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

    // Dialing "maya" when no phone has that name leaves a failed call to "maya". That isn't someone to suggest,
    // least of all before the real Maya.
    private static func isReal(_ call: CallRecord) -> Bool {
        call.direction == .incoming || !call.remoteUser.contains(where: \.isLetter) || [.answered, .busy, .declined].contains(call.outcome)
    }

    private static func isReal(_ conversation: Conversation) -> Bool {
        if conversation.hasReceived || !conversation.peer.contains(where: \.isLetter) { return true }
        if case .failed = conversation.lastMessage.status { return false }
        return true
    }

    /// People whose name or number contains `query`, latest first, each of them once.
    static func matching(_ query: String, conversations: [Conversation], history: [CallRecord], limit: Int,
                         name: (_ peer: String, _ peerName: String?, _ account: UUID) -> String) -> [RecentPerson] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }

        let texted = conversations.filter(isReal).map { (account: $0.accountID, peer: $0.peer, name: $0.peerName, date: $0.lastMessage.date, call: false) }
        let called = history.filter(isReal).map { (account: $0.accountID, peer: $0.remoteUser, name: $0.remoteName, date: $0.startedAt, call: true) }
        var found: [RecentPerson] = []
        var seen = Set<String>()
        let people = (texted + called).sorted { $0.date > $1.date }.map { (key: PhoneNumber.matchKey($0.peer), person: $0) }
        for (key, person) in people {
            guard !KnownNames.withheld.contains(person.peer.lowercased()), seen.insert(key).inserted else { continue }
            let shown = name(person.peer, person.name, person.account)
            guard MessageSearch.person(shown, number: person.peer, matches: query) else { continue }
            found.append(RecentPerson(accountID: person.account, peer: person.peer, name: shown, date: person.date, wasCall: person.call))
            if found.count == limit { break }
        }
        return found
    }
}
