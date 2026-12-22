import Foundation

/// Names the call a new one takes the place of (RFC 3891). A transfer after talking first uses it to
/// connect the caller to someone who is already on the phone. The tags are as the recipient knows them.
struct Replaces: Equatable, CustomStringConvertible {
    var callID: String
    var toTag: String
    var fromTag: String
    /// Only take over a call that hasn't been answered yet.
    var earlyOnly = false

    init(callID: String, toTag: String, fromTag: String) {
        self.callID = callID
        self.toTag = toTag
        self.fromTag = fromTag
    }

    init?(_ value: String) {
        // It is copied from one message into another, so it must not be able to break out of its line.
        guard !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        let parts = value.split(separator: ";", maxSplits: 1)
        guard let id = parts.first?.trimmed, !id.isEmpty, !id.contains(" "), parts.count == 2 else { return nil }
        let params = SIPParams(parsing: parts[1])
        guard let to = params.value("to-tag"), let from = params.value("from-tag"), !to.isEmpty, !from.isEmpty else { return nil }
        callID = id
        toTag = to
        fromTag = from
        earlyOnly = params.has("early-only")
    }

    /// Finds it among the headers a Refer-To address carries (`Replaces=…&Require=…`).
    init?(uriHeaders: String) {
        for header in uriHeaders.split(separator: "&") {
            let pair = header.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].lowercased() == "replaces", let value = String(pair[1]).removingPercentEncoding else { continue }
            self.init(value)
            return
        }
        return nil
    }

    var description: String { "\(callID);to-tag=\(toTag);from-tag=\(fromTag)" + (earlyOnly ? ";early-only" : "") }

    /// The form that goes into a Refer-To address.
    var uriHeader: String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return "Replaces=" + (description.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }
}
