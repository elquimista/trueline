import SwiftUI
import TrueLineKit

/// The menu bar extra: status, quick dial, live calls and recents.
struct MenuBarView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.controlActiveState) private var activeState
    @State private var number = ""
    @State private var notFound = false
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        let people = suggestions
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                AppGlyph(size: 22)
                Text("TrueLine").font(.system(size: 13, weight: .semibold))
                Spacer()
                let status = model.statusSummary
                Label(status.text, systemImage: "circle.fill")
                    .labelStyle(StatusLabelStyle(color: status.color))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                TextField("Number or name", text: $number)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(call)
                Button(action: call) {
                    Image(systemName: "phone.fill")
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.callGreen))
                }
                .buttonStyle(.plain)
                .disabled(number.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if notFound {
                Text(Suggestion.notFound(number)).font(.system(size: 11)).foregroundStyle(Color.callRed)
            }
            CallSuggestions(people: people, highlighted: Suggestion.toCall(number, from: people)?.id, showsPhone: false) { call($0.number, from: $0.accountID) }

            if !model.calls.isEmpty {
                Divider()
                ForEach(model.calls.filter { !$0.phase.isEnded }) { call in
                    HStack {
                        Image(systemName: call.phase == .incoming ? "phone.arrow.down.left.fill" : "phone.fill")
                            .foregroundStyle(Color.callGreen)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(model.displayName(for: call)).font(.system(size: 12, weight: .medium))
                            if let since = call.connectedAt, call.phase == .active {
                                CallTimer(since: since).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if call.phase == .incoming {
                            Button("Answer") { model.answer(call.id) }.controlSize(.small)
                        }
                        Button { model.hangup(call.id) } label: {
                            Image(systemName: "phone.down.fill").foregroundStyle(Color.callRed)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            let recents = Array(CallGroup.groups(Array(model.history.lazy.filter { !$0.isFromBlockedCaller }.prefix(50))).prefix(5))
            if !recents.isEmpty && people.isEmpty {
                Divider()
                Text("Recents").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ForEach(recents) { group in
                    let record = group.latest
                    Button {
                        model.call(record.remoteUser, from: record.accountID)
                    } label: {
                        HStack {
                            Image(systemName: record.direction == .incoming ? "phone.arrow.down.left" : "phone.arrow.up.right")
                                .font(.system(size: 10))
                                .foregroundStyle(record.isMissed ? Color.callRed : .secondary)
                                .frame(width: 14)
                            Text(group.title(model.displayName(for: record)))
                                .foregroundStyle(record.isMissed ? Color.callRed : .primary)
                                .lineLimit(1)
                            Spacer()
                            Text(Format.relativeDay(record.startedAt)).foregroundStyle(.secondary)
                        }
                        .font(.system(size: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()
            Toggle("Do Not Disturb", isOn: $model.doNotDisturb)
                .toggleStyle(.switch)
                .controlSize(.small)
            HStack {
                Button("Open TrueLine") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }
                Spacer()
                Button("Settings…") {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
        }
        .padding(12)
        .frame(width: 330)
        .onAppear { focused = true }
        // The first time it opens, the window can't take the focus yet when it appears.
        .onChange(of: activeState) { if activeState == .key { focused = true } }
        .onChange(of: number) { notFound = false }
    }

    private func call() {
        guard !number.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let people = suggestions
        guard let found = Suggestion.number(for: number, from: people) else {
            notFound = true
            return
        }
        call(found, from: Suggestion.toCall(number, from: people)?.accountID)
    }

    private var suggestions: [Suggestion] {
        model.callSuggestions(for: number, limit: 3, accounts: model.accountsToSearch(first: model.defaultAccountID))
    }

    /// `account` is the one that knows them, if any.
    private func call(_ found: String, from account: UUID?) {
        model.call(found, from: account)
        number = ""
    }
}

private struct StatusLabelStyle: LabelStyle {
    var color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(color).font(.system(size: 6))
            configuration.title
        }
    }
}

// MARK: - SIP log

struct DiagnosticsView: View {
    @State private var entries: [SIPTrace.Entry] = []
    @State private var selection: UUID?
    @State private var filter = ""
    @State private var paused = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        HSplitView {
            List(filtered, selection: $selection) { entry in
                HStack(spacing: 6) {
                    Image(systemName: entry.remote.isEmpty ? "info.circle" : (entry.outgoing ? "arrow.up.right" : "arrow.down.left"))
                        .foregroundStyle(entry.outgoing ? Color.blue : Color.green)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.summary).font(.system(size: 11.5, design: .monospaced)).lineLimit(1)
                        Text("\(entry.date.formatted(.dateTime.hour().minute().second())) · \(entry.account) · \(entry.remote)")
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .tag(entry.id)
            }
            .frame(minWidth: 300, idealWidth: 360)

            ScrollView {
                Text(entries.first(where: { $0.id == selection })?.text ?? "Select a message")
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(minWidth: 400)
        }
        .navigationTitle("SIP Log")
        .searchable(text: $filter, prompt: "Filter")
        .toolbar {
            Toggle(isOn: $paused) { Label("Pause", systemImage: paused ? "play.fill" : "pause.fill") }
            Button { copyAll() } label: { Label("Copy All", systemImage: "doc.on.doc") }
            Button {
                SIPTrace.shared.clear()
                entries = []
            } label: { Label("Clear", systemImage: "trash") }
        }
        .onAppear { entries = SIPTrace.shared.snapshot() }
        .onReceive(timer) { _ in if !paused { entries = SIPTrace.shared.snapshot() } }
    }

    private var filtered: [SIPTrace.Entry] {
        let list = filter.isEmpty ? entries : entries.filter { $0.text.localizedCaseInsensitiveContains(filter) }
        return list.reversed()
    }

    private func copyAll() {
        let text = filtered.reversed().map { "[\($0.date.formatted(.iso8601))] \($0.outgoing ? "→" : "←") \($0.remote)\n\($0.text)" }
            .joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
