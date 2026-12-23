import Foundation

/// Texts that were typed but not sent yet, by conversation, and the message being written to someone new.
struct Drafts: Codable, Equatable {
    static let newMessage = "new"

    private var texts: [String: String] = [:]
    /// Who the new message is for: a number once they're chosen, and until then whatever has been typed.
    var recipient = "" {
        didSet { chosen = nil }
    }
    /// Optional, as drafts from earlier versions don't have it.
    private var chosen: Bool?
    var isRecipientChosen: Bool { chosen == true }

    /// Settles on a number, so that a name can't come to mean someone else.
    mutating func choose(_ number: String) {
        recipient = number
        chosen = true
    }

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
        choose(peer)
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
