@preconcurrency import Contacts
import Foundation
import Observation
import TrueLineKit

struct PhoneContact: Identifiable, Hashable {
    struct Number: Hashable, Identifiable {
        var label: String
        var value: String
        var id: String { label + value }
    }

    let id: String
    var name: String
    var organization: String
    var numbers: [Number]
    var thumbnail: Data?

    var initials: String { Avatar.initials(for: name) }
}

/// Read-only access to the system address book for caller names, photos and the Contacts tab.
@MainActor
@Observable
final class ContactsStore {
    enum Access { case notDetermined, granted, denied }

    private(set) var access: Access
    private(set) var contacts: [PhoneContact] = []
    private var index: [String: (PhoneContact, String)] = [:]
    private let store = CNContactStore()
    private var observer: NSObjectProtocol?

    init() {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: access = .granted
        case .notDetermined: access = .notDetermined
        default: access = .denied
        }
        observer = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        if access == .granted { reload() }
    }

    func requestAccess() {
        store.requestAccess(for: .contacts) { granted, _ in
            DispatchQueue.main.async {
                self.access = granted ? .granted : .denied
                if granted { self.reload() }
            }
        }
    }

    func reload() {
        guard access == .granted else { return }
        let store = self.store
        DispatchQueue.global(qos: .userInitiated).async {
            let keys: [CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
                CNContactInstantMessageAddressesKey as CNKeyDescriptor,
                CNContactThumbnailImageDataKey as CNKeyDescriptor,
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            request.sortOrder = .userDefault
            var result: [PhoneContact] = []
            try? store.enumerateContacts(with: request) { contact, _ in
                var numbers = contact.phoneNumbers.map { labeled in
                    PhoneContact.Number(label: Self.label(labeled.label), value: labeled.value.stringValue)
                }
                for im in contact.instantMessageAddresses where im.value.service.lowercased() == "sip" {
                    numbers.append(.init(label: "SIP", value: im.value.username))
                }
                guard !numbers.isEmpty else { return }
                var name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
                if name.isEmpty { name = contact.organizationName }
                if name.isEmpty { name = numbers[0].value }
                result.append(PhoneContact(id: contact.identifier, name: name, organization: contact.organizationName,
                                           numbers: numbers, thumbnail: contact.thumbnailImageData))
            }
            DispatchQueue.main.async {
                self.contacts = result
                var index: [String: (PhoneContact, String)] = [:]
                for contact in result {
                    for number in contact.numbers {
                        index[PhoneNumber.matchKey(number.value)] = (contact, number.label)
                    }
                }
                self.index = index
            }
        }
    }

    func contact(for number: String) -> PhoneContact? {
        index[PhoneNumber.matchKey(number)]?.0
    }

    func label(for number: String) -> String? {
        index[PhoneNumber.matchKey(number)]?.1
    }

    func name(for number: String) -> String? {
        contact(for: number)?.name
    }

    func search(_ text: String, limit: Int = 4) -> [(PhoneContact, PhoneContact.Number)] {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard query.count >= 2 else { return [] }
        let digits = query.filter(\.isNumber)
        var out: [(PhoneContact, PhoneContact.Number)] = []
        for contact in contacts {
            if contact.name.localizedCaseInsensitiveContains(query) {
                out.append((contact, contact.numbers[0]))
            } else if digits.count >= 3, let match = contact.numbers.first(where: { $0.value.filter(\.isNumber).contains(digits) }) {
                out.append((contact, match))
            }
            if out.count >= limit { break }
        }
        return out
    }

    private nonisolated static func label(_ raw: String?) -> String {
        guard let raw else { return "phone" }
        return CNLabeledValue<NSString>.localizedString(forLabel: raw)
    }
}
