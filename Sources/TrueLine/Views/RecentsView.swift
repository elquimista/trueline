import SwiftUI
import TrueLineKit

struct RecentsView: View {
    @Environment(PhoneModel.self) private var model
    @State private var filter = Filter.all
    @State private var selection = Set<UUID>()
    @State private var search = ""
    @State private var searching = false
    @State private var confirmingClear = false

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
                    ForEach(days, id: \.0) { day, groups in
                        Section(day) {
                            ForEach(groups) { group in
                                RecentRow(group: group)
                                    .tag(group.id)
                                    .contextMenu { menu(for: group) }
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
                .onDeleteCommand { delete(selection) }
            }
        }
        .navigationTitle("Recents")
        .searchable(text: $search, isPresented: $searching, placement: .toolbar, prompt: "Search")
        .focusedSceneValue(\.find) { searching = true }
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
                    Button("Delete Selected", role: .destructive) { delete(selection) }
                        .disabled(selection.isEmpty)
                    Button("Clear All Recents…", role: .destructive) { confirmingClear = true }
                        .disabled(model.history.isEmpty)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .alert("Clear all recents?", isPresented: $confirmingClear) {
            Button("Clear All", role: .destructive) { model.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your whole call history will be deleted from this Mac. You can't undo this.")
        }
        .onAppearOrReturn { model.markMissedSeenIfViewing() }
        .onChange(of: model.missedCount) { model.markMissedSeenIfViewing() }
    }

    private var records: [CallRecord] {
        model.history.filter { record in
            (filter == .all || record.isMissed)
                && (search.isEmpty
                    || MessageSearch.person(model.displayName(for: record),
                                            number: record.remoteUser, matches: search))
        }
    }

    private var days: [(String, [CallGroup])] {
        var result: [(String, [CallGroup])] = []
        for group in CallGroup.groups(records) {
            let day = Format.dayHeader(group.latest.startedAt)
            if let last = result.last, last.0 == day {
                result[result.count - 1].1.append(group)
            } else {
                result.append((day, [group]))
            }
        }
        return result
    }

    /// Deletes every call in the groups with these ids.
    private func delete(_ ids: Set<UUID>) {
        model.deleteRecords(Set(CallGroup.groups(records).filter { ids.contains($0.id) }.flatMap(\.callIDs)))
    }

    @ViewBuilder
    private func menu(for group: CallGroup) -> some View {
        let record = group.latest
        Button("Call \(PhoneNumber.pretty(record.remoteUser))") { model.call(record.remoteUser, from: record.accountID) }
        if !model.messagingAccounts.isEmpty {
            Button("Send Message") { model.startConversation(with: record.remoteUser, from: record.accountID) }
        }
        Button("Copy Number") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(record.remoteUser, forType: .string)
        }
        if let contact = model.newContact(for: record.remoteUser, name: record.remoteName, account: record.accountID) {
            Button("Add to Contacts…") { model.editedContact = contact }
        }
        Divider()
        if model.isBlocked(record.remoteUser) {
            Button("Unblock Caller") { model.changeBlockList { $0.unblock(record.remoteUser) } }
        } else if BlockList.canBlock(record.remoteUser) {
            Button("Block Caller…") { model.askToBlock([record.remoteUser], name: model.displayName(for: record)) }
        }
        Button("Delete from Recents", role: .destructive) {
            delete(selection.contains(group.id) ? selection : [group.id])
        }
    }
}

private struct RecentRow: View {
    @Environment(PhoneModel.self) private var model
    var group: CallGroup
    @State private var hovering = false

    private var record: CallRecord { group.latest }

    var body: some View {
        let name = model.displayName(for: record)
        let contact = model.contacts.contact(for: record.remoteUser, account: record.accountID)
        HStack(spacing: 12) {
            Avatar(name: model.personName(for: record) ?? "", imageData: contact?.thumbnail, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title(name))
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
            // Otherwise the line starts at the first text in the row, which may be the avatar's initials.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer()
            if hovering {
                HStack(spacing: 6) {
                    if !model.messagingAccounts.isEmpty {
                        RowIconButton(symbol: "message.fill", help: "Message") { model.startConversation(with: record.remoteUser, from: record.accountID) }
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
        .help(group.calls.count > 1 ? group.calls.map { $0.startedAt.formatted(date: .omitted, time: .shortened) }.joined(separator: ", ") : "")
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
        if let label = model.contacts.label(for: record.remoteUser, account: record.accountID) {
            parts.append(label)
        } else if model.contacts.contact(for: record.remoteUser, account: record.accountID) == nil, model.personName(for: record) != nil {
            parts.append(PhoneNumber.pretty(record.remoteUser))
        }
        switch record.outcome {
        case .answered: parts.append(Format.spokenDuration(record.duration))
        case .missed: parts.append(record.detail.map { "Missed: \($0)" } ?? "Missed")
        case .blocked: parts.append(record.isFromBlockedCaller ? "Blocked" : "Silenced by Do Not Disturb")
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
