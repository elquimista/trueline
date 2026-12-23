import AppKit
import AVFoundation
import Observation
import SwiftUI
import TrueLineKit

/// App state: accounts, live calls, history and messages. Bridges SIP agents to SwiftUI.
@MainActor
@Observable
final class PhoneModel {
    static let shared = PhoneModel()

    enum Section: String, CaseIterable, Identifiable, Hashable {
        case keypad, recents, messages, contacts
        var id: String { rawValue }

        var title: String {
            switch self {
            case .keypad: return "Keypad"
            case .recents: return "Recents"
            case .messages: return "Messages"
            case .contacts: return "Contacts"
            }
        }

        var symbol: String {
            switch self {
            case .keypad: return "circle.grid.3x3.fill"
            case .recents: return "clock.fill"
            case .messages: return "message.fill"
            case .contacts: return "person.crop.circle.fill"
            }
        }
    }

    // MARK: Navigation

    var section: Section = Section(rawValue: UserDefaults.standard.string(forKey: "lastSection") ?? "") ?? .keypad {
        didSet { UserDefaults.standard.set(section.rawValue, forKey: "lastSection") }
    }
    var selectedConversation: String? {
        didSet {
            guard selectedConversation != oldValue else { return }
            keptUnread = nil
            foundMessage = nil
        }
    }
    /// The message opened from a search, and what was searched for.
    struct FoundMessage: Equatable {
        var id: UUID
        var query: String
    }
    var foundMessage: FoundMessage?
    /// The open conversation was marked as unread, so looking at it doesn't count until it's opened again.
    private var keptUnread: String?
    var dialText = ""
    var dialFocusToken = 0
    var composingNewMessage = false
    var newMessageRecipient: String {
        get { drafts.recipient }
        set { drafts.recipient = newValue }
    }
    /// The account to send it from. The first one, unless something else was chosen.
    var newMessageAccountID: UUID?
    /// What has been typed but not sent.
    var drafts = Drafts() {
        didSet { if drafts != oldValue { saveDraftsSoon() } }
    }
    private var draftsSave: DispatchWorkItem?

    // MARK: Accounts

    private(set) var accounts: [AccountConfiguration] = [] {
        didSet { contacts.use(accounts) }
    }
    private(set) var registration: [UUID: RegistrationState] = [:]
    private(set) var voicemail: [UUID: VoicemailStatus] = [:]
    var defaultAccountID: UUID? {
        didSet { UserDefaults.standard.set(defaultAccountID?.uuidString, forKey: Preferences.defaultAccount) }
    }

    // MARK: Calls and messages

    private(set) var calls: [CallInfo] = [] {
        didSet { CallPanelController.shared.update(hasCalls: !calls.isEmpty) }
    }
    private(set) var history: [CallRecord] = [] {
        didSet { cachedNames = nil }
    }
    private(set) var messages: [ChatMessage] = [] {
        didSet { cachedNames = nil }
    }
    @ObservationIgnored private var cachedNames: KnownNames?
    private(set) var blockList = BlockList()
    /// Messages written while offline, which go out once that changes.
    private(set) var waitingMessages = Set<UUID>()
    private(set) var quality: [UUID: CallQuality] = [:]
    private(set) var inputLevel: Float = 0
    /// The microphone is open for a level test in Settings.
    private(set) var isTestingMicrophone = false
    private var microphoneTestWanted = false
    /// The call whose controls are expanded in the call panel.
    var focusedCallID: UUID?

    var doNotDisturb: Bool = UserDefaults.standard.bool(forKey: Preferences.doNotDisturb) {
        didSet {
            UserDefaults.standard.set(doNotDisturb, forKey: Preferences.doNotDisturb)
            refreshBadges()
        }
    }

    private(set) var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    var alert: AppAlert?

    let contacts = ContactsStore()
    /// The contact that's open for editing, which may be a new one.
    var editedContact: PhoneContact?
    let engine = PhoneEngine.shared
    private let ringer = Ringer()
    private var agents: [UUID: SIPAgent] = [:]
    private var pendingMessages: [UUID: UUID] = [:]
    private var recordedCalls = Set<UUID>()
    /// Turned away without ringing.
    private var silencedCalls = Set<UUID>()
    private var statsTimer: Timer?
    private var started = false
    var openMainWindowAction: (() -> Void)?

    struct AppAlert: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        /// Something to do about it, offered next to Cancel.
        var action: Action?

