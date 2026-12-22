import SwiftUI
import TrueLineKit

struct KeypadView: View {
    @Environment(PhoneModel.self) private var model
    @FocusState private var fieldFocused: Bool
    @State private var accountID: UUID?
    /// The number as the keys on screen left it.
    @State private var clicked = ""

    private let keys: [(String, String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", ""), ("0", "+"), ("#", ""),
    ]

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(spacing: 16) {
                if model.accounts.count > 1 { accountPicker }

                VStack(spacing: 4) {
                    TextField("Enter a number or name", text: $model.dialText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 30, weight: .light, design: .rounded))
                        .multilineTextAlignment(.center)
                        .focused($fieldFocused)
                        .onSubmit { placeCall() }
                        .frame(height: 40)
                    matchLine
                }
                .padding(.horizontal, 8)

                // They push the keys down, so not while someone is clicking those.
                if model.dialText != clicked {
                    CallSuggestions(query: model.dialText) { model.call($0, from: selectedAccount?.id) }
                }

                LazyVGrid(columns: Array(repeating: GridItem(.fixed(76), spacing: 18), count: 3), spacing: 14) {
                    ForEach(keys, id: \.0) { key in
                        KeypadKey(digit: key.0, letters: key.1) { append(key.0) } longPress: {
                            if key.0 == "0" { append("+") }
                        }
                    }
                }

                HStack(spacing: 34) {
                    Button {
                        model.startConversation(with: model.dialText)
                    } label: {
                        Image(systemName: "message.fill")
                            .font(.system(size: 18))
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.dialText.isEmpty || model.messagingAccounts.isEmpty)
                    .opacity(model.dialText.isEmpty ? 0.35 : 1)
                    .help("Send a message")

                    BigCallButton(kind: .call, size: 64) { placeCall() }
                        .help("Call (Return)")

                    Button {
                        if !model.dialText.isEmpty { model.dialText.removeLast() }
                        clicked = model.dialText
                    } label: {
                        Image(systemName: "delete.left.fill")
                            .font(.system(size: 18))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .opacity(model.dialText.isEmpty ? 0 : 1)
                    .help("Delete")
                }
                .padding(.top, 4)

                voicemailButton
            }
            .frame(maxWidth: 340)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Keypad")
        .focusOnAppear($fieldFocused)
        .onChange(of: model.dialFocusToken) { fieldFocused = true }
    }

    private var accountPicker: some View {
        Menu {
            ForEach(model.accounts.filter(\.isEnabled)) { account in
                Button {
                    accountID = account.id
                } label: {
                    if account.id == selectedAccount?.id { Label(account.title, systemImage: "checkmark") } else { Text(account.title) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                StatusDot(state: selectedAccount.flatMap { model.registration[$0.id] })
                Text("Calling from \(selectedAccount?.title ?? "—")")
            }
            .font(.system(size: 12))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var selectedAccount: AccountConfiguration? {
        model.account(accountID) ?? model.defaultAccount
    }

    @ViewBuilder
    private var matchLine: some View {
        let text = model.dialText
        if let contact = model.contacts.contact(for: text), text.filter(\.isNumber).count >= 3 {
            Text("\(contact.name) · \(model.contacts.label(for: text) ?? "phone")")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        } else if text.filter(\.isNumber).count >= 10 {
            Text(PhoneNumber.pretty(text))
                .font(.system(size: 13))
                .foregroundStyle(.tertiary)
        } else {
            Text(" ").font(.system(size: 13))
        }
    }

    @ViewBuilder
    private var voicemailButton: some View {
        if let account = selectedAccount {
            let status = model.voicemail[account.id]
            let count = status?.newCount ?? 0
            Button {
                model.callVoicemail(accountID: account.id)
            } label: {
                Label(count > 0 ? "Voicemail (\(count) new)" : "Voicemail", systemImage: "recordingtape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(count > 0 ? Color.accentColor : .secondary)
            .opacity(account.voicemailNumber.isEmpty && status == nil ? 0 : 1)
        }
    }

    private func append(_ digit: String) {
        model.dialText += digit
        clicked = model.dialText
        fieldFocused = true
    }

    private func placeCall() {
        let text = model.dialText
        if text.isEmpty {
            // Redial the last outgoing number, like a desk phone.
            if let last = model.history.first(where: { $0.direction == .outgoing }) { model.dialText = last.remoteUser }
            return
        }
        let person = Suggestion.toCall(text.trimmingCharacters(in: .whitespaces), from: model.callSuggestions(for: text))
        model.call(person?.number ?? text, from: selectedAccount?.id)
    }
}

/// People to call: those you were in touch with lately, then your other contacts.
private struct CallSuggestions: View {
    @Environment(PhoneModel.self) private var model
    var query: String
    var call: (String) -> Void

    var body: some View {
        let people = model.callSuggestions(for: query)
        let toCall = Suggestion.toCall(query.trimmingCharacters(in: .whitespaces), from: people)?.id
        if !people.isEmpty {
            VStack(spacing: 2) { ForEach(people) { row($0, isNext: $0.id == toCall) } }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
        }
    }

    /// `isNext` marks the one Return calls.
    private func row(_ person: Suggestion, isNext: Bool) -> some View {
        Button {
            call(person.number)
        } label: {
            HStack(spacing: 10) {
                Avatar(name: person.avatarName, imageData: person.image, size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text(person.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(person.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "phone.fill").foregroundStyle(Color.callGreen).font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(SuggestionButtonStyle())
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(isNext ? 0.09 : 0)))
    }
}

private struct SuggestionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.0001)))
    }
}

struct KeypadKey: View {
    var digit: String
    var letters: String
    var size: CGFloat = 72
    var action: () -> Void
    var longPress: (() -> Void)? = nil
    @State private var hovering = false
    @State private var pressed = false

    var body: some View {
        VStack(spacing: -2) {
            Text(digit)
                .font(.system(size: digit == "*" ? size * 0.5 : size * 0.4, weight: .light, design: .rounded))
                .offset(y: digit == "*" ? size * 0.06 : 0)
            Text(letters.isEmpty ? " " : letters)
                .font(.system(size: size * 0.125, weight: .semibold))
                .tracking(1.5)
                .foregroundStyle(.secondary)
        }
        .frame(width: size, height: size)
        .background(Circle().fill(Color.primary.opacity(pressed ? 0.22 : (hovering ? 0.12 : 0.07))))
        .contentShape(Circle())
        .onHover { hovering = $0 }
        .onTapGesture {
            flash()
            action()
        }
        .onLongPressGesture(minimumDuration: 0.5) {
            if let longPress {
                flash()
                longPress()
            } else {
                action()
            }
        }
        .accessibilityElement()
        .accessibilityLabel(digit)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }

    private func flash() {
        withAnimation(.easeOut(duration: 0.05)) { pressed = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.easeOut(duration: 0.2)) { pressed = false }
        }
    }
}
