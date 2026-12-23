import AVFoundation
import ServiceManagement
import SwiftUI
import TrueLineKit

struct SettingsView: View {
    enum Tab: String { case accounts, audio, general, advanced }

    @AppStorage(Preferences.settingsTab) private var tab = Tab.accounts

    var body: some View {
        TabView(selection: $tab) {
            AccountsSettings()
                .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
                .tag(Tab.accounts)
            AudioSettings()
                .tabItem { Label("Audio", systemImage: "speaker.wave.2") }
                .tag(Tab.audio)
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            AdvancedSettings()
                .tabItem { Label("Advanced", systemImage: "wrench.and.screwdriver") }
                .tag(Tab.advanced)
        }
        .frame(width: 640, height: 520)
    }
}

// MARK: - Accounts

private struct AccountsSettings: View {
    @Environment(PhoneModel.self) private var model
    @State private var selection: UUID?
    @State private var adding = false
    @State private var confirmingDelete = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(model.accounts) { account in
                        HStack(spacing: 8) {
                            StatusDot(state: account.isEnabled ? model.registration[account.id] : .disabled)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(account.title).lineLimit(1)
                                Text(account.address).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .tag(account.id)
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: false))
                HStack(spacing: 0) {
                    Button {
                        adding = true
                        selection = nil
                    } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                    Button {
                        if let selection, model.contacts.lists.own[selection]?.contacts.isEmpty == false { confirmingDelete = true } else { delete() }
                    } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                    .disabled(selection == nil)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(4)
            }
            .frame(width: 190)
            .padding([.leading, .vertical], 16)

            Group {
                if adding {
                    AccountEditor(account: AccountConfiguration(), isNew: true) { saved in
                        adding = false
                        selection = saved.id
                    }
                    .id("new")
                } else if let account = model.account(selection) {
                    AccountEditor(account: account, isNew: false) { _ in }
                        .id(account.id)
                } else {
                    ContentUnavailableView {
                        Label("No Account Selected", systemImage: "person.crop.circle")
                    } actions: {
                        Button("Add Account") { adding = true }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if selection == nil { selection = model.accounts.first?.id }
            if model.accounts.isEmpty { adding = true }
        }
        .alert("Delete “\(model.account(selection)?.title ?? "")”?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The account's own contacts will be deleted too. You can't undo this.")
        }
    }

    private func delete() {
        if let selection { model.deleteAccount(selection) }
        selection = model.accounts.first?.id
    }
}

private struct AccountEditor: View {
    @Environment(PhoneModel.self) private var model
    @State var account: AccountConfiguration
    var isNew: Bool
    var onSave: (AccountConfiguration) -> Void
    @State private var password = ""

    var body: some View {
        VStack(spacing: 0) {
            if !isNew {
                let state = model.registration[account.id]
                HStack(spacing: 8) {
                    StatusDot(state: account.isEnabled ? state : .disabled)
                    Text(StatusDot.text(for: account.isEnabled ? state : .disabled))
                        .font(.system(size: 12))
                        .lineLimit(2)
                    Spacer()
                    if model.accounts.count > 1 {
                        Toggle("Default", isOn: Binding(get: { model.defaultAccountID == account.id },
                                                         set: { if $0 { model.defaultAccountID = account.id } }))
                            .toggleStyle(.checkbox)
                            .help("Use for outgoing calls by default")
                    }
                    Button("Reconnect") { model.reconnect(account.id) }
                        .controlSize(.small)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
            }
            AccountForm(account: $account, password: $password, isNew: isNew, onSave: onSave)
        }
    }
}

/// The account fields, shared by onboarding and Settings.
struct AccountForm: View {
    @Environment(PhoneModel.self) private var model
    @Binding var account: AccountConfiguration
    @Binding var password: String
    var isNew: Bool
    var onSave: (AccountConfiguration) -> Void = { _ in }
    @State private var showAdvanced = false

