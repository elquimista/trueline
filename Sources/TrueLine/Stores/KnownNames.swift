import Foundation
import TrueLineKit

/// Names that came with calls and texts. Calling someone back doesn't say who they are, but what they sent before may.
struct KnownNames {
    /// Callers who hide their number all look the same, so a name for one says nothing about the next.
    static let withheld: Set<String> = ["anonymous", "unknown", "unavailable", "restricted", "private"]

    private var names: [String: String] = [:]

    init(messages: [ChatMessage], history: [CallRecord]) {
        var dates: [String: Date] = [:]
        func add(_ name: String?, _ peer: String, _ account: UUID, _ date: Date) {
            guard let name, name.contains(where: \.isLetter), !Self.withheld.contains(peer.lowercased()) else { return }
            let key = Self.key(peer, account)
            if let known = dates[key], known >= date { return }
            dates[key] = date
            names[key] = name
        }
        for call in history { add(call.remoteName, call.remoteUser, call.accountID, call.startedAt) }
        for message in messages { add(message.peerName, message.peer, message.accountID, message.date) }
    }

    /// The latest name for this number.
    func name(for peer: String, account: UUID?) -> String? { names[Self.key(peer, account)] }

    /// A phone number is the same person on every account. "101" and "reception" aren't.
    private static func key(_ peer: String, _ account: UUID?) -> String {
        let key = PhoneNumber.matchKey(peer)
        return key.count >= 7 && key.allSatisfy(\.isNumber) ? key : "\(account?.uuidString ?? "")|\(key)"
    }
}
