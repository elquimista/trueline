import Foundation

// MARK: - Parameters

/// An ordered `;name=value` parameter list (URI, header or Via parameters).
public struct SIPParams: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var name: String
        public var value: String?
    }

    public var items: [Item]

    public init(_ items: [Item] = []) { self.items = items }

    /// Parses `a=b;c;d="e;f"` (without a leading `;`).
    public init<S: StringProtocol>(parsing string: S) {
        items = splitOutsideQuotes(string, separator: ";").map { part in
            if let eq = part.firstIndex(of: "=") {
                return Item(name: part[..<eq].trimmed, value: part[part.index(after: eq)...].trimmed)
            }
            return Item(name: part, value: nil)
        }
    }

    public func has(_ name: String) -> Bool {
        items.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func value(_ name: String) -> String? {
        items.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public mutating func set(_ name: String, _ value: String?) {
        if let i = items.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            items[i].value = value
        } else {
            items.append(Item(name: name, value: value))
        }
    }

    public mutating func remove(_ name: String) {
        items.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    public var isEmpty: Bool { items.isEmpty }

    public var description: String {
        items.map { ";" + $0.name + ($0.value.map { "=" + $0 } ?? "") }.joined()
    }
}

// MARK: - URI

/// A `sip:`, `sips:` or `tel:` URI.
public struct SIPURI: Equatable, CustomStringConvertible, Sendable {
    public var scheme: String
    public var user: String?
    public var password: String?
    public var host: String
    public var port: Int?
    public var params: SIPParams
    public var headers: String?

    public init(scheme: String = "sip", user: String?, host: String, port: Int? = nil, params: SIPParams = SIPParams()) {
        self.scheme = scheme
        self.user = user
        self.password = nil
        self.host = host
        self.port = port
        self.params = params
        self.headers = nil
    }

    public init?(_ string: String) {
        var s = Substring(string.trimmed)
        if s.hasPrefix("<"), s.hasSuffix(">") { s = s.dropFirst().dropLast() }
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let scheme = s[..<colon].lowercased()
        guard scheme == "sip" || scheme == "sips" || scheme == "tel" else { return nil }
        self.scheme = scheme
        s = s[s.index(after: colon)...]

        if let q = s.firstIndex(of: "?") {
            headers = String(s[s.index(after: q)...])
            s = s[..<q]
        } else {
            headers = nil
        }

        if scheme == "tel" {
            let parts = s.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            guard let number = parts.first, !number.isEmpty else { return nil }
            user = String(number)
            password = nil
            host = ""
            port = nil
            params = parts.count > 1 ? SIPParams(parsing: parts[1]) : SIPParams()
            return
        }

        if let at = s.firstIndex(of: "@") {
            let userinfo = s[..<at]
            if let c = userinfo.firstIndex(of: ":") {
                user = String(userinfo[..<c]).removingPercentEncoding ?? String(userinfo[..<c])
                password = String(userinfo[userinfo.index(after: c)...])
            } else {
                user = String(userinfo).removingPercentEncoding ?? String(userinfo)
                password = nil
            }
            s = s[s.index(after: at)...]
        } else {
            user = nil
            password = nil
        }

        let hostPort: Substring
        if let semi = s.firstIndex(of: ";") {
            hostPort = s[..<semi]
            params = SIPParams(parsing: s[s.index(after: semi)...])
        } else {
            hostPort = s
            params = SIPParams()
        }
        guard let hp = parseHostPort(hostPort) else { return nil }
        host = hp.host
        port = hp.port
    }

    public var transport: String? { params.value("transport")?.lowercased() }

    /// The URI without parameters or headers, used for display and matching.
    public var addressOfRecord: String {
        if scheme == "tel" { return user ?? "" }
        if let user { return "\(user)@\(host)" }
        return host
    }

    public var description: String {
        if scheme == "tel" { return "tel:\(user ?? "")\(params.description)" }
        var s = scheme + ":"
        if let user, !user.isEmpty {
            s += Self.escapeUser(user)
            if let password { s += ":" + password }
            s += "@"
        }
        s += formatHostPort(host, port)
        s += params.description
        if let headers { s += "?" + headers }
        return s
    }

    private static let userAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-_.!~*'()&=+$,;?/")
        return set
    }()

    static func escapeUser(_ user: String) -> String {
        user.addingPercentEncoding(withAllowedCharacters: userAllowed) ?? user
    }
}