    var body: some View {
        Form {
            Section {
                TextField("Username", text: $account.username, prompt: Text("1001 or +15551234567"))
                SecureField("Password", text: $password, prompt: Text(isNew ? "Required" : "Unchanged"))
                TextField("Server", text: $account.domain, prompt: Text("sip.example.com"))
                Picker("Transport", selection: $account.transport) {
                    ForEach(SIPTransportKind.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: account.transport) {
                    // Without TLS the keys can be read on the way, so that has to be chosen again.
                    if account.transport != .tls, account.chosenEncryption == .whenAvailable { account.chosenEncryption = nil }
                }
                Picker("Encrypt calls", selection: Binding(get: { account.encryption }, set: { account.chosenEncryption = $0 })) {
                    ForEach(MediaEncryption.allCases) { Text($0.displayName).tag($0) }
                }
            } header: {
                Text("Sign In")
            } footer: {
                if let encryptionNote {
                    Text(encryptionNote)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section("Identity") {
                TextField("Account name", text: $account.label, prompt: Text("Work, Home…"))
                TextField("Your name", text: $account.displayName, prompt: Text("Shown to people you call"))
            }

            Section {
                Picker("Contacts", selection: $account.contactSource) {
                    ForEach(ContactSource.allCases) { Text($0.displayName).tag($0) }
                }
            } footer: {
                Text(contactsNote)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    TextField("Auth username", text: $account.authUsername, prompt: Text("Same as username"))
                    TextField("Outbound proxy", text: $account.outboundProxy, prompt: Text("Optional, host:port"))
                    TextField("Voicemail number", text: $account.voicemailNumber, prompt: Text("*97"))
                    TextField("STUN server", text: $account.stunServer, prompt: Text("Optional, e.g. stun.example.com"))
                    Toggle("Register with server", isOn: $account.registers)
                    Picker("Re-register every", selection: $account.registrationInterval) {
                        Text("1 minute").tag(60)
                        Text("5 minutes").tag(300)
                        Text("10 minutes").tag(600)
                        Text("1 hour").tag(3600)
                    }
                    Toggle("Text messaging", isOn: $account.messagingEnabled)
                    if account.transport == .tls {
                        Toggle("Allow self-signed certificates", isOn: $account.allowInsecureTLS)
                    }
                    Toggle("Accept calls from any address", isOn: $account.acceptCallsFromAnyAddress)
                        .help("Off by default to block SIP scanners and “ghost” calls.")
                    if !isNew {
                        Toggle("Enabled", isOn: $account.isEnabled)
                    }
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button(isNew ? "Add Account" : "Save") { save() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var contactsNote: String {
        let count = model.contacts.lists.own[account.id]?.contacts.count ?? 0
        switch account.contactSource {
        case .mac where count > 0:
            return "Names come from the Contacts app on your Mac. This account's own list (\(count)) is kept in case you want it back."
        case .mac: return "Names come from the Contacts app on your Mac."
        case .own: return "This account gets a list of its own, which you keep in TrueLine. Your Mac's contacts aren't used for it."
        case .both: return "This account gets a list of its own, which you keep in TrueLine, and your Mac's contacts. If someone is in both, its own list counts."
        }
    }

    private var encryptionNote: String? {
        switch (account.transport, account.encryption) {
        case (.tls, .off):
            "TLS encrypts call setup and messages between your Mac and the server, but not the sound of your calls."
        case (.tls, .whenAvailable):
            "TLS encrypts call setup and messages between your Mac and the server. Calls are encrypted too when the server supports it, and then show a lock."
        case (.tls, .required):
            "TLS encrypts call setup and messages between your Mac and the server. Calls that can't be encrypted won't connect."
        case (_, .off):
            nil
        default:
            "Choose TLS as well. Without it, the keys that protect your calls are sent where others on the network can read them."
        }
    }

    private var canSave: Bool {
        account.isComplete && (!isNew || !password.isEmpty)
    }

    private func save() {
        var saved = account
        saved.username = saved.username.trimmingCharacters(in: .whitespaces)
        saved.domain = saved.domain.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "sip:", with: "")
        model.saveAccount(saved, password: password.isEmpty ? nil : password)
        password = ""
        onSave(saved)
    }
}

// MARK: - Audio

private struct AudioSettings: View {
    @Environment(PhoneModel.self) private var model
    @AppStorage(Preferences.inputDevice) private var inputDevice = ""
    @AppStorage(Preferences.outputDevice) private var outputDevice = ""
    @AppStorage(Preferences.voiceProcessing) private var voiceProcessing = true
    @AppStorage(Preferences.ringVolume) private var ringVolume = 0.8
    @AppStorage(Preferences.ringDevice) private var ringDevice = ""
    @State private var codecs: [CodecRow] = []
    @State private var previewRinger = Ringer()

    struct CodecRow: Identifiable, Equatable {
        var codec: TrueLineKit.AudioCodec
        var enabled: Bool
        var id: String { codec.rawValue }
    }

    var body: some View {
        let devices = AudioDeviceList.shared
        Form {
            Section("Calls") {
                AudioDevicePicker(title: "Microphone", selection: $inputDevice, devices: devices.microphones,
                                  systemDefault: devices.defaultMicrophone)
                LabeledContent {
                    Button(model.isTestingMicrophone ? "Stop" : "Test") { model.testMicrophone(!model.isTestingMicrophone) }
                } label: {
                    if model.isTestingMicrophone {
                        LevelMeter(level: model.inputLevel, height: 6).frame(width: 220)
                        Text("Speak normally. The bar should move.")
                    } else {
                        Text("Microphone test")
                    }
                }
                AudioDevicePicker(title: "Speaker", selection: $outputDevice, devices: devices.speakers,
                                  systemDefault: devices.defaultSpeaker)
                LabeledContent("Speaker test") {
                    Button("Play") { previewRinger.previewSpeaker() }
                }
                Toggle(isOn: $voiceProcessing) {
                    Text("Echo cancellation & noise reduction")
                    Text("Apple voice processing. Turn off only for headsets with their own processing.")
                }
                LabeledContent("Microphone access") {
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized: Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .notDetermined: Button("Allow…") { model.requestMicrophoneIfNeeded() }
                    default:
                        Button("Open Privacy Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                        }
                    }
                }
            }

            Section("Ringtone") {
                AudioDevicePicker(title: "Ring on", selection: $ringDevice, devices: devices.speakers,
                                  systemDefault: devices.defaultSpeaker)
                LabeledContent("Volume") {
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $ringVolume, in: 0...1).labelsHidden().frame(width: 220)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                        Button("Play") { previewRinger.previewRingtone() }
                    }
                }
            }

            Section {
                List {
                    ForEach($codecs) { $row in
                        HStack {
                            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                            Toggle(row.codec.displayName, isOn: $row.enabled)
                                .disabled(row.codec == .opus && !PhoneEngine.isOpusAvailable)
                        }
                    }
                    .onMove { from, to in codecs.move(fromOffsets: from, toOffset: to) }
                }
                .frame(height: 96)
            } header: {
                Text("Codecs")
            } footer: {
                Text("Drag to set preference. Opus gives HD voice; G.711 works with every provider.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: loadCodecs)
        .onChange(of: codecs) { saveCodecs() }
        .onChange(of: inputDevice) { model.applyAudioPreferences() }
        .onChange(of: outputDevice) { model.applyAudioPreferences() }
        .onChange(of: voiceProcessing) { model.applyAudioPreferences() }
        .onDisappear {
            model.testMicrophone(false)
            previewRinger.stopPreview()
        }
    }

    private func loadCodecs() {
        let defaults = UserDefaults.standard
        let order = (defaults.stringArray(forKey: Preferences.codecOrder) ?? []).compactMap(TrueLineKit.AudioCodec.init(rawValue:))
        let disabled = Set(defaults.stringArray(forKey: Preferences.disabledCodecs) ?? [])
        let all = order + TrueLineKit.AudioCodec.allCases.filter { !order.contains($0) }
        codecs = all.map { CodecRow(codec: $0, enabled: !disabled.contains($0.rawValue)) }
    }

    private func saveCodecs() {
        if !codecs.contains(where: \.enabled), let first = codecs.indices.first { codecs[first].enabled = true }
        UserDefaults.standard.set(codecs.map(\.codec.rawValue), forKey: Preferences.codecOrder)
        UserDefaults.standard.set(codecs.filter { !$0.enabled }.map(\.codec.rawValue), forKey: Preferences.disabledCodecs)
        model.applyAudioPreferences()
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @Environment(PhoneModel.self) private var model
    @AppStorage(Preferences.showMenuBarExtra) private var showMenuBarExtra = true
    @AppStorage(Preferences.confirmLinkCalls) private var confirmLinkCalls = true
    @AppStorage(Preferences.messageSounds) private var messageSounds = true
    @AppStorage(Preferences.checkForUpdates) private var checkForUpdates = true
    @AppStorage(Preferences.lastUpdateCheck) private var lastUpdateCheck = 0.0
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var defaultHandlerMessage: String?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Open TrueLine at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) {
                        do {
                            if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                Toggle("Show in menu bar", isOn: $showMenuBarExtra)
                Toggle("Do Not Disturb", isOn: $model.doNotDisturb)
            }
            Section("Calls and Messages") {
                Toggle("Ask before calling from links", isOn: $confirmLinkCalls)
                Toggle("Play sounds for messages", isOn: $messageSounds)
            }
            BlockedNumbers()
            Section {
                LabeledContent("Phone links") {
                    Button("Make TrueLine the Default") { makeDefaultHandler() }
                }
                if let defaultHandlerMessage {
                    Text(defaultHandlerMessage).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Open tel:, sip: and callto: links on web pages in TrueLine.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if Updater.isSupported {
                Section("Updates") {
                    Toggle("Check for updates every day", isOn: $checkForUpdates)
                    LabeledContent {
                        Button("Check Now") { Updater.shared.checkNow() }
                    } label: {
                        Text("TrueLine \(Updater.currentVersion)")
                        Text(lastUpdateCheck > 0 ? "Last checked \(lastCheckText)" : "Not checked yet")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var lastCheckText: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        formatter.formattingContext = .middleOfSentence
        return formatter.string(from: Date(timeIntervalSince1970: lastUpdateCheck))
    }

    private func makeDefaultHandler() {
        let url = Bundle.main.bundleURL
        Task {
            var failed = false
            for scheme in ["tel", "sip", "sips", "callto"] {
                do { try await NSWorkspace.shared.setDefaultApplication(at: url, toOpenURLsWithScheme: scheme) } catch { failed = true }
            }
            defaultHandlerMessage = failed ? "macOS didn't allow the change. Try again from the installed app." : "TrueLine now opens phone links."
        }
    }
}

private struct BlockedNumbers: View {
    @Environment(PhoneModel.self) private var model
    @State private var number = ""

    var body: some View {
        Section {
            ForEach(model.blockList.numbers, id: \.self) { number in
                LabeledContent {
                    Button("Unblock") { model.changeBlockList { $0.unblock(number) } }
                        .accessibilityLabel("Unblock \(PhoneNumber.pretty(number))")
                } label: {
                    if let name = model.blockedName(number) { Text(name) }
                    Text(PhoneNumber.pretty(number))
                }
            }
            HStack {
                TextField("Number to block", text: $number, prompt: Text("Number to block"))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .onSubmit(block)
                Button("Block", action: block)
                    .disabled(!BlockList.canBlock(number))
            }
            Toggle("Block callers who hide their number", isOn: Binding(get: { model.blockList.blocksHiddenNumbers }, set: { isOn in
                model.changeBlockList { $0.blocksHiddenNumbers = isOn }
            }))
        } header: {
            Text("Blocked Numbers")
        } footer: {
            Text("Blocked callers never ring. Their texts are hidden and come back if you unblock them.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func block() {
        guard BlockList.canBlock(number) else { return }
        model.changeBlockList { $0.block(number) }
        number = ""
    }
}

// MARK: - Advanced

private struct AdvancedSettings: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section("Troubleshooting") {
                LabeledContent("SIP log") {
                    Button("Open SIP Log") { openWindow(id: "sip-log") }
                }
                LabeledContent("Network") {
                    Button("Reconnect All Accounts") { model.networkChanged() }
                }
            }
            Section("Data") {
                LabeledContent("Data folder") {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Storage.directory]) }
                }
                LabeledContent("Call history") {
                    Button("Clear History…") { confirmClear = true }
                }
            }
            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
                LabeledContent("Engine", value: PhoneEngine.userAgent)
                LabeledContent("Opus", value: PhoneEngine.isOpusAvailable ? "Available (system)" : "Unavailable")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear all call history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { model.clearHistory() }
        }
    }
}
