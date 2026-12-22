import AppKit
import SwiftUI
import TrueLineKit

@main
struct TrueLineApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = PhoneModel.shared
    @AppStorage(Preferences.showMenuBarExtra) private var showMenuBarExtra = true

    var body: some Scene {
        Window("TrueLine", id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 760, minHeight: 520)
        }
        .defaultSize(width: 960, height: 640)
        .commands { TrueLineCommands(model: model) }

        Settings {
            SettingsView()
                .environment(model)
        }

        Window("SIP Log", id: "sip-log") {
            DiagnosticsView()
        }
        .defaultSize(width: 980, height: 620)

        MenuBarExtra(isInserted: $showMenuBarExtra) {
            MenuBarView()
                .environment(model)
        } label: {
            Image(nsImage: model.menuBarIcon.image)
        }
        .menuBarExtraStyle(.window)
    }
}

struct TrueLineCommands: Commands {
    var model: PhoneModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @FocusedValue(\.find) private var find

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if Updater.isSupported {
                Button("Check for Updates…") { Updater.shared.checkNow() }
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("New Call") {
                model.showMainWindow()
                model.section = .keypad
                model.dialFocusToken += 1
            }
            .keyboardShortcut("n")
            Button("New Message") {
                model.showMainWindow()
                model.startConversation(with: "")
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandGroup(after: .textEditing) {
            Button("Find") { find?() }
                .keyboardShortcut("f")
                .disabled(find == nil)
        }

        CommandMenu("Call") {
            let incoming = model.incomingCalls.first
            let focused = model.focusedCall
            Button("Answer") { if let incoming { model.answer(incoming.id) } }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(incoming == nil)
            Button("Decline") { if let incoming { model.decline(incoming.id) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(incoming == nil)
            Divider()
            Button(focused?.isMuted == true ? "Unmute" : "Mute") { if let focused { model.toggleMute(focused.id) } }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(focused?.phase != .active)
            Button(focused?.isOnHold == true ? "Resume" : "Hold") { if let focused { model.toggleHold(focused.id) } }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(focused?.phase != .active)
            Button("End Call") { model.hangupFocused() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(focused == nil || focused?.phase.isEnded == true)
            Divider()
            Button("Call Voicemail") { model.callVoicemail() }
                .disabled(model.accounts.isEmpty)
            Toggle("Do Not Disturb", isOn: Binding(get: { model.doNotDisturb }, set: { model.doNotDisturb = $0 }))
            Divider()
            Button("Audio Settings…") {
                UserDefaults.standard.set(SettingsView.Tab.audio.rawValue, forKey: Preferences.settingsTab)
                openSettings()
            }
        }

        CommandGroup(after: .sidebar) {
            ForEach(Array(PhoneModel.Section.allCases.enumerated()), id: \.element) { index, section in
                Button(section.title) {
                    model.showMainWindow()
                    model.section = section
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Divider()
        }

        CommandGroup(after: .windowArrangement) {
            Button("SIP Log") { openWindow(id: "sip-log") }
                .keyboardShortcut("l", modifiers: [.command, .option])
        }
    }
}
