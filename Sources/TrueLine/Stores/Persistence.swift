import Foundation
import Security
import TrueLineKit

// MARK: - Files

enum Storage {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("TrueLine", isDirectory: true)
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
}

// MARK: - Keychain

enum Keychain {
    private static let service = "app.trueline.sip-account"

    static func password(for account: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setPassword(_ password: String, for account: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.uuidString,
        ]
        let data = Data(password.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "TrueLine SIP account"
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func deletePassword(for account: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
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

    var isMissed: Bool { direction == .incoming && (outcome == .missed || outcome == .blocked) }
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

    var conversationKey: String { Conversation.key(accountID: accountID, peer: peer) }
}

struct Conversation: Identifiable, Hashable {
    let id: String
    let accountID: UUID
    var peer: String
    var peerName: String?
    var lastMessage: ChatMessage
    var unreadCount: Int

    static func key(accountID: UUID, peer: String) -> String {
        "\(accountID.uuidString)|\(PhoneNumber.matchKey(peer))"
    }
}
