import SwiftUI
import TrueLineKit

struct CallPanelView: View {
    @Environment(PhoneModel.self) private var model
    @AppStorage("callPanelCompact") private var compact = false
    /// Room around the cards for their shadows.
    static let margin: CGFloat = 12
    /// As wide as a macOS notification, so a call covers one exactly.
    private static let cardWidth: CGFloat = 344

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.incomingCalls) { call in
                IncomingCallCard(call: call)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let call = model.focusedCall {
                if compact {
                    CompactCallCard(call: call, expand: { compact = false })
                } else {
                    ActiveCallCard(call: call, collapse: { compact = true })
                }
            }
            ForEach(otherCalls) { call in
                HeldCallRow(call: call)
            }
        }
        .padding(Self.margin)
        .frame(width: Self.cardWidth + 2 * Self.margin)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.spring(duration: 0.3), value: model.calls.map(\.id))
    }

    private var otherCalls: [CallInfo] {
        model.calls.filter { $0.phase != .incoming && $0.id != model.focusedCall?.id && !$0.phase.isEnded }
    }
}

// MARK: - Card chrome

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .background(VisualEffectBackground(material: .popover))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
    }
}

// MARK: - Incoming

private struct IncomingCallCard: View {
    @Environment(PhoneModel.self) private var model
    var call: CallInfo
    @State private var pulse = false

    var body: some View {
        let contact = model.contacts.contact(for: call.remoteUser, account: call.accountID)
        Card {
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Avatar(name: model.personName(for: call) ?? "", imageData: contact?.thumbnail, size: 46)
                        .background(
                            Circle()
                                .stroke(Color.callGreen.opacity(pulse ? 0 : 0.6), lineWidth: 2)
                                .scaleEffect(pulse ? 1.45 : 1)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.displayName(for: call))
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(model.hasActiveCall ? "Call waiting" : "Incoming call")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.callGreen)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 10) {
                    PillButton(title: "Decline", symbol: "phone.down.fill", color: .callRed) { model.decline(call.id) }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                    PillButton(title: model.hasActiveCall ? "Hold & Answer" : "Answer", symbol: "phone.fill", color: .callGreen) {
                        model.answer(call.id)
                    }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                    if model.canText(call) { replyMenu }
                }
            }
            .padding(14)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.3).repeatForever(autoreverses: false)) { pulse = true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Incoming call from \(model.displayName(for: call))")
    }

    /// Declines with a text.
    private var replyMenu: some View {
        Menu {
            Section("Decline and Send") {
                ForEach(QuickReply.texts, id: \.self) { text in
                    Button(text) { model.decline(call, saying: text) }
                }
            }
            Button("Write Your Own…") {
                model.decline(call.id)
                model.openConversation(with: call)
            }
        } label: {
            Image(systemName: "message.fill")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.primary.opacity(0.1)))
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Decline with a text")
        .accessibilityLabel("Decline with a text")
    }

    private var subtitle: String {
        var parts: [String] = []
        if model.personName(for: call) != nil {
            parts.append(model.contacts.label(for: call.remoteUser, account: call.accountID).map { "\($0) " } ?? "")
            parts[0] += PhoneNumber.pretty(call.remoteUser)
        }
        if model.accounts.count > 1, let account = model.account(call.accountID) { parts.append("to \(account.title)") }
        return parts.isEmpty ? "TrueLine" : parts.joined(separator: " · ")
    }
}

// MARK: - Active call

private struct ActiveCallCard: View {
    @Environment(PhoneModel.self) private var model
    var call: CallInfo
    var collapse: () -> Void

    @State private var showKeypad = false
    @State private var showTransfer = false
    @State private var dtmfDigits = ""
    @State private var transferTarget = ""
    /// Who they clicked, if not the first suggestion.
    @State private var transferChoice: Suggestion?
    @State private var notFound = false
    @AppStorage(Preferences.inputDevice) private var inputDevice = ""
    @AppStorage(Preferences.outputDevice) private var outputDevice = ""
    @FocusState private var keypadFocused: Bool
    @FocusState private var transferFocused: Bool

