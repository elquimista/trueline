import SwiftUI
import TrueLineKit

struct MessagesView: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HSplitView {
            ConversationList()
                .frame(minWidth: 220, idealWidth: 260, maxWidth: 300)
            Group {
                if model.composingNewMessage {
                    NewMessageView()
                } else if let key = model.selectedConversation, model.conversations.contains(where: { $0.id == key }) {
                    ThreadView(key: key).id(key)
                } else if model.messagingAccounts.isEmpty {
                    ContentUnavailableView("Messaging Is Off", systemImage: "message",
                                           description: Text("Turn on messaging for an account in Settings."))
                } else {
                    ContentUnavailableView {
                        Label("No Conversation Selected", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Choose a conversation or start a new one.")
                    } actions: {
                        Button("New Message") { model.startConversation(with: "") }
                    }
                }
            }
            .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Messages")
        .onAppear {
            // Like Messages: open the latest conversation rather than an empty pane.
            if model.selectedConversation == nil && !model.composingNewMessage {
                model.selectedConversation = model.conversations.first?.id
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    model.startConversation(with: "")
                } label: {
                    Label("New Message", systemImage: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.messagingAccounts.isEmpty)
                .help("New Message (⇧⌘N)")
            }
        }
    }
}

// MARK: - Conversation list

private struct ConversationList: View {
    @Environment(PhoneModel.self) private var model
    @State private var search = ""

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            TextField("Search", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List(selection: Binding(get: { model.selectedConversation }, set: { key in
                model.selectedConversation = key
                if key != nil { model.composingNewMessage = false }
            })) {
                ForEach(filtered) { conversation in
                    ConversationRow(conversation: conversation)
                        .tag(conversation.id)
                        .contextMenu {
                            Button("Call") { model.call(conversation.peer, from: conversation.accountID) }
                            Divider()
                            Button("Delete Conversation", role: .destructive) { model.deleteConversation(conversation.id) }
                        }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: false))
            .overlay {
                if model.conversations.isEmpty {
                    Text("No messages yet")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12))
                }
            }
        }
    }

    private var filtered: [Conversation] {
        guard !search.isEmpty else { return model.conversations }
        return model.conversations.filter {
            model.displayName(for: $0.peer, name: $0.peerName).localizedCaseInsensitiveContains(search)
                || $0.peer.contains(search)
                || $0.lastMessage.text.localizedCaseInsensitiveContains(search)
        }
    }
}

private struct ConversationRow: View {
    @Environment(PhoneModel.self) private var model
    var conversation: Conversation

    var body: some View {
        let contact = model.contacts.contact(for: conversation.peer)
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(conversation.unreadCount > 0 ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 14)
                .padding(.trailing, -4)
            Avatar(name: contact?.name ?? conversation.peerName ?? "", imageData: contact?.thumbnail, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(model.displayName(for: conversation.peer, name: conversation.peerName))
                        .font(.system(size: 13, weight: conversation.unreadCount > 0 ? .semibold : .medium))
                        .lineLimit(1)
                    Spacer()
                    Text(Format.relativeDay(conversation.lastMessage.date))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Text(preview)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    private var preview: String {
        let message = conversation.lastMessage
        if case .failed = message.status { return "⚠︎ Not delivered: \(message.text)" }
        return message.isOutgoing ? "You: \(message.text)" : message.text
    }
}

// MARK: - Thread

private struct ThreadView: View {
    @Environment(PhoneModel.self) private var model
    var key: String

    var body: some View {
        let messages = model.messages(in: key)
        let peer = messages.last?.peer ?? ""
        let accountID = messages.last?.accountID
        let contact = model.contacts.contact(for: peer)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Avatar(name: contact?.name ?? messages.last?.peerName ?? "", imageData: contact?.thumbnail, size: 30)
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.displayName(for: peer, name: messages.last?.peerName))
                        .font(.system(size: 13, weight: .semibold))
                    Text(subtitle(peer: peer, accountID: accountID))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.call(peer, from: accountID)
                } label: {
                    Label("Call", systemImage: "phone.fill")
                }
                .help("Call \(PhoneNumber.pretty(peer))")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                            if index == 0 || message.date.timeIntervalSince(messages[index - 1].date) > 1800 {
                                Text(message.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 12)
                                    .padding(.bottom, 4)
                            }
                            Bubble(message: message, showStatus: message.isOutgoing && index == messages.lastIndex(where: \.isOutgoing))
                                .id(message.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .onAppear { proxy.scrollTo(messages.last?.id, anchor: .bottom) }
                .onChange(of: messages.count) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(messages.last?.id, anchor: .bottom) }
                    model.markReadIfViewing(key)
                }
            }

            Divider()
            Composer(placeholder: "Message") { text in
                model.sendMessage(text, to: peer, accountID: accountID)
            }
        }
        .onAppear { model.markReadIfViewing(key) }
        // Texts that arrived while the user was elsewhere are read when they come back to them.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.markReadIfViewing(key)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
            model.markReadIfViewing(key)
        }
    }

    private func subtitle(peer: String, accountID: UUID?) -> String {
        var parts = [PhoneNumber.pretty(peer)]
        if model.messagingAccounts.count > 1, let account = model.account(accountID) { parts.append("via \(account.title)") }
        return parts.joined(separator: " · ")
    }
}