        struct Action {
            var title: String
            var isDestructive = false
            var perform: @MainActor () -> Void
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        Preferences.register()
        applyAudioPreferences()
        accounts = Storage.load([AccountConfiguration].self, from: "accounts.json") ?? []
        history = Storage.load([CallRecord].self, from: "history.json") ?? []
        messages = Storage.load([ChatMessage].self, from: "messages.json") ?? []
        // Anything still "sending" from a previous run never got an answer.
        for i in messages.indices where messages[i].status == .sending {
            messages[i].status = .failed("Not sent")
        }
        contacts.loadOwn()
        blockList = Storage.load(BlockList.self, from: "blocked.json") ?? BlockList()
        drafts = Storage.load(Drafts.self, from: "drafts.json") ?? Drafts()
        defaultAccountID = UserDefaults.standard.string(forKey: Preferences.defaultAccount).flatMap(UUID.init(uuidString:))
        if defaultAccountID == nil || !accounts.contains(where: { $0.id == defaultAccountID }) {
            defaultAccountID = accounts.first?.id
        }
        for account in accounts { startAgent(for: account) }
        if !accounts.isEmpty { requestMicrophoneIfNeeded() }
        refreshBadges()
    }

    /// Unregisters every account; calls `completion` when done (or after a short timeout).
    func shutdown(completion: @escaping () -> Void) {
        saveDrafts()
        let group = DispatchGroup()
        for agent in agents.values {
            group.enter()
            agent.stop { group.leave() }
        }
        agents.removeAll()
        group.notify(queue: .main, execute: completion)
    }

    func applyAudioPreferences() {
        let defaults = UserDefaults.standard
        let order = (defaults.stringArray(forKey: Preferences.codecOrder) ?? []).compactMap(TrueLineKit.AudioCodec.init(rawValue:))
        let disabled = Set((defaults.stringArray(forKey: Preferences.disabledCodecs) ?? []).compactMap(TrueLineKit.AudioCodec.init(rawValue:)))
        var codecs = order + TrueLineKit.AudioCodec.allCases.filter { !order.contains($0) }
        codecs.removeAll { disabled.contains($0) }
        engine.codecs = codecs
        engine.media.setVoiceProcessing(defaults.bool(forKey: Preferences.voiceProcessing))
        engine.media.setDevices(input: defaults.string(forKey: Preferences.inputDevice),
                                output: defaults.string(forKey: Preferences.outputDevice))
    }

    func requestMicrophoneIfNeeded(then action: (() -> Void)? = nil) {
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        guard microphoneStatus == .notDetermined else {
            action?()
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async {
                self.microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                action?()
            }
        }
    }

