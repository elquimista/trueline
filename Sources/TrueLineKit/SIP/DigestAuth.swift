import CryptoKit
import Foundation

/// An HTTP Digest challenge from WWW-Authenticate / Proxy-Authenticate (RFC 2617, RFC 8760).
struct DigestChallenge: Equatable {
    var realm: String
    var nonce: String
    var opaque: String?
    var algorithm: String          // as sent by the server, e.g. "MD5", "SHA-256"
    var algorithmWasSent: Bool
    var qopOptions: [String]
    var stale: Bool

    init?(header: String) {
        let t = header.trimmed
        guard t.count > 6, t.prefix(6).lowercased() == "digest" else { return nil }
        var fields: [String: String] = [:]
        for part in splitOutsideQuotes(t.dropFirst(6), separator: ",") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = part[..<eq].trimmed.lowercased()
            var value = part[part.index(after: eq)...].trimmed
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            fields[key] = value
        }
        guard let realm = fields["realm"], let nonce = fields["nonce"] else { return nil }
        self.realm = realm
        self.nonce = nonce
        opaque = fields["opaque"]
        algorithm = fields["algorithm"] ?? "MD5"
        algorithmWasSent = fields["algorithm"] != nil
        qopOptions = fields["qop"]?.split(separator: ",").map { $0.trimmed.lowercased() } ?? []
        stale = fields["stale"]?.lowercased() == "true"
    }

    var normalizedAlgorithm: String { algorithm.uppercased() }

    var isSupported: Bool {
        ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains(normalizedAlgorithm)
    }

    var prefersSHA256: Bool { normalizedAlgorithm.hasPrefix("SHA-256") }

    /// The value for an Authorization / Proxy-Authorization header.
    func authorization(method: String, uri: String, username: String, password: String,
                       nonceCount: Int = 1, cnonce: String, body: Data = Data()) -> String {
        let useSHA = normalizedAlgorithm.hasPrefix("SHA-256")
        let h: (String) -> String = { useSHA ? Self.sha256(Data($0.utf8)) : Self.md5(Data($0.utf8)) }

        var ha1 = h("\(username):\(realm):\(password)")
        if normalizedAlgorithm.hasSuffix("-SESS") { ha1 = h("\(ha1):\(nonce):\(cnonce)") }

        let qop: String? = qopOptions.contains("auth") ? "auth" : (qopOptions.contains("auth-int") ? "auth-int" : nil)
        let ha2: String
        if qop == "auth-int" {
            let bodyHash = useSHA ? Self.sha256(body) : Self.md5(body)
            ha2 = h("\(method):\(uri):\(bodyHash)")
        } else {
            ha2 = h("\(method):\(uri)")
        }

        let nc = String(format: "%08x", nonceCount)
        let response: String
        if let qop {
            response = h("\(ha1):\(nonce):\(nc):\(cnonce):\(qop):\(ha2)")
        } else {
            response = h("\(ha1):\(nonce):\(ha2)")
        }

        var parts = [
            "username=\"\(username)\"",
            "realm=\"\(realm)\"",
            "nonce=\"\(nonce)\"",
            "uri=\"\(uri)\"",
            "response=\"\(response)\"",
        ]
        if algorithmWasSent || useSHA { parts.append("algorithm=\(algorithm)") } else { parts.append("algorithm=MD5") }
        if let qop {
            parts.append("cnonce=\"\(cnonce)\"")
            parts.append("qop=\(qop)")
            parts.append("nc=\(nc)")
        }
        if let opaque { parts.append("opaque=\"\(opaque)\"") }
        return "Digest " + parts.joined(separator: ", ")
    }

    static func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - SIP trace

/// A rolling in-memory log of SIP traffic, shown in TrueLine's diagnostics window.
public final class SIPTrace: @unchecked Sendable {
    public static let shared = SIPTrace()

    public struct Entry: Identifiable, Sendable {
        public let id = UUID()
        public let date: Date
        public let outgoing: Bool
        public let remote: String
        public let account: String
        public let summary: String
        public let text: String
    }

    private let lock = UnfairLock()
    private var entries: [Entry] = []
    private let limit = 1500

    public func record(outgoing: Bool, remote: String, account: String, message: SIPMessage) {
        let summary: String
        switch message.kind {
        case .request(let method, let uri): summary = "\(method) \(uri)"
        case .response(let code, let reason): summary = "\(code) \(reason) (\(message.cseq?.method ?? ""))"
        }
        let entry = Entry(date: Date(), outgoing: outgoing, remote: remote, account: account,
                          summary: summary, text: SDPCrypto.hidingKeys(in: message.text))
        lock.withLock {
            entries.append(entry)
            if entries.count > limit { entries.removeFirst(entries.count - limit) }
        }
    }

    public func note(_ text: String, account: String) {
        let entry = Entry(date: Date(), outgoing: false, remote: "", account: account, summary: text, text: text)
        lock.withLock { entries.append(entry) }
    }

    public func snapshot() -> [Entry] { lock.withLock { entries } }

    public func clear() { lock.withLock { entries.removeAll() } }
}
