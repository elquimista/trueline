import Foundation
import TrueLineKit

struct PhoneContact: Codable, Identifiable, Hashable {
    struct Number: Codable, Hashable, Identifiable {
        var label: String
        var value: String
        var id: String { label + value }
    }

    var id: String
    var name: String
    var organization: String
    var numbers: [Number]
    var thumbnail: Data?
    /// The account whose own list this is in. Nil for the Mac's contacts, which can't be changed here.
    var accountID: UUID?

    /// Ready to be saved: without empty numbers, and with something for a name. Nil if there's no number.
    var cleaned: PhoneContact? {
        func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var contact = self
        contact.numbers = []
        for number in numbers.map({ Number(label: $0.label, value: trim($0.value)) }) where !number.value.isEmpty && !contact.numbers.contains(number) {
            contact.numbers.append(number)
        }
        guard let first = contact.numbers.first else { return nil }
        contact.organization = trim(organization)
        contact.name = [trim(name), contact.organization, PhoneNumber.pretty(first.value)].first { !$0.isEmpty } ?? ""
        return contact
    }
}

/// A contact, and the number that it was found by.
struct ContactMatch {
    var contact: PhoneContact
    var number: PhoneContact.Number
}

struct ContactIndex {
    let contacts: [PhoneContact]
    private let byNumber: [String: ContactMatch]

    init(_ contacts: [PhoneContact] = []) {
        self.contacts = contacts
        let matches = contacts.flatMap { contact in contact.numbers.map { (PhoneNumber.matchKey($0.value), ContactMatch(contact: contact, number: $0)) } }
        byNumber = Dictionary(matches.filter { !$0.0.isEmpty }) { first, _ in first }
    }

    func find(_ number: String) -> ContactMatch? { byNumber[PhoneNumber.matchKey(number)] }

    /// People whose name contains `query`, or who have a number with those digits.
    func search(_ query: String) -> some Sequence<ContactMatch> {
        let digits = query.filter(\.isNumber)
        return contacts.lazy.compactMap { contact in
            if contact.name.localizedCaseInsensitiveContains(query), let first = contact.numbers.first { return ContactMatch(contact: contact, number: first) }
            guard digits.count >= 3, let number = contact.numbers.first(where: { $0.value.filter(\.isNumber).contains(digits) }) else { return nil }
            return ContactMatch(contact: contact, number: number)
        }
    }
}

/// The Mac's contacts and each account's own list, and which of them an account goes by.
struct ContactLists {
    var mac = ContactIndex()
    private(set) var own: [UUID: ContactIndex] = [:]
    /// What every account uses, in the order they're shown.
    var accounts: [(id: UUID, source: ContactSource)] = []

    /// Without any account, there are only the Mac's contacts to show.
    var usesMac: Bool { accounts.isEmpty || accounts.contains { $0.source.usesMac } }

    // MARK: - Finding people

    /// Who this account knows by that number, first in its own list. Without an account, who any of them knows.
    func find(_ number: String, account: UUID?) -> ContactMatch? {
        guard let account else {
            return accounts.lazy.compactMap { find(number, account: $0.id) }.first ?? (usesMac ? mac.find(number) : nil)
        }
        // Someone may still be in Recents after their account is gone.
        let source = accounts.first { $0.id == account }?.source ?? .mac
        return (source.usesOwn ? own[account]?.find(number) : nil) ?? (source.usesMac ? mac.find(number) : nil)
    }

    /// People in the lists that these accounts use, by account. Each account's own list comes before the Mac's contacts.
    func search(_ text: String, accounts ids: [UUID], limit: Int) -> [ContactMatch] {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard query.count >= 2 else { return [] }
        var found: [ContactMatch] = []
        var seen = Set<String>()
        func add(_ index: ContactIndex?) {
            guard let index, found.count < limit else { return }
            // Someone in several lists is one person, but "101" is someone else on every account.
            found += index.search(query).lazy.filter { seen.insert(KnownNames.key($0.number.value, $0.contact.accountID)).inserted }.prefix(limit - found.count)
        }
        var triedMac = false
        for source in accounts.isEmpty ? [(id: nil, source: .mac)] : ids.compactMap({ id in accounts.first { $0.id == id }.map { (id: Optional($0.id), source: $0.source) } }) {
            if source.source.usesOwn, let id = source.id { add(own[id]) }
            if source.source.usesMac, !triedMac {
                add(mac)
                triedMac = true
            }
        }
        return found
    }

    // MARK: - An account's own list

    /// Everyone in the accounts' own lists, to be saved.
    var allOwn: [PhoneContact] { own.values.flatMap(\.contacts) }

    init(own contacts: [PhoneContact] = []) {
        for (account, contacts) in Dictionary(grouping: contacts, by: \.accountID) {
            if let account { setOwn(contacts, for: account) }
        }
    }

    /// Adds this contact to its account's list, or changes it there.
    mutating func save(_ contact: PhoneContact) {
        guard let account = contact.accountID else { return }
        setOwn((own[account]?.contacts ?? []).filter { $0.id != contact.id } + [contact], for: account)
    }

    mutating func delete(_ contact: PhoneContact) {
        guard let account = contact.accountID else { return }
        setOwn((own[account]?.contacts ?? []).filter { $0.id != contact.id }, for: account)
    }

    mutating func deleteOwn(of account: UUID) { own[account] = nil }

    private mutating func setOwn(_ contacts: [PhoneContact], for account: UUID) {
        own[account] = ContactIndex(contacts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}
