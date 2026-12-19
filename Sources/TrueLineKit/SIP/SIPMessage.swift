import Foundation

public struct SIPHeader: Equatable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// A SIP request or response (RFC 3261).
public struct SIPMessage: Sendable {
    public enum Kind: Equatable, Sendable {
        case request(method: String, uri: String)
        case response(code: Int, reason: String)
    }

    public var kind: Kind
    public var headers: [SIPHeader] = []
    public var body = Data()

    public init(method: String, uri: String) {
        kind = .request(method: method.uppercased(), uri: uri)
    }

    public init(code: Int, reason: String? = nil) {
        kind = .response(code: code, reason: reason ?? SIPStatus.reason(for: code))
    }

    // MARK: Start line

    public var isRequest: Bool {
        if case .request = kind { return true }
        return false
    }

    /// Request method, or the CSeq method for responses.
    public var method: String {
        if case .request(let m, _) = kind { return m }
        return cseq?.method ?? ""
    }

    public var requestURI: String? {
        if case .request(_, let uri) = kind { return uri }
        return nil
    }

    public var statusCode: Int {
        if case .response(let code, _) = kind { return code }
        return 0
    }

    public var reasonPhrase: String {
        if case .response(_, let reason) = kind { return reason }
        return ""
    }

    // MARK: Headers

    private static let compactForms: [String: String] = [
        "v": "via", "f": "from", "t": "to", "i": "call-id", "m": "contact", "l": "content-length",
        "c": "content-type", "k": "supported", "s": "subject", "e": "content-encoding", "o": "event",
        "u": "allow-events", "r": "refer-to", "b": "referred-by", "x": "session-expires",
    ]

    static func key(_ name: String) -> String {
        let lower = name.lowercased()
        return compactForms[lower] ?? lower
    }

    /// First value of a header (compact forms and case are handled).
    public func header(_ name: String) -> String? {
        let k = Self.key(name)
        return headers.first { Self.key($0.name) == k }?.value
    }

    /// Every raw value of a header, one per header line.
    public func allHeaders(_ name: String) -> [String] {
        let k = Self.key(name)
        return headers.filter { Self.key($0.name) == k }.map(\.value)
    }

    /// Every value of a list header (Via, Contact, Route...), splitting comma-separated entries.
    public func headerValues(_ name: String) -> [String] {
        allHeaders(name).flatMap { splitOutsideQuotes($0, separator: ",", respectAngles: true) }
    }

    public mutating func add(_ name: String, _ value: String) {
        headers.append(SIPHeader(name: name, value: value))
    }

    public mutating func set(_ name: String, _ value: String) {
        let k = Self.key(name)
        if let i = headers.firstIndex(where: { Self.key($0.name) == k }) {
            headers[i].value = value
            var j = headers.count - 1
            while j > i {
                if Self.key(headers[j].name) == k { headers.remove(at: j) }
                j -= 1
            }
        } else {
            add(name, value)
        }
    }

    public mutating func remove(_ name: String) {
        let k = Self.key(name)
        headers.removeAll { Self.key($0.name) == k }
    }

    // MARK: Convenience accessors

    public var callID: String? { header("Call-ID")?.trimmed }

    public var cseq: (number: Int, method: String)? {
        guard let v = header("CSeq") else { return nil }
        let parts = v.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2, let n = Int(parts[0]) else { return nil }
        return (n, parts[1].uppercased())
    }

    public var from: NameAddr? { header("From").flatMap(NameAddr.init) }
    public var to: NameAddr? { header("To").flatMap(NameAddr.init) }
    public var topVia: Via? { headerValues("Via").first.flatMap(Via.init) }
    public var contact: NameAddr? { headerValues("Contact").first.flatMap(NameAddr.init) }
    public var contentType: String? { header("Content-Type")?.lowercased() }
    public var bodyText: String { String(decoding: body, as: UTF8.self) }

    public var hasSDP: Bool {
        !body.isEmpty && (contentType?.contains("application/sdp") ?? false)
    }

    // MARK: Serialization

    public func serialized() -> Data {
        var s: String
        switch kind {
        case .request(let method, let uri): s = "\(method) \(uri) SIP/2.0\r\n"
        case .response(let code, let reason): s = "SIP/2.0 \(code) \(reason)\r\n"
        }
        for h in headers where Self.key(h.name) != "content-length" {
            s += "\(h.name): \(h.value)\r\n"
        }
        s += "Content-Length: \(body.count)\r\n\r\n"
        var data = Data(s.utf8)
        data.append(body)
        return data
    }

    public var text: String { String(decoding: serialized(), as: UTF8.self) }

    // MARK: Parsing

    private static let crlfcrlf = Data("\r\n\r\n".utf8)
    private static let lflf = Data("\n\n".utf8)

