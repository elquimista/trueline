import Foundation
import os
import Security
import TrueLineKit

// MARK: - Files

enum Storage {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Named after the app, so a dev build keeps its own data.
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "TrueLine"
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    private static let writeQueue = DispatchQueue(label: "app.trueline.storage", qos: .utility)

    static func save<T: Encodable>(_ value: T, to name: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return }
        let url = directory.appendingPathComponent(name)
        writeQueue.async { try? data.write(to: url, options: .atomic) }
    }

    /// Waits for everything saved so far to be on disk.
    static func flush() { writeQueue.sync {} }
}

// MARK: - Keychain

/// SIP passwords live in the login keychain. An item there trusts only the build
/// that created it (by its code signature), and any other build makes macOS ask
/// for the keychain password. So passwords are read at most once per launch, and
/// a build reading a password saved under a different signature saves it again,
/// which leaves one prompt per signing change rather than one per launch. Builds
/// signed with the same certificate share a designated requirement and never ask.
@MainActor
enum Keychain {
    private static let service = "app.trueline.sip-account"
    private static let ownersKey = "keychainOwners"
    private static let log = Logger(subsystem: "app.trueline.mac", category: "keychain")

    /// Passwords already read or written by this launch.
    private static var cache: [UUID: String] = [:]

    /// This build's designated requirement: stable across rebuilds signed with one
    /// certificate, a per-build code hash for ad-hoc builds.
    private static let currentOwner: String? = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { return nil }
        return text as String
    }()

    static func password(for account: UUID) -> String? {
        if let cached = cache[account] { return cached }
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else { return nil }
        cache[account] = password
        if let currentOwner, owners[account.uuidString] != currentOwner {
            log.notice("Re-saving SIP password under this build's signature")
            write(password, for: account)
        }
        return password
    }

    static func setPassword(_ password: String, for account: UUID) {
        cache[account] = password
        write(password, for: account)
    }

    static func deletePassword(for account: UUID) {
        cache[account] = nil
        SecItemDelete(baseQuery(account) as CFDictionary)
        var owners = owners
        owners[account.uuidString] = nil
        UserDefaults.standard.set(owners, forKey: ownersKey)
    }

    /// Replaces the item rather than updating it, so the new item's access list
    /// trusts the build that wrote it.
    private static func write(_ password: String, for account: UUID) {
        let query = baseQuery(account)
        let data = Data(password.utf8)
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "TrueLine SIP account"
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // The old item could not be removed: keep the password current at least.
            let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            log.error("Could not replace keychain item; updated it in place (\(updated))")
            return
        }
        guard status == errSecSuccess else {
            log.error("Saving SIP password failed: \(status)")
            return
        }
        if let currentOwner {
            var owners = owners
            owners[account.uuidString] = currentOwner
            UserDefaults.standard.set(owners, forKey: ownersKey)
        }
    }

    private static var owners: [String: String] {
        UserDefaults.standard.dictionary(forKey: ownersKey) as? [String: String] ?? [:]
    }

    private static func baseQuery(_ account: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.uuidString,
        ]
    }
}

// MARK: - Records

struct CallRecord: Codable, Identifiable, Hashable {
    enum Outcome: String, Codable {
        case answered, missed, declined, cancelled, busy, failed, blocked
    }

    var id: UUID
    var accountID: UUID
    var direction: CallDirection
    var remoteUser: String
    var remoteName: String?
    var remoteURI: String
    var startedAt: Date
    var connectedAt: Date?
    var endedAt: Date?
    var outcome: Outcome
    var detail: String?
    var seen: Bool = true

    var duration: TimeInterval {
        guard let connectedAt, let endedAt else { return 0 }
        return max(0, endedAt.timeIntervalSince(connectedAt))
    }

    /// Why a call was turned away without ringing.
    static let doNotDisturb = "Do Not Disturb", blockedCaller = "Blocked"

    var isFromBlockedCaller: Bool { outcome == .blocked && detail == Self.blockedCaller }

    /// Missing a blocked caller is the point, so those don't count.
    var isMissed: Bool { direction == .incoming && (outcome == .missed || outcome == .blocked) && !isFromBlockedCaller }
}

struct ChatMessage: Codable, Identifiable, Hashable {
    enum Status: Codable, Hashable {
        case sending, sent, received, failed(String)
    }

    var id: UUID
    var accountID: UUID
    var peer: String
    var peerName: String?
    var text: String
    var date: Date
    var isOutgoing: Bool
    var status: Status
    var isRead: Bool
    /// What came with it, which can't be shown yet. Nil for messages from before this was kept.
    var attachments: [MessageBody.Attachment]?

    /// "Picture", "2 pictures" or "Picture and file".
    var attachmentNote: String? {
        guard let attachments, let first = attachments.first else { return nil }
        guard attachments.count > 1 else { return first.rawValue.capitalized }
        if attachments.allSatisfy({ $0 == first }) { return first == .audio ? "\(attachments.count) audio files" : "\(attachments.count) \(first.rawValue)s" }
        var kinds: [String] = []
        for kind in attachments.map(\.rawValue) where !kinds.contains(kind) { kinds.append(kind) }
        let list = kinds.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return list.prefix(1).uppercased() + list.dropFirst()
    }

    /// For lists and notifications: "Picture: Look at this".
    var summary: String { [attachmentNote, text.isEmpty ? nil : text].compactMap { $0 }.joined(separator: ": ") }

    var conversationKey: String { Conversation.key(accountID: accountID, peer: peer) }
}

struct Conversation: Identifiable, Hashable {
    let id: String
    let accountID: UUID
    var peer: String
    var peerName: String?
    var lastMessage: ChatMessage
    var unreadCount: Int
    /// They have written, so there is something to mark as unread.
    var hasReceived: Bool

    static func key(accountID: UUID, peer: String) -> String {
        "\(accountID.uuidString)|\(PhoneNumber.matchKey(peer))"
    }
}
