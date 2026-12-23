import Foundation

/// What a text message says, and what came with it.
public struct MessageBody: Equatable, Sendable {
    public enum Attachment: String, Codable, Sendable {
        case picture, video, audio, file
    }

    public var text = ""
    public var attachments: [Attachment] = []
    /// When they sent it, if it says so.
    var sent: Date?
    /// False if there was something in it that we have no idea about.
    var isUnderstood = true

    var isEmpty: Bool { text.trimmed.isEmpty && attachments.isEmpty }

    init(text: String = "", attachments: [Attachment] = [], isUnderstood: Bool = true) {
        self.text = text
        self.attachments = attachments
        self.isUnderstood = isUnderstood
    }

    /// `depth` is how many other parts this one is in.
    init(contentType: String?, encoding: String? = nil, body: Data, depth: Int = 0) {
        let fullType = contentType?.trimmed ?? ""
        let type = fullType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        switch type.prefix(while: { $0 != "/" }) {
        case "", "text": self.init(text: String(decoding: Self.decode(body, encoding), as: UTF8.self))
        case "image": self.init(attachments: [.picture])
        case "video": self.init(attachments: [.video])
        case "audio": self.init(attachments: [.audio])
        case _ where depth > 4: self.init(isUnderstood: false) // Nobody writes that. It could go on until we run out of stack.
        case "multipart":
            self.init(parts: Self.parts(of: body, contentType: fullType), alternatives: type == "multipart/alternative", depth: depth)
        default:
            if type == "message/cpim" {
                self.init(cpim: body, depth: depth)
            } else if type.contains("iscomposing") || type.contains("imdn") || type == "application/smil" {
                self.init() // Typing, receipts and the layout of a picture message aren't for reading.
            } else if type == "application/vnd.gsma.rcs-ft-http+xml" {
                self.init(attachments: [Self.sharedFile(String(decoding: body, as: UTF8.self))])
            } else if type.hasPrefix("application/"), !type.hasSuffix("xml"), type != "application/sdp" {
                self.init(attachments: [.file])
            } else {
                self.init(isUnderstood: false)
            }
        }
    }

    // MARK: - Several parts

    private init(parts: [Part], alternatives: Bool, depth: Int) {
        let contents = parts.map { (part: $0, content: MessageBody(contentType: $0.type, encoding: $0.encoding, body: $0.body, depth: depth + 1)) }
        if alternatives {
            // The same thing in several forms, of which plain text is the one we show best.
            let readable = contents.filter { !$0.content.isEmpty }
            let plain = readable.first { ($0.part.type ?? "text/plain").lowercased().hasPrefix("text/plain") }
            self = (plain ?? readable.last)?.content ?? MessageBody(isUnderstood: false)
        } else {
            self.init(text: contents.map(\.content.text.trimmed).filter { !$0.isEmpty }.joined(separator: "\n"),
                      attachments: contents.flatMap(\.content.attachments),
                      isUnderstood: !contents.isEmpty && contents.allSatisfy(\.content.isUnderstood))
        }
    }

    /// CPIM puts its own headers before the message.
    private init(cpim body: Data, depth: Int) {
        guard let blank = Self.blankLine(in: body) else {
            self.init(text: String(decoding: body, as: UTF8.self))
            return
        }
        let part = Part(Data(body[blank.upperBound...]))
        self.init(contentType: part.type, encoding: part.encoding, body: part.body, depth: depth + 1)
        for line in String(decoding: body[..<blank.lowerBound], as: UTF8.self).split(whereSeparator: \.isNewline) where line.lowercased().hasPrefix("datetime:") {
            sent = SentTime.cpim(String(line.dropFirst("datetime:".count)))
        }
    }

    private struct Part {
        var type: String?
        var encoding: String?
        var body: Data

        init(_ data: Data) {
            body = data
            if data.starts(with: Data("\r\n".utf8)) || data.starts(with: Data("\n".utf8)) { // No headers.
                body = Data(data.drop { $0 == 13 || $0 == 10 })
                return
            }
            let end = MessageBody.blankLine(in: data)
            let head = String(decoding: data[..<(end?.lowerBound ?? data.endIndex)], as: UTF8.self)
            // Some leave out the headers, and then this is what they wrote.
            guard head.lowercased().hasPrefix("content-") else { return }
            let unfolded = head.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n[ \t]+", with: " ", options: .regularExpression)
            for line in unfolded.split(separator: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = String(line[line.index(after: colon)...]).trimmed
                switch line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() {
                case "content-type": type = value
                case "content-transfer-encoding": encoding = value
                default: break
                }
            }
            body = end.map { Data(data[$0.upperBound...]) } ?? Data()
        }
    }

    private static func parts(of body: Data, contentType: String) -> [Part] {
        guard let match = contentType.range(of: "boundary=(\"[^\"]+\"|[^;\\s]+)", options: [.regularExpression, .caseInsensitive]) else { return [] }
        let boundary = contentType[match].dropFirst("boundary=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let marker = Data("--\(boundary)".utf8)
        var parts: [Part] = []
        var start: Data.Index?
        var from = body.startIndex
        while let found = body.range(of: marker, in: from..<body.endIndex) {
            from = found.upperBound
            guard found.lowerBound == body.startIndex || body[found.lowerBound - 1] == 10 else { continue }
            if let start { parts.append(Part(content(of: body, from: start, to: found.lowerBound))) }
            // The last one ends in two dashes.
            guard !body[found.upperBound...].starts(with: Data("--".utf8)) else { return parts }
            start = body[found.upperBound...].firstIndex(of: 10).map { $0 + 1 }
            if start == nil { break }
        }
        // It was cut off, so keep what there is.
        if let start, start < body.endIndex { parts.append(Part(content(of: body, from: start, to: body.endIndex))) }
        return parts
    }

    /// Without the line break that belongs to the next marker.
    private static func content(of body: Data, from start: Data.Index, to end: Data.Index) -> Data {
        guard start < end else { return Data() }
        var end = end
        if body[end - 1] == 10 { end -= 1 }
        if end > start, body[end - 1] == 13 { end -= 1 }
        return Data(body[start..<end])
    }

    private static func blankLine(in data: Data) -> Range<Data.Index>? {
        [data.range(of: Data("\r\n\r\n".utf8)), data.range(of: Data("\n\n".utf8))].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
    }

    // MARK: - Contents

    private static func decode(_ data: Data, _ encoding: String?) -> Data {
        switch encoding?.lowercased() {
        case "base64": return Data(base64Encoded: data, options: .ignoreUnknownCharacters) ?? data
        case "quoted-printable":
            var result = Data()
            var rest = data[...]
            while let byte = rest.popFirst() {
                guard byte == UInt8(ascii: "=") else { result.append(byte); continue }
                if rest.first == 10 { rest.removeFirst(); continue } // The line goes on.
                let code = rest.prefix(2)
                if code.elementsEqual([13, 10]) {
                    rest.removeFirst(2)
                } else if code.count == 2, let value = UInt8(String(decoding: code, as: UTF8.self), radix: 16) {
                    result.append(value)
                    rest.removeFirst(2)
                } else {
                    result.append(byte)
                }
            }
            return result
        default: return data
        }
    }

    /// Linphone and phones with RCS upload the file, and send a description of it.
    private static func sharedFile(_ description: String) -> Attachment {
        // A video comes with a picture of itself, so that's last.
        if description.contains("video/") { return .video }
        if description.contains("audio/") { return .audio }
        return description.contains("image/") ? .picture : .file
    }
}