// MARK: - Name-addr

/// `"Display Name" <sip:user@host>;tag=abc`
public struct NameAddr: Equatable, CustomStringConvertible, Sendable {
    public var displayName: String?
    public var uri: SIPURI
    public var params: SIPParams

    public init(displayName: String? = nil, uri: SIPURI, params: SIPParams = SIPParams()) {
        self.displayName = displayName
        self.uri = uri
        self.params = params
    }

    public init?(_ string: String) {
        var s = Substring(string.trimmed)
        var display: String?

        if s.first == "\"" {
            var name = ""
            var i = s.index(after: s.startIndex)
            var closed = false
            while i < s.endIndex {
                let ch = s[i]
                if ch == "\\" {
                    let next = s.index(after: i)
                    if next < s.endIndex { name.append(s[next]); i = s.index(after: next); continue }
                }
                if ch == "\"" { closed = true; i = s.index(after: i); break }
                name.append(ch)
                i = s.index(after: i)
            }
            guard closed else { return nil }
            display = name
            s = s[i...]
        }

        if let lt = s.firstIndex(of: "<") {
            if display == nil {
                let d = s[..<lt].trimmed
                display = d.isEmpty ? nil : d
            }
            guard let gt = s[lt...].firstIndex(of: ">"),
                  let uri = SIPURI(String(s[s.index(after: lt)..<gt])) else { return nil }
            self.uri = uri
            var rest = s[s.index(after: gt)...].trimmed
            if rest.hasPrefix(";") { rest.removeFirst() }
            params = SIPParams(parsing: rest)
        } else {
            let str = s.trimmed
            if let semi = str.firstIndex(of: ";") {
                guard let uri = SIPURI(String(str[..<semi])) else { return nil }
                self.uri = uri
                params = SIPParams(parsing: str[str.index(after: semi)...])
            } else {
                guard let uri = SIPURI(str) else { return nil }
                self.uri = uri
                params = SIPParams()
            }
        }
        displayName = display?.isEmpty == true ? nil : display
    }

    public var tag: String? {
        get { params.value("tag") }
        set {
            if let newValue { params.set("tag", newValue) } else { params.remove("tag") }
        }
    }

    public var withoutParams: NameAddr { NameAddr(displayName: displayName, uri: uri) }

    public var description: String {
        var s = ""
        if let displayName, !displayName.isEmpty { s = quoteDisplayName(displayName) + " " }
        return s + "<\(uri)>" + params.description
    }
}

// MARK: - Via

/// `SIP/2.0/UDP host:port;branch=z9hG4bK...;rport`
public struct Via: Equatable, CustomStringConvertible, Sendable {
    public var transport: String
    public var host: String
    public var port: Int?
    public var params: SIPParams

    public init?(_ string: String) {
        let s = string.trimmed
        guard let space = s.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return nil }
        let proto = s[..<space].split(separator: "/").map { $0.trimmed }
        guard proto.count == 3 else { return nil }
        transport = proto[2].uppercased()
        let rest = s[space...].trimmed
        let hostPort: String
        if let semi = rest.firstIndex(of: ";") {
            hostPort = String(rest[..<semi])
            params = SIPParams(parsing: rest[rest.index(after: semi)...])
        } else {
            hostPort = rest
            params = SIPParams()
        }
        guard let hp = parseHostPort(hostPort) else { return nil }
        host = hp.host
        port = hp.port
    }

    public var branch: String? { params.value("branch") }
    public var received: String? { params.value("received") }
    public var rport: Int? { params.value("rport").flatMap { Int($0) } }

    public var description: String {
        "SIP/2.0/\(transport) \(formatHostPort(host, port))\(params.description)"
    }
}
