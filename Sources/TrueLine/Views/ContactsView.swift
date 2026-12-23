import SwiftUI
import TrueLineKit

struct ContactsView: View {
    @Environment(PhoneModel.self) private var model
    @State private var search = ""
    @State private var searching = false
    @State private var selection: String?
    @AppStorage(Preferences.contactList) private var chosenList = ""

    /// The Mac's contacts, or the own list of the account with this ID.
    private enum Source: Hashable {
        case mac, account(UUID)

        var key: String { if case .account(let id) = self { id.uuidString } else { "" } }
    }

    private var sources: [Source] {
        (model.contacts.lists.usesMac ? [.mac] : []) + model.accounts.filter(\.contactSource.usesOwn).map { .account($0.id) }
    }

    private var source: Source { sources.first { $0.key == chosenList } ?? sources.first ?? .mac }

    private var contacts: [PhoneContact] {
        switch source {
        case .mac: model.contacts.lists.mac.contacts
        case .account(let id): model.contacts.lists.own[id]?.contacts ?? []
        }
    }

    var body: some View {
        Group {
            switch source {
            case .mac: macContacts
            case .account(let id):
                if contacts.isEmpty {
                    ContentUnavailableView {
                        Label("No Contacts Yet", systemImage: "person.crop.circle.badge.plus")
                    } description: {
                        Text("Add people here, or right-click a call or conversation. They're only used for \(model.account(id)?.title ?? "this account").")
                    } actions: {
                        Button("New Contact") { model.addContact(to: id) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    list
                }
            }
        }
        .navigationTitle("Contacts")
        .searchable(text: $search, isPresented: $searching, placement: .toolbar, prompt: "Search Contacts")
        .focusedSceneValue(\.find) { searching = true }
        .onChange(of: model.editedContact?.id) { edited, _ in
            if let edited, contacts.contains(where: { $0.id == edited }) { selection = edited }
        }
        .toolbar {
            if sources.count > 1 {
                ToolbarItem(placement: .principal) {
                    Picker("List", selection: Binding(get: { source }, set: { chosenList = $0.key })) {
                        ForEach(sources, id: \.self) { Text(title(of: $0)).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .help("Whose contacts to show")
                }
            }
            if case .account(let id) = source {
                ToolbarItem {
                    Button { model.addContact(to: id) } label: { Label("New Contact", systemImage: "plus") }
                        .help("New Contact")
                }
            }
        }
    }

    private func title(of source: Source) -> String {
        if case .account(let id) = source { model.account(id)?.title ?? "" } else { "Mac Contacts" }
    }

    private var macContacts: some View {
        Group {
            switch model.contacts.access {
            case .notDetermined:
                ContentUnavailableView {
                    Label("See Your Contacts", systemImage: "person.crop.circle.badge.questionmark")
                } description: {
                    Text("TrueLine can show names and photos for callers and let you call anyone in your address book. Your contacts never leave your Mac. To keep a separate list for an account, go to Settings › Accounts.")
                } actions: {
                    Button("Allow Access to Contacts") { model.contacts.requestAccess() }
                        .buttonStyle(.borderedProminent)
                }
            case .denied:
                ContentUnavailableView {
                    Label("Contacts Access Is Off", systemImage: "person.crop.circle.badge.xmark")
                } description: {
                    Text("Turn on Contacts for TrueLine in System Settings › Privacy & Security, or give an account its own list in Settings › Accounts.")
                } actions: {
                    Button("Open Privacy Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!)
                    }
                }
            case .granted: list
            }
        }
    }

    private var list: some View {
        HSplitView {
            List(filtered, selection: $selection) { contact in
                HStack(spacing: 10) {
                    Avatar(name: contact.name, imageData: contact.thumbnail, size: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(contact.name).font(.system(size: 13))
                        if !contact.organization.isEmpty && contact.organization != contact.name {
                            Text(contact.organization).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    // Otherwise the line starts at the avatar's initials.
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                }
                .tag(contact.id)
                .contextMenu {
                    ForEach(contact.numbers) { number in
                        Button("Call \(number.label) \(number.value)") { model.call(number.value, from: contact.accountID) }
                    }
                    if model.canText(contact) {
                        Divider()
                        ForEach(contact.numbers) { number in
                            Button(contact.numbers.count == 1 ? "Send Message" : "Send Message to \(number.label) \(number.value)") {
                                model.startConversation(with: number.value, from: contact.accountID)
                            }
                        }
                    }
                    Divider()
                    if contact.numbers.allSatisfy({ model.isBlocked($0.value) }) {
                        Button("Unblock Contact") {
                            model.changeBlockList { list in contact.numbers.forEach { list.unblock($0.value) } }
                        }
                    } else {
                        Button("Block Contact…") { model.askToBlock(contact.numbers.map(\.value), name: contact.name) }
                    }
                    if contact.accountID != nil {
                        Divider()
                        Button("Edit…") { model.editedContact = contact }
                        Button("Delete Contact…", role: .destructive) { model.askToDelete(contact) }
                    }
                }
            }
            .onDeleteCommand {
                if let contact = contacts.first(where: { $0.id == selection }), contact.accountID != nil { model.askToDelete(contact) }
            }
            .frame(minWidth: 220, idealWidth: 250, maxWidth: 300)
            .overlay {
                if filtered.isEmpty {
                    Text(search.isEmpty ? "No contacts with phone numbers" : "No results")
                        .foregroundStyle(.secondary)
                }
            }

            // Not a Group: the split view would see a new pane for each contact, and reset the widths.
            ZStack {
                if let contact = contacts.first(where: { $0.id == selection }) {
                    ContactCard(contact: contact)
                } else {
                    ContentUnavailableView("No Contact Selected", systemImage: "person.crop.circle")
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var filtered: [PhoneContact] {
        guard !search.isEmpty else { return contacts }
        let digits = search.filter(\.isNumber)
        return contacts.filter { contact in
            contact.name.localizedCaseInsensitiveContains(search)
                || contact.organization.localizedCaseInsensitiveContains(search)
                || (digits.count >= 3 && contact.numbers.contains { $0.value.filter(\.isNumber).contains(digits) })
        }
    }
}

private struct ContactCard: View {
    @Environment(PhoneModel.self) private var model
    var contact: PhoneContact

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Avatar(name: contact.name, imageData: contact.thumbnail, size: 88)
                    .padding(.top, 32)
                VStack(spacing: 2) {
                    Text(contact.name).font(.system(size: 22, weight: .semibold))
                    if !contact.organization.isEmpty && contact.organization != contact.name {
                        Text(contact.organization).foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 0) {
                    ForEach(contact.numbers) { number in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(model.isBlocked(number.value) ? "\(number.label) · Blocked" : number.label).font(.system(size: 11)).foregroundStyle(.secondary)
                                Text(number.value).font(.system(size: 14)).textSelection(.enabled)
                            }
                            Spacer()
                            if model.canText(contact) {
                                RowIconButton(symbol: "message.fill", help: "Message") {
                                    model.startConversation(with: number.value, from: contact.accountID)
                                }
                            }
                            RowIconButton(symbol: "phone.fill", help: "Call", tint: .callGreen) {
                                model.call(number.value, from: contact.accountID)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        if number.id != contact.numbers.last?.id { Divider().padding(.leading, 14) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                .frame(maxWidth: 420)
                .padding(.horizontal, 24)
                if contact.accountID != nil {
                    Button("Edit Contact") { model.editedContact = contact }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}
