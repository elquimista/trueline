import Foundation

/// Texts that were typed but not sent yet, by conversation, and the message being written to someone new.
struct Drafts: Codable, Equatable {
    static let newMessage = "new"

    private var texts: [String: String] = [:]
    /// Who the new message is for.
    var recipient = ""

    subscript(key: String) -> String {
        get { texts[key] ?? "" }
        set { texts[key] = newValue.isEmpty ? nil : newValue }
    }

    /// Prepares the new message for `peer`, or continues the unfinished one when that's empty.
    /// `key` gives a person's conversation, which holds on to what was meant for them: it must
    /// never end up in a message to somebody else.
    mutating func startNewMessage(to peer: String, key: (String) -> String) {
        if peer.isEmpty {
            if self[Self.newMessage].isEmpty { recipient = "" }
            return
        }
        if !recipient.isEmpty, key(recipient) != key(peer) {
            if !self[Self.newMessage].isEmpty { self[key(recipient)] = self[Self.newMessage] }
            self[Self.newMessage] = ""
        }
        recipient = peer
        if self[Self.newMessage].isEmpty {
            self[Self.newMessage] = self[key(peer)]
            self[key(peer)] = ""
        }
    }

    mutating func clearNewMessage() {
        self[Self.newMessage] = ""
        recipient = ""
    }
}
