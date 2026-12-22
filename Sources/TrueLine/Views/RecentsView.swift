import SwiftUI
import TrueLineKit

struct RecentsView: View {
    @Environment(PhoneModel.self) private var model
    @State private var filter = Filter.all
    @State private var selection = Set<UUID>()
    @State private var search = ""

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", missed = "Missed"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if records.isEmpty {
                ContentUnavailableView {
                    Label(filter == .missed ? "No Missed Calls" : "No Recent Calls", systemImage: "clock")
                } description: {
                    Text(search.isEmpty ? "Calls you make and receive appear here." : "No calls match “\(search)”.")
                }
            } else {
                List(selection: $selection) {
                    ForEach(groups, id: \.0) { day, items in
                        Section(day) {
                            ForEach(items) { record in
                                RecentRow(record: record)
                                    .tag(record.id)
                                    .contextMenu { menu(for: record) }
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
                .contextMenu(forSelectionType: UUID.self) { _ in } primaryAction: { ids in
                    if let id = ids.first, let record = model.history.first(where: { $0.id == id }) {
                        model.call(record.remoteUser, from: record.accountID)
                    }
                }
                .onDeleteCommand { model.deleteRecords(selection) }
            }
        }
        .navigationTitle("Recents")
        .searchable(text: $search, placement: .toolbar, prompt: "Search")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
            }
            ToolbarItem {
                Menu {
                    Button("Delete Selected", role: .destructive) { model.deleteRecords(selection) }
                        .disabled(selection.isEmpty)
                    Button("Clear All Recents…", role: .destructive) { model.clearHistory() }
                        .disabled(model.history.isEmpty)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .onAppearOrReturn { model.markMissedSeenIfViewing() }
        .onChange(of: model.missedCount) { model.markMissedSeenIfViewing() }
    }

    private var records: [CallRecord] {
        model.history.filter { record in
            (filter == .all || record.isMissed)
                && (search.isEmpty
                    || model.displayName(for: record.remoteUser, name: record.remoteName).localizedCaseInsensitiveContains(search)
                    || record.remoteUser.contains(search))
        }
    }

    private var groups: [(String, [CallRecord])] {
        var result: [(String, [CallRecord])] = []
        for record in records {
            let day = Format.dayHeader(record.startedAt)
            if let last = result.last, last.0 == day {
                result[result.count - 1].1.append(record)
            } else {
                result.append((day, [record]))
            }
        }
        return result
    }

    @ViewBuilder
    private func menu(for record: CallRecord) -> some View {
        Button("Call \(PhoneNumber.pretty(record.remoteUser))") { model.call(record.remoteUser, from: record.accountID) }
        if !model.messagingAccounts.isEmpty {
            Button("Send Message") { model.startConversation(with: record.remoteUser) }
        }
        Button("Copy Number") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(record.remoteUser, forType: .string)
        }
        Divider()
        Button("Delete from Recents", role: .destructive) {
            model.deleteRecords(selection.contains(record.id) ? selection : [record.id])
        }
    }
}

private struct RecentRow: View {
    @Environment(PhoneModel.self) private var model
    var record: CallRecord
    @State private var hovering = false

    var body: some View {
        let name = model.displayName(for: record.remoteUser, name: record.remoteName)
        let contact = model.contacts.contact(for: record.remoteUser)
        HStack(spacing: 12) {
            Avatar(name: contact?.name ?? record.remoteName ?? "", imageData: contact?.thumbnail, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(record.isMissed ? Color.callRed : .primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.system(size: 9, weight: .bold))
                    Text(subtitle)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if hovering {
                HStack(spacing: 6) {
                    if !model.messagingAccounts.isEmpty {
                        RowIconButton(symbol: "message.fill", help: "Message") { model.startConversation(with: record.remoteUser) }
                    }
                    RowIconButton(symbol: "phone.fill", help: "Call back", tint: .callGreen) {
                        model.call(record.remoteUser, from: record.accountID)
                    }
                }
                .transition(.opacity)
            } else {
                Text(record.startedAt.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }

    private var icon: String {
        switch record.outcome {
        case .missed, .blocked: return "phone.arrow.down.left"
        default: return record.direction == .incoming ? "phone.arrow.down.left" : "phone.arrow.up.right"
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let label = model.contacts.label(for: record.remoteUser) {
            parts.append(label)
        } else if model.contacts.contact(for: record.remoteUser) == nil, record.remoteName != nil {
            parts.append(PhoneNumber.pretty(record.remoteUser))
        }
        switch record.outcome {
        case .answered: parts.append(Format.spokenDuration(record.duration))
        case .missed: parts.append(record.detail.map { "Missed: \($0)" } ?? "Missed")
        case .blocked: parts.append("Silenced by Do Not Disturb")
        case .declined: parts.append("Declined")
        case .busy: parts.append("Busy")
        case .cancelled: parts.append(record.detail ?? (record.direction == .outgoing ? "Cancelled" : "Missed"))
        case .failed: parts.append(record.detail ?? "Failed")
        }
        if model.accounts.count > 1, let account = model.account(record.accountID) { parts.append(account.title) }
        return parts.joined(separator: " · ")
    }
}

struct RowIconButton: View {
    var symbol: String
    var help: String
    var tint: Color = .accentColor
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(tint))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
