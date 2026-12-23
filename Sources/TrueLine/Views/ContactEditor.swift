import SwiftUI
import TrueLineKit

/// Adds someone to an account's own list, or changes them.
struct ContactEditor: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var contact: PhoneContact
    @State private var rows: [Row]
    @FocusState private var nameFocused: Bool

    private struct Row: Identifiable {
        let id = UUID()
        var number: PhoneContact.Number
    }

    private static let labels = ["phone", "mobile", "work", "home", "extension", "other"]

    init(contact: PhoneContact) {
        _contact = State(initialValue: contact)
        let numbers = contact.numbers.isEmpty ? [Self.blank] : contact.numbers
        _rows = State(initialValue: numbers.map { Row(number: $0) })
    }

    var body: some View {
        let isNew = !model.contacts.lists.allOwn.contains { $0.id == contact.id }
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $contact.name, prompt: Text("First and last name"))
                        .focused($nameFocused)
                    TextField("Company", text: $contact.organization, prompt: Text("Optional"))
                } header: {
                    Text(isNew ? "New Contact" : "Edit Contact")
                } footer: {
                    if let account = model.account(contact.accountID) {
                        Text("Kept in TrueLine, for \(account.title) only.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Section("Numbers") {
                    ForEach($rows) { $row in
                        HStack {
                            Picker("Kind", selection: $row.number.label) {
                                ForEach(Self.labels.contains(row.number.label) ? Self.labels : [row.number.label] + Self.labels, id: \.self) { Text($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            TextField("Number", text: $row.number.value, prompt: Text("Number or username"))
                                .labelsHidden()
                            Button { rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .disabled(rows.count == 1)
                                .help("Remove this number")
                                .accessibilityLabel("Remove this number")
                        }
                    }
                    Button("Add Number") { rows.append(Row(number: Self.blank)) }
                        .buttonStyle(.link)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    if let edited { model.contacts.save(edited) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(edited == nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 420, height: min(300 + CGFloat(rows.count) * 38, 560))
        .focusOnAppear($nameFocused)
    }

    private static var blank: PhoneContact.Number { .init(label: labels[0], value: "") }

    private var edited: PhoneContact? {
        var edited = contact
        edited.numbers = rows.map(\.number)
        return edited.cleaned
    }
}
