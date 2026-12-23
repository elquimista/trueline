import SwiftUI
import TrueLineKit

struct ContactsView: View {
    @Environment(PhoneModel.self) private var model
    @State private var search = ""
    @State private var searching = false
    @State private var selection: String?

    var body: some View {
        Group {
            switch model.contacts.access {
            case .notDetermined:
                ContentUnavailableView {
                    Label("See Your Contacts", systemImage: "person.crop.circle.badge.questionmark")
                } description: {
                    Text("TrueLine can show names and photos for callers and let you call anyone in your address book. Your contacts never leave your Mac.")
                } actions: {
                    Button("Allow Access to Contacts") { model.contacts.requestAccess() }
                        .buttonStyle(.borderedProminent)
                }
            case .denied:
                ContentUnavailableView {
                    Label("Contacts Access Is Off", systemImage: "person.crop.circle.badge.xmark")
                } description: {
                    Text("Turn on Contacts for TrueLine in System Settings › Privacy & Security.")
                } actions: {
                    Button("Open Privacy Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!)
                    }
                }
            case .granted:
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
                                Button("Call \(number.label) \(number.value)") { model.call(number.value) }
                            }
                            if !model.messagingAccounts.isEmpty {
                                Divider()
                                ForEach(contact.numbers) { number in
                                    Button(contact.numbers.count == 1 ? "Send Message" : "Send Message to \(number.label) \(number.value)") {
                                        model.startConversation(with: number.value)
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
                        }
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
                        if let contact = model.contacts.contacts.first(where: { $0.id == selection }) {
                            ContactCard(contact: contact)
                        } else {
                            ContentUnavailableView("No Contact Selected", systemImage: "person.crop.circle")
                        }
                    }
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .navigationTitle("Contacts")
        .searchable(text: $search, isPresented: $searching, placement: .toolbar, prompt: "Search Contacts")
        .focusedSceneValue(\.find) { searching = true }
    }

    private var filtered: [PhoneContact] {
        guard !search.isEmpty else { return model.contacts.contacts }
        let digits = search.filter(\.isNumber)
        return model.contacts.contacts.filter { contact in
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
                            if !model.messagingAccounts.isEmpty {
                                RowIconButton(symbol: "message.fill", help: "Message") {
                                    model.startConversation(with: number.value)
                                }
                            }
                            RowIconButton(symbol: "phone.fill", help: "Call", tint: .callGreen) {
                                model.call(number.value)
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
            }
            .frame(maxWidth: .infinity)
        }
    }
}
