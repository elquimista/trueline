import SwiftUI
import TrueLineKit

struct MessagesView: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HSplitView {
            ConversationList()
                .frame(minWidth: 220, idealWidth: 260, maxWidth: 300)
            // Not a Group: the split view would see a new pane for each conversation, and reset the widths.
            ZStack {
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
    @State private var searchFocus = 0
    @State private var deleting: Conversation?

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(spacing: 0) {
            SearchField(text: $search, focus: searchFocus)
                .padding(10)
            if query.isEmpty { conversations } else { results(model.searchMessages(query)) }
        }
        .focusedSceneValue(\.find) { searchFocus += 1 }
        .onChange(of: query) {
            // Keep the message they opened marked while it still matches.
            guard let found = model.foundMessage else { return }
            let matches = !query.isEmpty && model.messages.contains { $0.id == found.id && MessageSearch.contains(query, in: $0.text) }
            model.foundMessage = matches ? .init(id: found.id, query: query) : nil
        }
        .onDisappear { model.foundMessage = nil }
        .alert("Delete this conversation?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { conversation in
            Button("Delete", role: .destructive) { model.deleteConversation(conversation.id) }
            Button("Cancel", role: .cancel) {}
        } message: { conversation in
            Text("All messages with \(model.displayName(for: conversation)) will be deleted from this Mac. You can't undo this.")
        }
    }