    var body: some View {
        let contact = model.contacts.contact(for: call.remoteUser, account: call.accountID)
        let ended = call.phase.isEnded
        Card {
            VStack(spacing: 14) {
                header

                VStack(spacing: 6) {
                    Avatar(name: model.personName(for: call) ?? "", imageData: contact?.thumbnail, size: 64)
                    Text(model.displayName(for: call))
                        .font(.system(size: 18, weight: .semibold))
                        .lineLimit(1)
                        .textSelection(.enabled)
                    CallStatusText(call: call)
                        .font(.system(size: 13))
                        .foregroundStyle(ended ? Color.callRed : .secondary)
                    if ended {
                        EmptyView()
                    } else if case .failed(let reason) = call.transfer, !showTransfer {
                        Text("Transfer failed: \(reason)").font(.system(size: 11)).foregroundStyle(Color.callRed)
                    } else if call.transfer == .inProgress {
                        Text("Transferring…").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }

                if showKeypad {
                    keypad
                } else if showTransfer {
                    transferField
                } else {
                    controls
                        .disabled(ended)
                }

                BigCallButton(kind: .end, size: 54) { model.hangup(call.id) }
                    .disabled(ended)
                    .opacity(ended ? 0.4 : 1)
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .padding(.bottom, 2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .onChange(of: call.phase) {
            if call.phase.isEnded {
                showKeypad = false
                showTransfer = false
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let account = model.account(call.accountID), model.accounts.count > 1 {
                Text(account.title).lineLimit(1)
            }
            if call.codec == .opus, call.phase == .active {
                Text("HD")
                    .font(.system(size: 9, weight: .heavy))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.6)))
                    .help("HD voice (Opus)")
            }
            if call.phase == .active, let quality = model.quality[call.id] {
                QualityBars(bars: quality.bars)
                    .help(String(format: "Loss %.1f%% · Jitter %.0f ms · Buffer %.0f ms",
                                 quality.lossPercent, quality.jitterMs, quality.bufferMs))
            }
            Spacer()
            audioMenu
            Button(action: collapse) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("Compact view")
            .accessibilityLabel("Compact view")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    /// Switches microphone or speaker without leaving the call.
    private var audioMenu: some View {
        let devices = AudioDeviceList.shared
        return Menu {
            AudioDevicePicker(title: "Microphone", selection: $inputDevice, devices: devices.microphones,
                              systemDefault: devices.defaultMicrophone)
            AudioDevicePicker(title: "Speaker", selection: $outputDevice, devices: devices.speakers,
                              systemDefault: devices.defaultSpeaker)
        } label: {
            Image(systemName: "headphones").font(.system(size: 11, weight: .semibold))
        }
        .pickerStyle(.inline)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Microphone and speaker")
        .accessibilityLabel("Microphone and speaker")
        .onChange(of: inputDevice) { model.applyAudioPreferences() }
        .onChange(of: outputDevice) { model.applyAudioPreferences() }
    }

    private var controls: some View {
        let canText = model.canText(call)
        return VStack(spacing: 10) {
            HStack(spacing: canText ? 3 : 8) {
                CallControlButton(title: call.isMuted ? "Unmute" : "Mute",
                                  symbol: call.isMuted ? "mic.slash.fill" : "mic.fill",
                                  isOn: call.isMuted) { model.toggleMute(call.id) }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                CallControlButton(title: "Keypad", symbol: "circle.grid.3x3.fill",
                                  isEnabled: call.phase == .active || call.phase == .earlyMedia) {
                    showKeypad = true
                    CallPanelController.shared.makeKey()
                    keypadFocused = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                CallControlButton(title: call.isOnHold ? "Resume" : "Hold",
                                  symbol: call.isOnHold ? "play.fill" : "pause.fill",
                                  isOn: call.isOnHold, isEnabled: call.phase == .active) { model.toggleHold(call.id) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                CallControlButton(title: "Transfer", symbol: "arrow.turn.up.right",
                                  isEnabled: call.phase == .active) {
                    showTransfer = true
                    CallPanelController.shared.makeKey()
                    transferFocused = true
                }
                if canText {
                    CallControlButton(title: "Message", symbol: "message.fill") { model.openConversation(with: call) }
                }
            }
            if call.phase == .active && !call.isMuted && !call.isOnHold {
                LevelMeter(level: model.inputLevel)
                    .frame(width: 120)
                    .help("Microphone level")
            }
        }
    }

    private var keypad: some View {
        VStack(spacing: 8) {
            Text(dtmfDigits.isEmpty ? " " : dtmfDigits)
                .font(.system(size: 20, weight: .light, design: .rounded))
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity)
            let keys: [(String, String)] = [("1", ""), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
                                            ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"), ("*", ""), ("0", "+"), ("#", "")]
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(58), spacing: 14), count: 3), spacing: 8) {
                ForEach(keys, id: \.0) { key in
                    KeypadKey(digit: key.0, letters: key.1, size: 54) { press(Character(key.0)) }
                }
            }
            Button("Hide Keypad") { showKeypad = false }
                .buttonStyle(.borderless)
                .font(.system(size: 12))
        }
        .focusable()
        .focused($keypadFocused)
        .focusEffectDisabled()
        .onKeyPress(characters: CharacterSet(charactersIn: "0123456789*#")) { press in
            if let c = press.characters.first { self.press(c) }
            return .handled
        }
        .onKeyPress(.escape) {
            showKeypad = false
            return .handled
        }
    }

    private var transferSuggestions: [Suggestion] { model.callSuggestions(for: transferTarget, limit: 3, accounts: [call.accountID], except: call.remoteUser) }

    private var transferField: some View {
        let people = transferSuggestions
        return VStack(spacing: 8) {
            TextField("Transfer to number or name", text: $transferTarget)
                .textFieldStyle(.roundedBorder)
                .focused($transferFocused)
                .onSubmit(transfer)
                .onChange(of: transferTarget) {
                    transferChoice = nil
                    notFound = false
                }
            if notFound {
                Text(Suggestion.notFound(transferTarget)).font(.system(size: 11)).foregroundStyle(Color.callRed)
            }
            CallSuggestions(people: people, highlighted: (transferChoice ?? Suggestion.toCall(transferTarget, from: people))?.id, showsPhone: false) {
                transferChoice = $0
            }
            HStack {
                Button("Cancel", action: closeTransfer)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Group {
                    Button("Call First", action: callFirst)
                        .help("Talk to them before handing over the call")
                    Button("Transfer", action: transfer)
                        .buttonStyle(.borderedProminent)
                        .help("Hand over the call right away")
                }
                .disabled(transferTarget.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .controlSize(.small)
        }
    }

    private func press(_ digit: Character) {
        dtmfDigits.append(digit)
        model.sendDTMF(digit, to: call.id)
    }

    private func transfer() {
        guard let number = takeTransferNumber() else { return }
        model.transfer(call.id, to: number)
    }

    /// The number to transfer to, closing the field. If a name isn't found, it stays open and says so.
    private func takeTransferNumber() -> String? {
        guard !transferTarget.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let number = transferChoice?.number ?? Suggestion.number(for: transferTarget, from: transferSuggestions) else {
            notFound = true
            return nil
        }
        closeTransfer()
        return number
    }

    private func closeTransfer() {
        showTransfer = false
        transferTarget = ""
        transferChoice = nil
        notFound = false
    }

    /// Puts this call on hold and dials the other person. The held call then offers to connect the two.
    private func callFirst() {
        guard let number = takeTransferNumber() else { return }
        model.call(number, from: call.accountID)
    }
}

private struct CallStatusText: View {
    var call: CallInfo

    var body: some View {
        switch call.phase {
        case .calling: Text("Calling…")
        case .ringing: Text("Ringing…")
        case .earlyMedia: Text("Connecting…")
        case .incoming: Text("Incoming call")
        case .active:
            HStack(spacing: 4) {
                if call.isPrivate {
                    Image(systemName: "lock.fill")
                        .imageScale(.small)
                        .help("Encrypted between your Mac and your phone service")
                        .accessibilityLabel("Encrypted")
                }
                if call.isOnHold {
                    Text("On Hold")
                } else if let since = call.connectedAt {
                    CallTimer(since: since)
                    if call.isRemoteOnHold { Text("· They put you on hold") }
                    if call.isMuted { Text("· Muted") }
                }
            }
        case .ended(let reason):
            Text(reason == .localHangup || reason == .remoteHangup ? "Call Ended" : reason.displayText)
        }
    }
}

// MARK: - Compact and held

private struct CompactCallCard: View {
    @Environment(PhoneModel.self) private var model
    var call: CallInfo
    var expand: () -> Void

    var body: some View {
        let contact = model.contacts.contact(for: call.remoteUser, account: call.accountID)
        Card {
            HStack(spacing: 10) {
                Avatar(name: model.personName(for: call) ?? "", imageData: contact?.thumbnail, size: 30)
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.displayName(for: call)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    CallStatusText(call: call).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button { model.toggleMute(call.id) } label: {
                    Image(systemName: call.isMuted ? "mic.slash.fill" : "mic.fill")
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(call.isMuted ? Color.white : Color.primary.opacity(0.1)))
                        .foregroundStyle(call.isMuted ? .black : .primary)
                }
                .buttonStyle(.plain)
                .help(call.isMuted ? "Unmute" : "Mute")
                .accessibilityLabel(call.isMuted ? "Unmute" : "Mute")
                Button(action: expand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.primary.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("Show controls")
                .accessibilityLabel("Show controls")
                BigCallButton(kind: .end, size: 30) { model.hangup(call.id) }
            }
            .padding(10)
        }
    }
}

private struct HeldCallRow: View {
    @Environment(PhoneModel.self) private var model
    var call: CallInfo

    var body: some View {
        Card {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Avatar(name: model.personName(for: call) ?? "", size: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(model.displayName(for: call)).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        CallStatusText(call: call).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Swap") { model.swap(to: call.id) }
                        .controlSize(.small)
                        .disabled(call.phase != .active)
                    BigCallButton(kind: .end, size: 26) { model.hangup(call.id) }
                }
                if let partner = model.transferPartner(for: call) {
                    let name = model.displayName(for: partner)
                    Button { model.transfer(call.id, toCall: partner.id) } label: {
                        Text("Transfer to \(name)").lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .disabled(partner.phase != .active || call.transfer == .inProgress)
                    .help("Connects \(model.displayName(for: call)) and \(name), and ends your part of the call")
                }
            }
            .padding(10)
        }
    }
}