    private var mainWindow: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue == "main" } }

    /// Opens the microphone so its level can be checked without a call.
    func testMicrophone(_ on: Bool) {
        microphoneTestWanted = on
        guard on else {
            setTestingMicrophone(false)
            return
        }
        requestMicrophoneIfNeeded { [self] in
            // The permission prompt may be answered after Settings was closed.
            if microphoneTestWanted, microphoneStatus == .authorized { setTestingMicrophone(true) }
        }
    }

    private func setTestingMicrophone(_ on: Bool) {
        guard isTestingMicrophone != on else { return }
        isTestingMicrophone = on
        engine.media.setMonitoring(on)
        updateStatsTimer()
    }

    /// Whether the user can see the main window right now. Being open isn't enough: the app may be in
    /// the background, its window closed, minimized or covered, or the screen locked.
    private var isMainWindowVisible: Bool {
        NSApp.isActive && mainWindow?.occlusionState.contains(.visible) == true
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = mainWindow {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowAction?()
        }
    }

    // MARK: - Accounts

    func account(_ id: UUID?) -> AccountConfiguration? {
        accounts.first { $0.id == id }
    }

    var defaultAccount: AccountConfiguration? {
        account(defaultAccountID) ?? accounts.first(where: \.isEnabled)
    }

    var isAnyAccountOnline: Bool { registration.values.contains(.registered) }

    func saveAccount(_ account: AccountConfiguration, password: String?) {
        if let password { Keychain.setPassword(password, for: account.id) }
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            let old = accounts[index]
            var before = old
            before.contactSource = account.contactSource
            accounts[index] = account
            if before == account, before != old, password == nil {
                // Contacts are no reason to sign in again, which would end a call.
                Storage.save(accounts, to: "accounts.json")
                return
            }
        } else {
            accounts.append(account)
            if defaultAccountID == nil { defaultAccountID = account.id }
            requestMicrophoneIfNeeded()
        }
        Storage.save(accounts, to: "accounts.json")
        startAgent(for: account)
    }

    func deleteAccount(_ id: UUID) {
        markNotSent(withdrawMessages(from: id))
        agents.removeValue(forKey: id)?.stop()
        accounts.removeAll { $0.id == id }
        registration[id] = nil
        Keychain.deletePassword(for: id)
        if contacts.lists.own[id] != nil { contacts.deleteOwn(of: id) }
        if defaultAccountID == id { defaultAccountID = accounts.first?.id }
        Storage.save(accounts, to: "accounts.json")
    }

    func reconnect(_ id: UUID) {
        agents[id]?.refreshRegistration()
    }

    func networkChanged() {
        engine.networkDidChange()
    }

    private func startAgent(for account: AccountConfiguration) {
        let unsent = withdrawMessages(from: account.id)
        agents.removeValue(forKey: account.id)?.stop()
        guard account.isEnabled, account.isComplete else {
            registration[account.id] = .disabled
            markNotSent(unsent)
            return
        }
        registration[account.id] = .connecting
        let accountID = account.id
        let agent = engine.makeAgent(account: account, password: Keychain.password(for: account.id) ?? "") { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event, from: accountID) }
        }
        agents[account.id] = agent
        agent.start()
        for message in messages where unsent.contains(message.id) { submit(message, to: agent) }
    }

    private func agent(for call: CallInfo) -> SIPAgent? { agents[call.accountID] }

    // MARK: - Events

    private func handle(_ event: AgentEvent, from accountID: UUID) {
        switch event {
        case .registration(let state):
            registration[accountID] = state
        case .incomingCall(let info):
            incoming(info)
        case .callUpdated(let info):
            updated(info)
        case .message(let message):
            received(message)
        case .messageStatus(let id, let status):
            messageStatusChanged(id, status)
        case .voicemail(let status):
            voicemail[accountID] = status
        }
    }

    private func incoming(_ info: CallInfo) {
        if doNotDisturb || blockList.blocks(info.remoteUser) {
            silencedCalls.insert(info.id)
            agents[info.accountID]?.decline(info.id)
            return
        }
        upsert(info)
        if focusedCallID == nil { focusedCallID = info.id }
        updateRinging()
        CallPanelController.shared.present()
        NSApp.requestUserAttention(.criticalRequest)
    }

    private func updated(_ info: CallInfo) {
        if silencedCalls.contains(info.id) {
            if info.phase.isEnded { record(info) }
            return
        }
        let previous = calls.first { $0.id == info.id }?.phase
        upsert(info)
        if case .ended = info.phase {
            record(info)
            let id = info.id
            let delay: Double = info.connectedAt == nil && info.direction == .incoming ? 0 : 1.6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.calls.removeAll { $0.id == id }
                self.quality[id] = nil
                if self.focusedCallID == id { self.focusedCallID = self.calls.first(where: { !$0.phase.isEnded })?.id }
                self.updateStatsTimer()
            }
        } else if info.direction == .outgoing ? previous == nil : info.phase == .active && previous != .active && !info.isOnHold {
            // A call comes to the front when it's dialed or answered, not whenever something about it changes.
            focusedCallID = info.id
        }
        updateRinging()
        updateStatsTimer()
    }

    private func upsert(_ info: CallInfo) {
        if let index = calls.firstIndex(where: { $0.id == info.id }) {
            calls[index] = info
        } else {
            calls.append(info)
        }
    }

    private func updateRinging() {
        let ringing = calls.contains { $0.phase == .incoming }
        let busy = calls.contains { $0.phase == .active || $0.phase.isProgressing }
        if ringing {
            busy ? ringer.startCallWaiting() : ringer.startRinging()
        } else {
            ringer.stop()
        }
    }

    private func updateStatsTimer() {
        let active = isTestingMicrophone || calls.contains { $0.phase == .active || $0.phase == .earlyMedia }
        if active, statsTimer == nil {
            statsTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshStats() }
            }
        } else if !active {
            statsTimer?.invalidate()
            statsTimer = nil
            inputLevel = 0
        }
    }

    private var statsTick = 0
    private func refreshStats() {
        inputLevel = engine.media.inputLevel
        statsTick += 1
        guard statsTick % 5 == 0 else { return }
        for call in calls where call.phase == .active {
            quality[call.id] = agent(for: call)?.quality(for: call.id)
        }
    }

    private func record(_ info: CallInfo) {
        guard case .ended(let reason) = info.phase, !recordedCalls.contains(info.id) else { return }
        recordedCalls.insert(info.id)
        let outcome: CallRecord.Outcome
        var detail: String?
        if info.direction == .incoming, info.connectedAt == nil, blockList.blocks(info.remoteUser) {
            outcome = .blocked
            detail = CallRecord.blockedCaller
        } else if silencedCalls.contains(info.id) {
            outcome = .blocked
            detail = CallRecord.doNotDisturb
        } else if info.connectedAt != nil {
            outcome = .answered
        } else {
            switch reason {
            case .missed: outcome = .missed
            case .notEncrypted where info.direction == .incoming:
                outcome = .missed
                detail = "couldn't be encrypted"
            case .declined: outcome = info.direction == .incoming ? .declined : .busy
            case .busy: outcome = .busy
            case .cancelled, .noAnswer: outcome = .cancelled
            case .answeredElsewhere:
                outcome = .cancelled
                detail = reason.displayText
            default:
                outcome = .failed
                detail = reason.displayText
            }
        }
        var record = CallRecord(id: info.id, accountID: info.accountID, direction: info.direction, remoteUser: info.remoteUser,
                                remoteName: info.remoteName, remoteURI: info.remoteURI, startedAt: info.startedAt,
                                connectedAt: info.connectedAt, endedAt: info.endedAt ?? Date(), outcome: outcome,
                                detail: detail)
        record.seen = !record.isMissed
        history.insert(record, at: 0)
        if history.count > 3000 { history.removeLast(history.count - 3000) }
        Storage.save(history, to: "history.json")
        if record.isMissed && outcome == .missed {
            NotificationManager.shared.notifyMissedCall(record, title: displayName(for: record))
        }
        if case .failed = outcome, info.direction == .outgoing, let detail {
            alert = AppAlert(title: "Call to \(displayName(for: info)) failed", message: detail)
        }
        refreshBadges()
    }

    // MARK: - Call actions

    /// Places a call to a number, SIP user or SIP URI.
    func call(_ target: String, from accountID: UUID? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let account = account(accountID) ?? defaultAccount, let agent = agents[account.id] else {
            alert = AppAlert(title: "No phone account", message: "Add a SIP account in Settings to start calling.")
            return
        }
        holdActiveCalls(except: nil)
        requestMicrophoneIfNeeded {
            let id = agent.call(trimmed)
            self.focusedCallID = id
            CallPanelController.shared.present()
        }
        dialText = ""
    }

    func callVoicemail(accountID: UUID? = nil) {
        guard let account = account(accountID) ?? defaultAccount else { return }
        let number = account.voicemailNumber.trimmingCharacters(in: .whitespaces)
        call(number.isEmpty ? "*97" : number, from: account.id)
    }

    func answer(_ id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        holdActiveCalls(except: id)
        focusedCallID = id
        requestMicrophoneIfNeeded { self.agent(for: info)?.answer(id) }
    }

    func decline(_ id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        agent(for: info)?.decline(id)
    }

    func canText(_ call: CallInfo) -> Bool {
        guard let account = messagingAccounts.first(where: { $0.id == call.accountID }), !isBlocked(call.remoteUser) else { return false }
        return QuickReply.canReach(call.remoteUser, voicemail: account.voicemailNumber)
    }

    /// Takes the call rather than its id, as they still want to hear why if they gave up just before.
    func decline(_ call: CallInfo, saying text: String) {
        decline(call.id)
        sendMessage(text, to: call.remoteUser, accountID: call.accountID, showing: false)
    }

    /// Opens the conversation with the person on this call.
    func openConversation(with call: CallInfo) {
        showMainWindow()
        startConversation(with: call.remoteUser, from: call.accountID)
    }

    func hangup(_ id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        agent(for: info)?.hangup(id)
    }

    func hangupFocused() {
        if let id = focusedCall?.id { hangup(id) }
    }

    func toggleMute(_ id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        agent(for: info)?.setMuted(id, !info.isMuted)
    }

    func toggleHold(_ id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        if info.isOnHold { holdActiveCalls(except: id) }
        agent(for: info)?.setHold(id, !info.isOnHold)
        focusedCallID = id
    }

    /// Swaps between two calls: holds the focused one and resumes the other.
    func swap(to id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        holdActiveCalls(except: id)
        if info.isOnHold { agent(for: info)?.setHold(id, false) }
        focusedCallID = id
    }

    func sendDTMF(_ digit: Character, to id: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        agent(for: info)?.sendDTMF(id, digit)
    }

    func transfer(_ id: UUID, to target: String) {
        guard let info = calls.first(where: { $0.id == id }), !target.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        agent(for: info)?.transfer(id, to: target)
    }

    /// Connects the far ends of two calls and leaves them to it.
    func transfer(_ id: UUID, toCall other: UUID) {
        guard let info = calls.first(where: { $0.id == id }) else { return }
        agent(for: info)?.transfer(id, toCall: other)
    }

    /// The call that one in the background can be handed over to. They need to be on the same phone service.
    func transferPartner(for call: CallInfo) -> CallInfo? {
        guard let front = focusedCall, front.id != call.id, front.accountID == call.accountID,
              !front.phase.isEnded, call.phase == .active else { return nil }
        return front
    }

    /// Calls the number in a tel:, sip:, sips: or callto: link, after asking unless that's turned off.
    func openPhoneLink(_ link: String, from accountID: UUID? = nil) {
        var target = link
        for prefix in ["callto://", "callto:", "tel://", "tel:", MessageText.phoneScheme + ":"] where target.lowercased().hasPrefix(prefix) {
            target = String(target.dropFirst(prefix.count))
            break
        }
        if target.lowercased().hasPrefix("sip://") { target = "sip:" + target.dropFirst(6) }
        target = target.removingPercentEncoding ?? target
        // Drop tel: parameters such as ;phone-context.
        if !target.lowercased().hasPrefix("sip") , let semi = target.firstIndex(of: ";") { target = String(target[..<semi]) }
        guard !target.trimmingCharacters(in: .whitespaces).isEmpty else { return }

        let display = displayName(for: target.replacingOccurrences(of: "sip:", with: ""), name: nil, account: nil)
        if UserDefaults.standard.bool(forKey: Preferences.confirmLinkCalls) {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Call \(display)?"
            alert.informativeText = target
            alert.addButton(withTitle: "Call")
            alert.addButton(withTitle: "Cancel")
            alert.icon = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: nil)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        call(target, from: accountID)
    }

    private func holdActiveCalls(except id: UUID?) {
        for call in calls where call.id != id && call.phase == .active && !call.isOnHold {
            agent(for: call)?.setHold(call.id, true)
        }
    }

    var liveCalls: [CallInfo] { calls }

    var focusedCall: CallInfo? {
        calls.first { $0.id == focusedCallID && $0.phase != .incoming }
            ?? calls.first { $0.phase != .incoming && !$0.phase.isEnded && !$0.isOnHold }
            ?? calls.first { $0.phase != .incoming }
    }

    var incomingCalls: [CallInfo] { calls.filter { $0.phase == .incoming } }

    var hasActiveCall: Bool { calls.contains { !$0.phase.isEnded && $0.phase != .incoming } }

    // MARK: - History

    var missedCount: Int { history.filter { $0.isMissed && !$0.seen }.count }

    /// Marking missed calls seen also removes their notifications, so only do it once they have been seen.
    func markMissedSeenIfViewing() {
        guard isMainWindowVisible, section == .recents, missedCount > 0 else { return }
        for i in history.indices where !history[i].seen { history[i].seen = true }
        Storage.save(history, to: "history.json")
        NotificationManager.shared.clearMissedCalls()
        refreshBadges()
    }

    func deleteRecords(_ ids: Set<UUID>) {
        history.removeAll { ids.contains($0.id) }
        Storage.save(history, to: "history.json")
        refreshBadges()
    }

    func clearHistory() {
        history.removeAll()
        Storage.save(history, to: "history.json")
        refreshBadges()
    }

    // MARK: - Contacts

    /// Opens an empty contact for this account's own list.
    func addContact(to accountID: UUID) {
        editedContact = PhoneContact(id: UUID().uuidString, name: "", organization: "", numbers: [], accountID: accountID)
    }

    /// Someone who could be added to the account's own list. Nil if it has none, or if they're in it.
    func newContact(for user: String, name: String?, account accountID: UUID) -> PhoneContact? {
        guard account(accountID)?.contactSource.usesOwn == true, BlockList.canBlock(user),
              contacts.lists.own[accountID]?.find(user) == nil else { return nil }
        return PhoneContact(id: UUID().uuidString, name: personName(for: user, name: name, account: accountID) ?? "", organization: "",
                            numbers: [.init(label: "phone", value: user)], accountID: accountID)
    }

    func canText(_ contact: PhoneContact) -> Bool {
        messagingAccounts.contains { contact.accountID == nil || $0.id == contact.accountID }
    }

    func askToDelete(_ contact: PhoneContact) {
        alert = AppAlert(title: "Delete \(contact.name)?", message: "They'll be removed from this account's contacts. You can't undo this.",
                         action: .init(title: "Delete", isDestructive: true) { self.contacts.delete(contact) })
    }

    // MARK: - Blocking

    func isBlocked(_ user: String) -> Bool { blockList.contains(user) }

    /// A blocked number is blocked on every account, so any of them may know the name.
    func blockedName(_ user: String) -> String? {
        accounts.lazy.compactMap { self.personName(for: user, name: nil, account: $0.id) }.first
    }

    func askToBlock(_ numbers: [String], name: String) {
        alert = AppAlert(title: "Block \(name)?",
                         message: "Their calls won't ring and their texts will be hidden. You can unblock them in Settings › General.",
                         action: .init(title: "Block", isDestructive: true) {
                             self.changeBlockList { list in numbers.forEach { list.block($0) } }
                         })
    }

    private func offerToUnblock(_ user: String, then: @escaping @MainActor () -> Void = {}) {
        alert = AppAlert(title: "\(blockedName(user) ?? PhoneNumber.pretty(user)) is blocked",
                         message: "To text them, unblock them first. Otherwise you wouldn't see their answer.",
                         action: .init(title: "Unblock") {
                             self.changeBlockList { $0.unblock(user) }
                             then()
                         })
    }

    func changeBlockList(_ change: (inout BlockList) -> Void) {
        change(&blockList)
        Storage.save(blockList, to: "blocked.json")
        for call in incomingCalls where blockList.blocks(call.remoteUser) { decline(call.id) }
        if let key = selectedConversation, !conversations.contains(where: { $0.id == key }) { selectedConversation = nil }
        for key in Set(messages.filter({ !$0.isRead && blockList.blocks($0.peer) }).map(\.conversationKey)) {
            NotificationManager.shared.clearMessages(conversation: key)
        }
        refreshBadges()
    }

    // MARK: - Messages

    var messagingAccounts: [AccountConfiguration] { accounts.filter { $0.isEnabled && $0.messagingEnabled } }

    var conversations: [Conversation] {
        var map: [String: Conversation] = [:]
        for message in messages {
            let key = message.conversationKey
            if var existing = map[key] {
                if message.date >= existing.lastMessage.date {
                    existing.lastMessage = message
                    if let name = message.peerName { existing.peerName = name }
                }
                if !message.isOutgoing && !message.isRead { existing.unreadCount += 1 }
                if !message.isOutgoing { existing.hasReceived = true }
                map[key] = existing
            } else {
                map[key] = Conversation(id: key, accountID: message.accountID, peer: message.peer, peerName: message.peerName,
                                        lastMessage: message, unreadCount: !message.isOutgoing && !message.isRead ? 1 : 0,
                                        hasReceived: !message.isOutgoing)
            }
        }
        return map.values.filter { !blockList.blocks($0.peer) }.sorted { $0.lastMessage.date > $1.lastMessage.date }
    }

    func searchMessages(_ query: String) -> MessageSearch {
        MessageSearch(query, conversations: conversations, messages: messages.filter { !blockList.blocks($0.peer) }) { displayName(for: $0) }
    }

    /// Opens the conversation at this message.
    func show(_ message: ChatMessage, foundWith query: String) {
        composingNewMessage = false
        selectedConversation = message.conversationKey
        foundMessage = FoundMessage(id: message.id, query: query)
    }

    func messages(in key: String) -> [ChatMessage] {
        messages.filter { $0.conversationKey == key }.sorted { $0.date < $1.date }
    }

    /// The one that came or was written last. A late text can be further up in the conversation.
    func newestMessage(in key: String) -> UUID? { messages.last { $0.conversationKey == key }?.id }

    var unreadCount: Int { messages.filter { !$0.isOutgoing && !$0.isRead && !blockList.blocks($0.peer) }.count }

    /// Whether the message was accepted. How it goes from there shows in its status.
    /// With `showing` false, it leaves whatever is open in Messages alone.
    @discardableResult
    func sendMessage(_ text: String, to peer: String, accountID: UUID? = nil, showing: Bool = true) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = PhoneNumber.dialString(peer)
        guard !body.isEmpty, !recipient.isEmpty else { return false }
        guard !isBlocked(recipient) else {
            offerToUnblock(recipient)
            return false
        }
        guard let account = account(accountID) ?? messagingAccounts.first, let agent = agents[account.id] else {
            alert = AppAlert(title: "Can't send message", message: "Add a SIP account with messaging turned on in Settings.")
            return false
        }
        let message = ChatMessage(id: UUID(), accountID: account.id, peer: recipient,
                                  peerName: contacts.name(for: recipient, account: account.id), text: body, date: Date(), isOutgoing: true,
                                  status: .sending, isRead: true)
        messages.append(message)
        submit(message, to: agent)
        Storage.save(messages, to: "messages.json")
        guard showing else { return true }
        selectedConversation = message.conversationKey
        markRead(message.conversationKey) // Whoever answers has read it.
        return true
    }

    private func submit(_ message: ChatMessage, to agent: SIPAgent) {
        pendingMessages[agent.sendMessage(to: message.peer, text: message.text)] = message.id
    }

    func retry(_ message: ChatMessage) {
        guard sendMessage(message.text, to: message.peer, accountID: message.accountID) else { return }
        messages.removeAll { $0.id == message.id }
        Storage.save(messages, to: "messages.json")
    }

    /// Takes back a message that is still waiting to be sent, to be edited or thrown away.
    func takeBack(_ message: ChatMessage) {
        guard withdrawMessages(from: message.accountID, where: { $0 == message.id }).contains(message.id) else { return }
        messages.removeAll { $0.id == message.id }
        // If it was the only one, there's no conversation left to edit it in.
        if !messages.contains(where: { $0.conversationKey == message.conversationKey }) {
            startConversation(with: message.peer, from: message.accountID)
        }
        let key = composingNewMessage ? Drafts.newMessage : selectedConversation ?? message.conversationKey
        if drafts[key].isEmpty { drafts[key] = message.text }
        Storage.save(messages, to: "messages.json")
    }

    /// Takes back an account's messages that are still waiting to be sent, and returns which ones were.
    private func withdrawMessages(from accountID: UUID, where isIncluded: (UUID) -> Bool = { _ in true }) -> Set<UUID> {
        guard let agent = agents[accountID] else { return [] }
        let ids = agent.withdrawMessages(Set(pendingMessages.filter { isIncluded($0.value) }.keys))
        let withdrawn = Set(ids.compactMap { pendingMessages.removeValue(forKey: $0) })
        waitingMessages.subtract(withdrawn)
        return withdrawn
    }

    private func markNotSent(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for i in messages.indices where ids.contains(messages[i].id) { messages[i].status = .failed("Not sent") }
        Storage.save(messages, to: "messages.json")
    }

    private func saveDraftsSoon() {
        draftsSave?.cancel()
        let save = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveDrafts() } }
        draftsSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: save)
    }

    private func saveDrafts() {
        guard draftsSave != nil else { return }
        draftsSave?.cancel()
        draftsSave = nil
        Storage.save(drafts, to: "drafts.json")
    }

    /// Whether the user can see this conversation right now.
    func isViewing(_ key: String) -> Bool {
        isMainWindowVisible && section == .messages && selectedConversation == key
    }

    /// Marking a conversation read also removes its notifications, so only do it once it has been seen.
    func markReadIfViewing(_ key: String) {
        if isViewing(key), keptUnread != key { markRead(key) }
    }

    func markUnread(_ key: String) {
        guard let last = messages.indices.filter({ messages[$0].conversationKey == key && !messages[$0].isOutgoing })
            .max(by: { messages[$0].date < messages[$1].date }) else { return }
        messages[last].isRead = false
        if selectedConversation == key { keptUnread = key }
        Storage.save(messages, to: "messages.json")
        refreshBadges()
    }

    func markRead(_ key: String) {
        if keptUnread == key { keptUnread = nil }
        var changed = false
        for i in messages.indices where messages[i].conversationKey == key && !messages[i].isRead {
            messages[i].isRead = true
            changed = true
        }
        if changed {
            Storage.save(messages, to: "messages.json")
            NotificationManager.shared.clearMessages(conversation: key)
            refreshBadges()
        }
    }

    func deleteMessage(_ message: ChatMessage) {
        _ = withdrawMessages(from: message.accountID) { $0 == message.id }
        messages.removeAll { $0.id == message.id }
        let key = message.conversationKey
        if selectedConversation == key, !messages.contains(where: { $0.conversationKey == key }) { selectedConversation = nil }
        NotificationManager.shared.clearMessage(message.id)
        Storage.save(messages, to: "messages.json")
        refreshBadges()
    }

    func deleteConversation(_ key: String) {
        let deleted = messages.filter { $0.conversationKey == key }
        if let accountID = deleted.first?.accountID {
            _ = withdrawMessages(from: accountID) { id in deleted.contains { $0.id == id } }
        }
        messages.removeAll { $0.conversationKey == key }
        drafts[key] = ""
        if selectedConversation == key { selectedConversation = nil }
        NotificationManager.shared.clearMessages(conversation: key)
        Storage.save(messages, to: "messages.json")
        refreshBadges()
    }

    /// `accountID` is the one to write from, if texting is on for it.
    func startConversation(with peer: String, from accountID: UUID? = nil) {
        guard !isBlocked(peer) else {
            offerToUnblock(peer) { self.startConversation(with: peer, from: accountID) }
            return
        }
        section = .messages
        let account = messagingAccounts.first { $0.id == accountID } ?? messagingAccounts.first
        if let account {
            let key = Conversation.key(accountID: account.id, peer: peer)
            if messages.contains(where: { $0.conversationKey == key }) {
                selectedConversation = key
                composingNewMessage = false
                return
            }
        }
        // An unfinished message to someone else goes to their conversation, which may be on another account.
        let newID = account?.id ?? UUID(), oldID = newMessageAccountID ?? messagingAccounts.first?.id ?? newID
        drafts.startNewMessage(to: peer) { Conversation.key(accountID: $0 == peer ? newID : oldID, peer: $0) }
        if !peer.isEmpty || drafts.recipient.isEmpty { newMessageAccountID = account?.id }
        composingNewMessage = true
        selectedConversation = nil
    }

    /// People you recently texted or called whose name or number matches what was typed.
    func recentPeople(matching query: String, limit: Int = 4) -> [RecentPerson] {
        let voicemail = Set(accounts.map(\.voicemailNumber))
        return RecentPerson.matching(query, conversations: conversations,
                                     history: history.filter { !voicemail.contains($0.remoteUser) && !blockList.blocks($0.remoteUser) },
                                     limit: limit) { displayName(for: $0, name: $1, account: $2) }
    }

    private func received(_ incoming: IncomingMessage) {
        let key = Conversation.key(accountID: incoming.accountID, peer: incoming.fromUser)
        let visible = isViewing(key)
        let message = ChatMessage(id: incoming.id, accountID: incoming.accountID, peer: incoming.fromUser,
                                  peerName: contacts.name(for: incoming.fromUser, account: incoming.accountID) ?? incoming.fromName,
                                  text: incoming.text, date: incoming.date, isOutgoing: false, status: .received,
                                  isRead: visible, attachments: incoming.attachments.isEmpty ? nil : incoming.attachments)
        messages.append(message)
        Storage.save(messages, to: "messages.json")
        guard !blockList.blocks(message.peer) else { return } // Kept in case they're unblocked.
        if !visible {
            NotificationManager.shared.notifyMessage(message, title: displayName(for: message.peer, name: message.peerName, account: message.accountID))
        } else if UserDefaults.standard.bool(forKey: Preferences.messageSounds) {
            NSSound(named: "Tink")?.play()
        }
        refreshBadges()
    }

    private func messageStatusChanged(_ id: UUID, _ status: MessageDeliveryStatus) {
        guard let messageID = pendingMessages[id], let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        if status == .waiting { waitingMessages.insert(messageID) } else { waitingMessages.remove(messageID) }
        switch status {
        case .waiting, .sending: messages[index].status = .sending
        case .sent:
            messages[index].status = .sent
            pendingMessages[id] = nil
        case .failed(let reason):
            messages[index].status = .failed(reason)
            pendingMessages[id] = nil
        }
        Storage.save(messages, to: "messages.json")
    }

    // MARK: - Presentation helpers

    /// Who this is, if known: a contact, or else the name that came with this call or text, or with an earlier one.
    func personName(for user: String, name: String?, account: UUID?) -> String? {
        if let contact = contacts.name(for: user, account: account) { return contact }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        // A call only joins the others once it's over.
        let current = calls.first { $0.remoteUser == user && $0.accountID == account && $0.remoteName?.isEmpty == false }
        if let current, !KnownNames.withheld.contains(user.lowercased()) { return current.remoteName }
        return knownNames.name(for: user, account: account)
    }

    func personName(for call: CallInfo) -> String? { personName(for: call.remoteUser, name: call.remoteName, account: call.accountID) }
    func personName(for call: CallRecord) -> String? { personName(for: call.remoteUser, name: call.remoteName, account: call.accountID) }
    func personName(for conversation: Conversation) -> String? {
        personName(for: conversation.peer, name: conversation.peerName, account: conversation.accountID)
    }

    /// Their name, or the number if that's all there is.
    func displayName(for user: String, name: String?, account: UUID?) -> String {
        personName(for: user, name: name, account: account) ?? PhoneNumber.pretty(user)
    }

    func displayName(for call: CallInfo) -> String { personName(for: call) ?? PhoneNumber.pretty(call.remoteUser) }
    func displayName(for call: CallRecord) -> String { personName(for: call) ?? PhoneNumber.pretty(call.remoteUser) }
    func displayName(for conversation: Conversation) -> String { personName(for: conversation) ?? PhoneNumber.pretty(conversation.peer) }

    private var knownNames: KnownNames {
        // Read even when cached, so that views update when these change.
        let (messages, history) = (messages, history)
        if let cachedNames { return cachedNames }
        let names = KnownNames(messages: messages, history: history)
        cachedNames = names
        return names
    }

    func refreshBadges() {
        let count = missedCount + unreadCount
        NSApp?.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }

    var statusSummary: (symbol: String, color: Color, text: String) {
        if accounts.isEmpty { return ("phone.badge.plus", .secondary, "No account") }
        if doNotDisturb { return ("moon.fill", .indigo, "Do Not Disturb") }
        let states = accounts.filter(\.isEnabled).map { registration[$0.id] ?? .connecting }
        if states.contains(.registered) { return ("phone.fill", .green, "Online") }
        if states.contains(where: { if case .failed = $0 { return true } else { return false } }) {
            return ("phone.down.fill", .red, "Offline")
        }
        return ("phone.connection.fill", .orange, "Connecting…")
    }

    var menuBarIcon: MenuBarIcon {
        if hasActiveCall { return .inCall }
        if !incomingCalls.isEmpty { return .incomingCall }
        if doNotDisturb { return .doNotDisturb }
        return isAnyAccountOnline ? .online : .offline
    }
}
