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
    /// The account they were last in touch with, if any.
    var accountID: UUID?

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
    /// People to offer for a call, other than `caller`. None for a contact's whole number, as that's all there is to find.
    func callSuggestions(for query: String, limit: Int = 4, except caller: String? = nil) -> [Suggestion] {
        guard contacts.contact(for: query) == nil else { return [] }
        let found = suggestions(for: query, recent: limit, contacts: limit)
        let caller = caller.map(PhoneNumber.matchKey)
        let recent = found.recent.filter { PhoneNumber.matchKey($0.number) != caller }
        let others = found.contacts.filter { PhoneNumber.matchKey($0.number) != caller }
        // Leave room for at least one contact.
        return Array((recent.prefix(others.isEmpty ? limit : limit - 1) + others).prefix(limit))
    }

    /// People recently called or texted, then other contacts, whose name or number matches.
    func suggestions(for query: String, recent recentLimit: Int, contacts contactLimit: Int) -> (recent: [Suggestion], contacts: [Suggestion]) {
        let people = recentPeople(matching: query, limit: recentLimit)
        let recent = people.map { person in
            let contact = contacts.contact(for: person.peer)
            let number = PhoneNumber.pretty(person.peer)
            let isNamed = person.name != number
            return Suggestion(id: person.id, name: person.name, avatarName: contact?.name ?? (isNamed ? person.name : ""), image: contact?.thumbnail,
                              detail: isNamed ? "\(number) · \(person.lastContact())" : person.lastContact(),
                              number: person.peer, accountID: person.accountID)
        }
        let known = Set(people.map(\.id))
        let others = contacts.search(query, limit: contactLimit + people.count)
            .filter { !known.contains(PhoneNumber.matchKey($0.1.value)) }
            .prefix(contactLimit)
            .map { contact, number in
                Suggestion(id: contact.id + number.id, name: contact.name, avatarName: contact.name, image: contact.thumbnail,
                           detail: "\(number.label) · \(number.value)", number: number.value)
            }
        return (recent, Array(others))
    }
}
