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
        guard text.contains(where: \.isLetter), !text.contains(where: { "@:".contains($0) }) else { return nil }
        // An office phone can be called "reception", so that comes before people with it in their name.
        return people.first { $0.number.caseInsensitiveCompare(text) == .orderedSame } ?? people.first
    }
}

extension PhoneModel {
    /// People to offer in the Keypad. None for a contact's whole number, as their name is already under it.
    func callSuggestions(for query: String) -> [Suggestion] {
        guard contacts.contact(for: query) == nil else { return [] }
        let found = suggestions(for: query, recent: 3, contacts: 3)
        return Array((found.recent + found.contacts).prefix(4))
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
