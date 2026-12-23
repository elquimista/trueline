import Foundation

/// Texts to decline a call with.
enum QuickReply {
    static let texts = ["Can't talk now, I'll call you back", "I'm in a meeting", "Text me instead"]

    /// Whether a text could reach whoever is on a call. Nobody is behind a hidden number, voicemail or a code like *97.
    static func canReach(_ user: String, voicemail: String) -> Bool {
        !user.isEmpty && user != voicemail && !user.contains { "*#".contains($0) } && !KnownNames.withheld.contains(user.lowercased())
    }
}
