import Foundation
import TrueLineKit

/// Whose calls don't ring and whose texts are hidden, on every account.
struct BlockList: Codable, Equatable {
    /// The numbers as they were blocked, by what they match on, so that it works however they're written.
    private var entries: [String: String] = [:]
    /// Turns away everyone who hides their number, as they can't be told apart.
    var blocksHiddenNumbers = false

    var numbers: [String] { entries.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    /// Whether this number is on the list.
    func contains(_ user: String) -> Bool { !entries.isEmpty && entries[Self.key(user)] != nil }

    /// Whether to turn this caller away.
    func blocks(_ user: String) -> Bool { contains(user) || (blocksHiddenNumbers && Self.isHidden(user)) }

    mutating func block(_ user: String) {
        guard Self.canBlock(user), !contains(user) else { return }
        entries[Self.key(user)] = PhoneNumber.dialString(user)
    }

    mutating func unblock(_ user: String) { entries[Self.key(user)] = nil }

    /// Not for hidden numbers, which would block everyone who hides theirs, or for something that can't be a number or user name.
    static func canBlock(_ user: String) -> Bool {
        let key = Self.key(user)
        return !key.isEmpty && !key.contains(where: \.isWhitespace) && !isHidden(user)
    }

    private static func key(_ user: String) -> String { PhoneNumber.matchKey(user.trimmingCharacters(in: .whitespacesAndNewlines)) }

    /// Without a user name, the caller is only known by the address, which is "anonymous.invalid".
    private static func isHidden(_ user: String) -> Bool {
        let user = user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return KnownNames.withheld.contains(user) || user == "anonymous.invalid"
    }
}