    /// Parses a complete message (one datagram or one stream frame).
    public static func parse(_ data: Data) -> SIPMessage? {
        let separator = data.range(of: crlfcrlf) ?? data.range(of: lflf)
        let head = separator.map { data[data.startIndex..<$0.lowerBound] } ?? data[...]
        guard var message = parseHead(head) else { return nil }
        if let separator {
            var body = Data(data[separator.upperBound...])
            if let length = message.header("Content-Length").flatMap({ Int($0.trimmed) }), length >= 0, length < body.count {
                body = body.prefix(length)
            }
            message.body = body
        }
        return message
    }

    private static func parseHead(_ head: Data.SubSequence) -> SIPMessage? {
        let text = String(decoding: head, as: UTF8.self)
        // Note: "\r\n" is a single Character in Swift, so split on isNewline rather than "\n".
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        while let first = lines.first, first.trimmed.isEmpty { lines.removeFirst() }
        guard let startLine = lines.first else { return nil }

        var message: SIPMessage
        if startLine.hasPrefix("SIP/2.0 ") {
            let parts = startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, let code = Int(parts[1]), (100...699).contains(code) else { return nil }
            message = SIPMessage(code: code, reason: parts.count > 2 ? String(parts[2]) : "")
        } else {
            let parts = startLine.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 3, parts[2].hasPrefix("SIP/2.0") else { return nil }
            message = SIPMessage(method: String(parts[0]), uri: String(parts[1]))
        }

        var current: SIPHeader?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" {
                current?.value += " " + line.trimmed
                continue
            }
            if let c = current { message.headers.append(c) }
            guard let colon = line.firstIndex(of: ":") else { current = nil; continue }
            current = SIPHeader(name: line[..<colon].trimmed, value: line[line.index(after: colon)...].trimmed)
        }
        if let c = current { message.headers.append(c) }
        return message
    }

    /// Pulls one complete message off a TCP/TLS byte stream, discarding CRLF keep-alives.
    static func nextStreamFrame(_ buffer: inout Data) -> Data? {
        var skip = 0
        for byte in buffer {
            if byte == 13 || byte == 10 { skip += 1 } else { break }
        }
        if skip > 0 { buffer = Data(buffer.dropFirst(skip)) }
        guard let separator = buffer.range(of: crlfcrlf) else { return nil }
        let headText = String(decoding: buffer[buffer.startIndex..<separator.lowerBound], as: UTF8.self)
        var contentLength = 0
        for line in headText.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmed.lowercased()
            if name == "content-length" || name == "l" {
                contentLength = Int(line[line.index(after: colon)...].trimmed) ?? 0
            }
        }
        let headLength = buffer.distance(from: buffer.startIndex, to: separator.upperBound)
        let total = headLength + max(0, contentLength)
        guard buffer.count >= total else { return nil }
        let frame = Data(buffer.prefix(total))
        buffer = Data(buffer.dropFirst(total))
        return frame
    }

    // MARK: Responses

    /// Builds a response that mirrors the request's Via, From, To, Call-ID and CSeq.
    public static func response(to request: SIPMessage, code: Int, reason: String? = nil, toTag: String? = nil) -> SIPMessage {
        var r = SIPMessage(code: code, reason: reason)
        for via in request.allHeaders("Via") { r.add("Via", via) }
        if (101...299).contains(code) {
            for rr in request.allHeaders("Record-Route") { r.add("Record-Route", rr) }
        }
        if let from = request.header("From") { r.add("From", from) }
        if var to = request.header("To") {
            if let toTag, code > 100, request.to?.tag == nil { to += ";tag=\(toTag)" }
            r.add("To", to)
        }
        if let callID = request.header("Call-ID") { r.add("Call-ID", callID) }
        if let cseq = request.header("CSeq") { r.add("CSeq", cseq) }
        return r
    }
}

public enum SIPStatus {
    public static func reason(for code: Int) -> String {
        switch code {
        case 100: return "Trying"
        case 180: return "Ringing"
        case 181: return "Call Is Being Forwarded"
        case 182: return "Queued"
        case 183: return "Session Progress"
        case 200: return "OK"
        case 202: return "Accepted"
        case 301: return "Moved Permanently"
        case 302: return "Moved Temporarily"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 406: return "Not Acceptable"
        case 407: return "Proxy Authentication Required"
        case 408: return "Request Timeout"
        case 410: return "Gone"
        case 415: return "Unsupported Media Type"
        case 420: return "Bad Extension"
        case 423: return "Interval Too Brief"
        case 480: return "Temporarily Unavailable"
        case 481: return "Call/Transaction Does Not Exist"
        case 482: return "Loop Detected"
        case 483: return "Too Many Hops"
        case 484: return "Address Incomplete"
        case 486: return "Busy Here"
        case 487: return "Request Terminated"
        case 488: return "Not Acceptable Here"
        case 489: return "Bad Event"
        case 491: return "Request Pending"
        case 500: return "Server Internal Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Server Time-out"
        case 600: return "Busy Everywhere"
        case 603: return "Decline"
        case 604: return "Does Not Exist Anywhere"
        case 606: return "Not Acceptable"
        default: return "Unknown"
        }
    }
}