private struct Bubble: View {
    @Environment(PhoneModel.self) private var model
    var message: ChatMessage
    var showStatus: Bool

    var body: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 3) {
            HStack(alignment: .bottom, spacing: 6) {
                if message.isOutgoing { Spacer(minLength: 60) }
                if case .failed = message.status {
                    Button { model.retry(message) } label: {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.callRed)
                    }
                    .buttonStyle(.plain)
                    .help("Not delivered. Click to try again.")
                }
                Text(message.text)
                    .font(.system(size: 13.5))
                    .textSelection(.enabled)
                    .foregroundStyle(message.isOutgoing ? .white : .primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .fill(message.isOutgoing ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.09)))
                    )
                    .opacity(message.status == .sending ? 0.7 : 1)
                    .help(message.date.formatted(date: .abbreviated, time: .shortened))
                    .contextMenu {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.text, forType: .string)
                        }
                    }
                if !message.isOutgoing { Spacer(minLength: 60) }
            }
            if showStatus {
                statusLabel
                    .font(.system(size: 10.5))
                    .padding(.horizontal, 6)
            }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch message.status {
        case .sending: Text("Sending…").foregroundStyle(.secondary)
        case .sent: Text("Sent").foregroundStyle(.secondary)
        case .failed(let reason):
            Text("Not Delivered — \(reason)").foregroundStyle(Color.callRed)
        case .received: EmptyView()
        }
    }
}

// MARK: - New message

private struct NewMessageView: View {
    @Environment(PhoneModel.self) private var model
    @FocusState private var toFocused: Bool
    @State private var accountID: UUID?

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("To:").foregroundStyle(.secondary)
                TextField("Name or number", text: $model.newMessageRecipient)
                    .textFieldStyle(.plain)
                    .focused($toFocused)
                if model.messagingAccounts.count > 1 {
                    Picker("From", selection: Binding(get: { accountID ?? model.messagingAccounts.first?.id },
                                                      set: { accountID = $0 })) {
                        ForEach(model.messagingAccounts) { Text($0.title).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()

            let matches = model.contacts.search(model.newMessageRecipient, limit: 6)
            if !matches.isEmpty && model.contacts.contact(for: model.newMessageRecipient) == nil {
                List(matches, id: \.1.id) { contact, number in
                    Button {
                        model.newMessageRecipient = number.value
                    } label: {
                        HStack {
                            Avatar(name: contact.name, imageData: contact.thumbnail, size: 26)
                            Text(contact.name)
                            Text(number.value).foregroundStyle(.secondary)
                            Spacer()
                            Text(number.label).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            } else {
                Spacer()
            }
            Divider()
            Composer(placeholder: "Message") { text in
                let recipient = model.newMessageRecipient
                guard !recipient.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                model.sendMessage(text, to: recipient, accountID: accountID)
                model.composingNewMessage = false
                model.newMessageRecipient = ""
            }
        }
        .onAppear { toFocused = model.newMessageRecipient.isEmpty }
    }
}

// MARK: - Composer

struct Composer: View {
    var placeholder: String
    var onSend: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(placeholder, text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(send)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help("Send (Return). Option-Return for a new line.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .onAppear { focused = true }
    }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard canSend else { return }
        onSend(text)
        text = ""
        focused = true
    }
}
