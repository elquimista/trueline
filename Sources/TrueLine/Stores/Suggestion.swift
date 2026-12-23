import Foundation
import TrueLineKit

/// Someone to call or write to, offered while typing a name or number.
struct Suggestion: Identifiable {
    var id: String
    var name: String
    /// Empty when only the number is known.
    var avatarName: String
    var image: Data?
    var detail: String
    var number: String
    /// The account they were last in touch with, or whose list they're in.
    var accountID: UUID?
    /// They're in this account's own list, so their number may mean someone else on another account.
    var listAccountID: UUID?

    /// Who Return calls when `text` is a name. Numbers and SIP addresses are dialed as typed.
    static func toCall(_ text: String, from people: [Suggestion]) -> Suggestion? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.contains(where: \.isLetter), !text.contains(where: { "@:".contains($0) }) else { return nil }
        // An office phone can be called "reception", so that comes before people with it in their name.
        return people.first { $0.number.caseInsensitiveCompare(text) == .orderedSame } ?? people.first
    }

    /// What to dial for `text`. Nil for a name that nobody has, unless it could be an office phone's: those have no spaces.
    static func number(for text: String, from people: [Suggestion]) -> String? {
        if let person = toCall(text, from: people) { return person.number }
        let text = text.trimmingCharacters(in: .whitespaces)
        let isFullName = text.contains(where: \.isLetter) && text.contains(where: \.isWhitespace) && !text.contains(where: { "@:".contains($0) })
        return isFullName ? nil : text
    }

    static func notFound(_ text: String) -> String { "Can't find “\(text.trimmingCharacters(in: .whitespaces))”" }
}

extension PhoneModel {
    /// Every account that can be used, starting with the one that typed numbers are called from.
    func accountsToSearch(first: UUID?) -> [UUID] {
        let ids = accounts.filter(\.isEnabled).map(\.id)
        return ids.filter { $0 == first } + ids.filter { $0 != first }
    }

    /// People to offer for a call, other than `caller`, with the contacts of these accounts. The first is the one to call from.
    /// None for the whole number of someone it knows, as that's all there is to find.
    func callSuggestions(for query: String, limit: Int = 4, accounts: [UUID], except caller: String? = nil) -> [Suggestion] {
        guard contacts.lists.find(query, account: accounts.first) == nil else { return [] }
        let found = suggestions(for: query, recent: limit, contacts: limit, accounts: accounts)
        let caller = caller.map(PhoneNumber.matchKey)
        let recent = found.recent.filter { PhoneNumber.matchKey($0.number) != caller }
        let others = found.contacts.filter { PhoneNumber.matchKey($0.number) != caller }
        // Leave room for at least one contact.
        return Array((recent.prefix(others.isEmpty ? limit : limit - 1) + others).prefix(limit))
    }

    /// People recently called or texted, then other contacts, whose name or number matches.
    func suggestions(for query: String, recent recentLimit: Int, contacts contactLimit: Int, accounts ids: [UUID]) -> (recent: [Suggestion], contacts: [Suggestion]) {
        let people = recentPeople(matching: query, limit: recentLimit)
        let recent = people.map { person in
            let contact = contacts.contact(for: person.peer, account: person.accountID)
            let number = PhoneNumber.pretty(person.peer)
            let isNamed = person.name != number
            return Suggestion(id: person.id, name: person.name, avatarName: contact?.name ?? (isNamed ? person.name : ""), image: contact?.thumbnail,
                              detail: isNamed ? "\(number) · \(person.lastContact())" : person.lastContact(),
                              number: person.peer, accountID: person.accountID, listAccountID: contact?.accountID)
        }
        let known = Set(people.map(\.id)), knownOnAccount = Set(people.map { KnownNames.key($0.peer, $0.accountID) })
        // A whole number that someone has needs no more contacts.
        let matches = contacts.lists.find(query, account: ids.first) != nil ? [] : contacts.lists.search(query, accounts: ids, limit: contactLimit + people.count)
        let others = matches
            .filter {
                $0.contact.accountID == nil ? !known.contains(PhoneNumber.matchKey($0.number.value))
                    : !knownOnAccount.contains(KnownNames.key($0.number.value, $0.contact.accountID))
            }
            .prefix(contactLimit)
            .map { match in
                let (contact, number) = (match.contact, match.number)
                // Someone can be in the lists of several accounts.
                let list = ids.count > 1 ? account(contact.accountID).map { " · \($0.title)" } ?? "" : ""
                return Suggestion(id: contact.id + number.id, name: contact.name, avatarName: contact.name, image: contact.thumbnail,
                                  detail: "\(number.label) · \(number.value)\(list)", number: number.value,
                                  accountID: contact.accountID, listAccountID: contact.accountID)
            }
        return (recent, Array(others))
    }
}