    private var conversations: some View {
        List(selection: Binding(get: { model.selectedConversation }, set: { key in
            model.selectedConversation = key
            if key != nil { model.composingNewMessage = false }
        })) {
            ForEach(model.conversations) { conversation in
                ConversationRow(conversation: conversation)
                    .tag(conversation.id)
                    .contextMenu { menu(for: conversation) }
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

    private enum Result: Hashable {
        case conversation(String)
        case message(UUID)
    }

    private func results(_ found: MessageSearch) -> some View {
        List(selection: Binding(get: {
            model.foundMessage.map { .message($0.id) } ?? model.selectedConversation.map { .conversation($0) }
        }, set: { (result: Result?) in
            switch result {
            case .conversation(let key):
                model.composingNewMessage = false
                model.selectedConversation = key
                model.foundMessage = nil
            case .message(let id):
                if let message = found.messages.first(where: { $0.id == id }) { model.show(message, foundWith: query) }
            case nil: break // The selected row stopped matching. Leave the conversation open.
            }
        })) {
            if !found.conversations.isEmpty {
                Section("Conversations") {
                    ForEach(found.conversations) { conversation in
                        ConversationRow(conversation: conversation)
                            .tag(Result.conversation(conversation.id))
                            .contextMenu { menu(for: conversation) }
                    }
                }
            }
            if !found.messages.isEmpty {
                Section(title(for: found)) {
                    ForEach(found.messages) { message in
                        if let conversation = found.conversationsByKey[message.conversationKey] {
                            ConversationRow(conversation: conversation, found: message, query: query)
                                .tag(Result.message(message.id))
                        }
                    }
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
        .overlay {
            if found.isEmpty { Text("No results").foregroundStyle(.secondary) }
        }
    }

    private func title(for found: MessageSearch) -> String {
        if found.messageCount > found.messages.count {
            return "Latest \(found.messages.count) of \(found.messageCount.formatted()) messages"
        }
        return found.messageCount == 1 ? "1 message" : "\(found.messageCount) messages"
    }

    @ViewBuilder
    private func menu(for conversation: Conversation) -> some View {
        if conversation.unreadCount > 0 {
            Button("Mark as Read") { model.markRead(conversation.id) }
        } else if conversation.hasReceived {
            Button("Mark as Unread") { model.markUnread(conversation.id) }
        }
        Button("Call") { model.call(conversation.peer, from: conversation.accountID) }
        if let contact = model.newContact(for: conversation.peer, name: conversation.peerName, account: conversation.accountID) {
            Button("Add to Contacts…") { model.editedContact = contact }
        }
        Divider()
        if BlockList.canBlock(conversation.peer) {
            Button("Block Person…") { model.askToBlock([conversation.peer], name: model.displayName(for: conversation)) }
        }
        Button("Delete Conversation…", role: .destructive) { deleting = conversation }
    }
}

private struct ConversationRow: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.backgroundProminence) private var prominence
    var conversation: Conversation
    /// The message to show instead of the last one, and what it was found with.
    var found: ChatMessage?
    var query = ""

    var body: some View {
        let contact = model.contacts.contact(for: conversation.peer, account: conversation.accountID)
        let isUnread = found == nil && conversation.unreadCount > 0
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(isUnread ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 14)
                .padding(.trailing, -4)
            Avatar(name: model.personName(for: conversation) ?? "", imageData: contact?.thumbnail, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(model.displayName(for: conversation))
                        .font(.system(size: 13, weight: isUnread ? .semibold : .medium))
                        .lineLimit(1)
                    Spacer()
                    Text(Format.relativeDay((found ?? conversation.lastMessage).date))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Text(preview)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            // Otherwise the line starts at the first text in the row, which may be the avatar's initials.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, 4)
    }

    private var preview: AttributedString {
        guard let found else { return AttributedString(lastMessage) }
        let snippet = MessageSearch.snippet(found.text, around: query)
        var text = AttributedString(snippet)
        // On the selected row's own color, yellow would be hard to read.
        MessageText.highlight(query, in: snippet, of: &text,
                              color: prominence == .increased ? .white.opacity(0.3) : .yellow.opacity(0.35),
                              textColor: prominence == .increased ? .white : .primary)
        return found.isOutgoing ? AttributedString("You: ") + text : text
    }

    private var lastMessage: String {
        let message = conversation.lastMessage
        if case .failed = message.status { return "⚠︎ Not delivered: \(message.text)" }
        return message.isOutgoing ? "You: \(message.text)" : message.summary
    }
}

// MARK: - Thread

private struct ThreadView: View {
    @Environment(PhoneModel.self) private var model
    var key: String
    @State private var deleting: ChatMessage?

    var body: some View {
        let messages = model.messages(in: key)
        let lastSent = messages.last(where: \.isOutgoing)?.id
        // Codes expire, so only the latest gets a button.
        let lastCode = messages.suffix(10).last { !$0.isOutgoing && MessageText.code(in: $0.text) != nil }?.id
        let peer = messages.last?.peer ?? ""
        let accountID = messages.last?.accountID
        // Only their own messages say who they are, unless they're a contact.
        let name = model.personName(for: peer, name: messages.last { $0.peerName != nil }?.peerName, account: accountID)
        let contact = model.contacts.contact(for: peer, account: accountID)
        let title = name ?? PhoneNumber.pretty(peer)
        let subtitle = subtitle(peer: peer, title: title, accountID: accountID)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Avatar(name: name ?? "", imageData: contact?.thumbnail, size: 30)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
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
                    LazyVStack(spacing: 0) {
                        ForEach(ThreadRow.rows(for: messages)) { row in
                            if row.showsDate {
                                Text(Format.dayAndTime(row.message.date))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 16)
                                    .padding(.bottom, 8)
                            }
                            Bubble(row: row, showStatus: row.id == lastSent, showCode: row.id == lastCode) { deleting = row.message }
                                .padding(.top, row.showsDate ? 0 : (row.joinsPrevious ? 2 : 9))
                                .id(row.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .onAppear {
                    if let found = model.foundMessage { proxy.scrollTo(found.id, anchor: .center) } else { proxy.scrollTo(messages.last?.id, anchor: .bottom) }
                }
                .onChange(of: model.foundMessage?.id) { _, found in
                    if let found { proxy.scrollTo(found, anchor: .center) }
                }
                .onChange(of: model.newestMessage(in: key)) { _, newest in
                    // Don't pull them away from a message they looked up, unless they answer.
                    guard model.foundMessage == nil || messages.last(where: { $0.id == newest })?.isOutgoing == true else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(newest, anchor: newest == messages.last?.id ? .bottom : .center) }
                    model.markReadIfViewing(key)
                }
            }

            Divider()
            Composer(placeholder: "Message", draft: key) { text in
                if model.sendMessage(text, to: peer, accountID: accountID) { model.drafts[key] = "" }
            }
        }
        .onAppearOrReturn { model.markReadIfViewing(key) }
        .alert("Delete this message?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { message in
            Button("Delete", role: .destructive) { model.deleteMessage(message) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It will be deleted from this Mac only. You can't undo this.")
        }
    }

    /// Their number, unless that's already the title, and the account when there's a choice.
    private func subtitle(peer: String, title: String, accountID: UUID?) -> String {
        let number = PhoneNumber.pretty(peer)
        var parts = number == title ? [] : [number]
        if model.messagingAccounts.count > 1, let account = model.account(accountID) { parts.append("via \(account.title)") }
        return parts.joined(separator: " · ")
    }
}

private struct Bubble: View {
    @Environment(PhoneModel.self) private var model
    var row: ThreadRow
    var showStatus: Bool
    var showCode: Bool
    var onDelete: () -> Void

    private var message: ChatMessage { row.message }

    var body: some View {
        let code = message.isOutgoing ? nil : MessageText.code(in: message.text)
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
                content
                    .foregroundStyle(message.isOutgoing ? .white : .primary)
                    .tint(message.isOutgoing ? .white : .accentColor)
                    .environment(\.openURL, OpenURLAction(handler: open))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        shape
                            .fill(message.isOutgoing ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.09)))
                    )
                    .opacity(message.status == .sending ? 0.7 : 1)
                    .help(message.date.formatted(date: .abbreviated, time: .shortened))
                    .contextMenu {
                        if !message.text.isEmpty { Button("Copy") { copy(message.text) } }
                        if let code { Button("Copy \(code)") { copy(code) } }
                        if isWaiting { Button("Don't Send") { model.takeBack(message) } }
                        Divider()
                        Button("Delete Message…", role: .destructive, action: onDelete)
                    }
                if !message.isOutgoing { Spacer(minLength: 60) }
            }
            if showCode, let code {
                CopyCodeButton(code: code) { copy(code) }
                    .padding(.top, 3)
            }
            if showStatus {
                statusLabel
                    .font(.system(size: 10.5))
                    .padding(.horizontal, 6)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !message.text.isEmpty {
                Text(text)
                    .font(.system(size: 13.5))
                    .textSelection(.enabled)
            }
            if let note = message.attachmentNote {
                Label("\(note) (can't be shown yet)", systemImage: attachmentSymbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var attachmentSymbol: String {
        switch message.attachments?.first {
        case .picture: "photo"
        case .video: "video"
        case .audio: "waveform"
        case .file, nil: "doc"
        }
    }

    private var text: AttributedString {
        var text = MessageText.attributed(message.text)
        if let found = model.foundMessage, found.id == message.id {
            MessageText.highlight(found.query, in: message.text, of: &text, color: Color(nsColor: .findHighlightColor), textColor: .black)
        }
        return text
    }

    private var isWaiting: Bool { model.waitingMessages.contains(message.id) }

    /// Messages in a group have tighter corners where they meet.
    private var shape: UnevenRoundedRectangle {
        let top: CGFloat = row.joinsPrevious ? 5 : 17, bottom: CGFloat = row.joinsNext ? 5 : 17
        return message.isOutgoing
            ? UnevenRoundedRectangle(topLeadingRadius: 17, bottomLeadingRadius: 17, bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
            : UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: 17, topTrailingRadius: 17, style: .continuous)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func open(_ url: URL) -> OpenURLAction.Result {
        guard url.scheme == MessageText.phoneScheme else { return .systemAction }
        // Asking first blocks, so let the click finish.
        DispatchQueue.main.async { model.openPhoneLink(url.absoluteString, from: message.accountID) }
        return .handled
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch message.status {
        case .sending where isWaiting:
            Text("Will be sent when you're back online").foregroundStyle(.secondary)
        case .sending: Text("Sending…").foregroundStyle(.secondary)
        case .sent: Text("Sent").foregroundStyle(.secondary)
        case .failed(let reason):
            Text("Not Delivered — \(reason)").foregroundStyle(Color.callRed)
        case .received: EmptyView()
        }
    }
}

private struct CopyCodeButton: View {
    var code: String
    var copy: () -> Void
    @State private var copied = false

    var body: some View {
        Button {
            copy()
            copied = true
        } label: {
            Label(copied ? "Copied" : "Copy \(code)", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .controlSize(.small)
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            copied = false
        }
    }
}

// MARK: - New message

private struct NewMessageView: View {
    @Environment(PhoneModel.self) private var model
    @FocusState private var toFocused: Bool
    @State private var notFound = false

    var body: some View {
        let isChosen = model.drafts.isRecipientChosen
        let typed = model.newMessageRecipient
        let found = isChosen ? ([], []) : suggestions
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("To:").foregroundStyle(.secondary)
                if isChosen {
                    recipient
                    Spacer(minLength: 0)
                } else {
                    // As it goes away, the field must not put back what was typed.
                    TextField("Name or number", text: Binding(get: { model.newMessageRecipient }, set: {
                        if !model.drafts.isRecipientChosen, $0 != model.newMessageRecipient { model.newMessageRecipient = $0 }
                    }))
                        .textFieldStyle(.plain)
                        .focused($toFocused)
                        .onSubmit { chooseTyped() }
                        .onKeyPress(.tab, phases: .down) { press in
                            // Tab would go to the suggestions first, where there's nothing to type in.
                            guard press.modifiers.isEmpty, !typed.isEmpty else { return .ignored }
                            chooseTyped()
                            return .handled
                        }
                        .focusOnAppear($toFocused)
                }
                if model.messagingAccounts.count > 1 {
                    Picker("From", selection: Binding(get: { accountID }, set: { model.newMessageAccountID = $0 })) {
                        ForEach(model.messagingAccounts) { Text($0.title).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .font(.system(size: 13))
            .frame(minHeight: 20)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()

            if notFound {
                Text(Suggestion.notFound(typed))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.callRed)
                    .padding(.top, 14)
            }
            RecipientSuggestions(recent: found.0, contacts: found.1, highlighted: Suggestion.toCall(typed, from: found.0 + found.1)?.id) {
                choose($0.number, account: $0.accountID)
            }
            Divider()
            // Going on to the message settles who it's for, so that they can see it before they send it.
            Composer(placeholder: "Message", draft: Drafts.newMessage, takesFocus: isChosen, onFocus: { chooseTyped() }) { text in
                guard chooseTyped(), model.sendMessage(text, to: model.newMessageRecipient, accountID: accountID) else { return }
                model.composingNewMessage = false
                model.drafts.clearNewMessage()
            }
        }
        .onChange(of: typed) { notFound = false }
    }

    /// Who it's for, once that's settled.
    private var recipient: some View {
        let number = PhoneNumber.pretty(model.newMessageRecipient)
        let name = model.personName(for: model.newMessageRecipient, name: nil, account: accountID)
        return HStack(spacing: 6) {
            Text(name ?? number).lineLimit(1)
            if name != nil { Text(number).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }
            Button { model.newMessageRecipient = "" } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Choose someone else")
            .accessibilityLabel("Choose someone else")
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
    }

    private var accountID: UUID? {
        (model.messagingAccounts.first { $0.id == model.newMessageAccountID } ?? model.messagingAccounts.first)?.id
    }

    private var suggestions: ([Suggestion], [Suggestion]) {
        let typed = model.newMessageRecipient
        let accounts = model.accountsToSearch(first: accountID).filter { id in model.messagingAccounts.contains { $0.id == id } }
        return model.suggestions(for: typed, recent: 4, contacts: 6, accounts: accounts)
    }

    /// Settles on who was typed, if anyone. False if there's nobody to write to.
    @discardableResult
    private func chooseTyped() -> Bool {
        guard !model.drafts.isRecipientChosen else { return true }
        let typed = model.newMessageRecipient
        guard !typed.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let found = suggestions, people = found.0 + found.1
        guard let number = Suggestion.number(for: typed, from: people) else {
            notFound = true
            return false
        }
        choose(number, account: Suggestion.toCall(typed, from: people)?.accountID)
        return true
    }

    /// `account` is the one that knows them, if any.
    private func choose(_ number: String, account: UUID?) {
        model.drafts.choose(number)
        if model.messagingAccounts.contains(where: { $0.id == account }) { model.newMessageAccountID = account }
    }
}

/// People to write to: those you were in touch with lately, then your other contacts.
private struct RecipientSuggestions: View {
    var recent: [Suggestion]
    var contacts: [Suggestion]
    /// The one Return chooses.
    var highlighted: Suggestion.ID?
    var choose: (Suggestion) -> Void

    var body: some View {
        if recent.isEmpty && contacts.isEmpty {
            Spacer()
        } else {
            List {
                if !recent.isEmpty { Section("Recent") { ForEach(recent, content: row) } }
                if !contacts.isEmpty { Section("Contacts") { ForEach(contacts, content: row) } }
            }
            .listStyle(.inset(alternatesRowBackgrounds: false))
        }
    }

    private func row(_ person: Suggestion) -> some View {
        Button {
            choose(person)
        } label: {
            HStack(spacing: 10) {
                Avatar(name: person.avatarName, imageData: person.image, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(person.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(person.detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(person.id == highlighted ? 0.09 : 0)).padding(.horizontal, 10))
        .listRowSeparator(person.id == highlighted ? .hidden : .automatic, edges: .bottom)
        .accessibilityAddTraits(person.id == highlighted ? .isSelected : [])
    }
}

// MARK: - Composer

struct Composer: View {
    @Environment(PhoneModel.self) private var model
    var placeholder: String
    /// Where the text is kept until it has been sent.
    var draft: String
    /// Put the cursor here when it appears.
    var takesFocus = true
    var onFocus: () -> Void = {}
    var onSend: (String) -> Void
    @FocusState private var focused: Bool

    private var text: String { model.drafts[draft] }

    var body: some View {
        @Bindable var model = model
        HStack(alignment: .bottom, spacing: 8) {
            TextField(placeholder, text: $model.drafts[draft], axis: .vertical)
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
        .focusOnAppear($focused, when: takesFocus, then: continueDraft)
        .onChange(of: focused) { if focused { onFocus() } }
    }

    /// Focusing a text field selects everything in it, so the next key would replace the draft.
    private func continueDraft() {
        let text = text
        guard !text.isEmpty else { return }
        DispatchQueue.main.async {
            let editor = NSApp.windows.lazy.compactMap { $0.firstResponder as? NSTextView }.first { $0.string == text }
            editor?.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard canSend else { return }
        onSend(text)
        focused = true
    }
}
