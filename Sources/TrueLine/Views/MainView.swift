import AVFoundation
import SwiftUI
import TrueLineKit

struct MainView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Group {
            if model.accounts.isEmpty {
                WelcomeView()
            } else {
                NavigationSplitView {
                    Sidebar()
                        .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
                } detail: {
                    VStack(spacing: 0) {
                        if model.microphoneStatus == .denied || model.microphoneStatus == .restricted {
                            MicrophoneBanner()
                        }
                        detail
                    }
                }
            }
        }
        .onAppear {
            model.openMainWindowAction = { openWindow(id: "main") }
        }
        .alert(item: $model.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message))
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.section {
        case .keypad: KeypadView()
        case .recents: RecentsView()
        case .messages: MessagesView()
        case .contacts: ContactsView()
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: Binding(get: { model.section }, set: { if let s = $0 { model.section = s } })) {
            ForEach(PhoneModel.Section.allCases) { section in
                Label(section.title, systemImage: section.symbol)
                    .badge(badge(for: section))
                    .tag(section)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AccountStatusFooter()
        }
    }

    private func badge(for section: PhoneModel.Section) -> Int {
        switch section {
        case .recents: return model.missedCount
        case .messages: return model.unreadCount
        default: return 0
        }
    }
}

private struct AccountStatusFooter: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            ForEach(model.accounts) { account in
                let state = model.registration[account.id]
                HStack(spacing: 8) {
                    StatusDot(state: account.isEnabled ? state : .disabled)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(account.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Text(StatusDot.text(for: account.isEnabled ? state : .disabled))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if case .failed = state {
                        Button {
                            model.reconnect(account.id)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Try again")
                    }
                }
                .help(StatusDot.text(for: state))
            }
            Toggle(isOn: $model.doNotDisturb) {
                Label("Do Not Disturb", systemImage: "moon.fill")
                    .font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Silently decline incoming calls")
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }
}

private struct MicrophoneBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.slash.fill").foregroundStyle(.white)
            Text("TrueLine can't use your microphone, so callers won't hear you.")
                .foregroundStyle(.white)
            Spacer()
            Button("Open Privacy Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            }
            .controlSize(.small)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.callRed.gradient)
    }
}

// MARK: - Welcome

struct WelcomeView: View {
    @State private var account = AccountConfiguration()
    @State private var password = ""

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                Spacer()
                AppGlyph(size: 72)
                Text("Welcome to TrueLine")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                Text("A fast, native phone for your Mac. Make and take calls and send texts using your SIP phone service.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    Feature(symbol: "waveform", text: "HD voice with Opus, plus G.711 for every provider")
                    Feature(symbol: "ear", text: "Apple echo cancellation and noise reduction")
                    Feature(symbol: "message", text: "Text messaging over SIP")
                    Feature(symbol: "lock", text: "TLS signalling, passwords kept in your Keychain")
                }
                .padding(.top, 6)
                Spacer()
            }
            .padding(40)
            .frame(maxWidth: 380)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Add your phone account")
                        .font(.title2.weight(.semibold))
                    Text("Your provider or PBX admin can give you these details.")
                        .foregroundStyle(.secondary)
                    AccountForm(account: $account, password: $password, isNew: true)
                        .padding(.top, 8)
                }
                .padding(32)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private struct Feature: View {
        var symbol: String
        var text: String
        var body: some View {
            Label {
                Text(text)
            } icon: {
                Image(systemName: symbol).foregroundStyle(Color.callGreen).frame(width: 20)
            }
            .font(.system(size: 13))
        }
    }
}

/// The TrueLine mark, drawn in SwiftUI so it's crisp at any size.
struct AppGlyph: View {
    var size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.82, blue: 0.50), Color(red: 0.05, green: 0.55, blue: 0.38)],
                                     startPoint: .top, endPoint: .bottom))
            Image(systemName: "phone.fill")
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.18), radius: size * 0.08, y: size * 0.04)
    }
}
