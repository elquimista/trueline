@preconcurrency import Contacts
import Foundation
import Observation
import TrueLineKit

/// The Mac's contacts, which are only read, and the lists that accounts keep here.
@MainActor
@Observable
final class ContactsStore {
    enum Access { case notDetermined, granted, denied }

    private(set) var access: Access
    private(set) var lists = ContactLists()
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
                self.lists.mac = ContactIndex(result)
            }
        }
    }

    // MARK: - Accounts and their own lists

    /// Which lists the accounts use.
    func use(_ accounts: [AccountConfiguration]) { lists.accounts = accounts.map { ($0.id, $0.contactSource) } }

    func loadOwn() {
        var loaded = ContactLists(own: Storage.load([PhoneContact].self, from: "contacts.json") ?? [])
        (loaded.mac, loaded.accounts) = (lists.mac, lists.accounts)
        lists = loaded
    }

    func save(_ contact: PhoneContact) { change { $0.save(contact) } }
    func delete(_ contact: PhoneContact) { change { $0.delete(contact) } }
    func deleteOwn(of account: UUID) { change { $0.deleteOwn(of: account) } }

    private func change(_ change: (inout ContactLists) -> Void) {
        change(&lists)
        Storage.save(lists.allOwn, to: "contacts.json")
    }

    // MARK: - Finding people

    /// Without an account, this goes by the lists of all of them.
    func contact(for number: String, account: UUID?) -> PhoneContact? { lists.find(number, account: account)?.contact }
    func label(for number: String, account: UUID?) -> String? { lists.find(number, account: account)?.number.label }
    func name(for number: String, account: UUID?) -> String? { contact(for: number, account: account)?.name }

    private nonisolated static func label(_ raw: String?) -> String {
        guard let raw else { return "phone" }
        return CNLabeledValue<NSString>.localizedString(forLabel: raw)
    }
}
