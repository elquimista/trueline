import Foundation

// MARK: - Codecs and directions

/// Audio codecs TrueLine speaks.
public enum AudioCodec: String, Codable, CaseIterable, Identifiable, Sendable {
    case opus
    case pcmu
    case pcma

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .opus: return "Opus (HD voice)"
        case .pcmu: return "G.711 μ-law"
        case .pcma: return "G.711 A-law"
        }
    }

    public var shortName: String {
        switch self {
        case .opus: return "Opus"
        case .pcmu: return "G.711μ"
        case .pcma: return "G.711a"
        }
    }

    var encodingName: String {
        switch self {
        case .opus: return "opus"
        case .pcmu: return "PCMU"
        case .pcma: return "PCMA"
        }
    }

    var clockRate: Int { self == .opus ? 48000 : 8000 }
    var rtpmapChannels: Int? { self == .opus ? 2 : nil }
    var staticPayloadType: Int? {
        switch self {
        case .pcmu: return 0
        case .pcma: return 8
        case .opus: return nil
        }
    }
    var offerPayloadType: Int { staticPayloadType ?? 111 }
    /// RTP timestamp increment for a 20 ms frame.
    var samplesPerFrame: Int { clockRate / 50 }

    static func matching(encoding: String, clockRate: Int) -> AudioCodec? {
        allCases.first { $0.encodingName.caseInsensitiveCompare(encoding) == .orderedSame && $0.clockRate == clockRate }
    }
}

public enum MediaDirection: String, Sendable {
    case sendrecv, sendonly, recvonly, inactive

    var sends: Bool { self == .sendrecv || self == .sendonly }
    var receives: Bool { self == .sendrecv || self == .recvonly }

    /// The direction seen from the other side.
    var reversed: MediaDirection {
        switch self {
        case .sendonly: return .recvonly
        case .recvonly: return .sendonly
        default: return self
        }
    }

    init(sends: Bool, receives: Bool) {
        switch (sends, receives) {
        case (true, true): self = .sendrecv
        case (true, false): self = .sendonly
        case (false, true): self = .recvonly
        case (false, false): self = .inactive
        }
    }
}

/// The outcome of an offer/answer exchange for the audio stream.
public struct NegotiatedAudio: Equatable, Sendable {
    public var codec: AudioCodec
    public var payloadType: Int
    public var dtmfPayloadType: Int?
    public var dtmfClockRate: Int
    public var remoteAddress: String
    public var remotePort: Int
    /// What we do: `.sendrecv`, `.sendonly` when we hold, `.recvonly` when the far end holds, ...
    public var direction: MediaDirection
    /// True when the far end put us on hold.
    public var remoteHold: Bool
    /// Keys for both directions, when the audio is encrypted.
    var encryption: EncryptedAudio?
}

/// How an encrypted stream was agreed.
struct EncryptedAudio: Equatable, Sendable {
    var profile: RTPProfile
    /// Which of the offered `a=crypto` lines was taken.
    var tag: Int
    var keys: SRTPKeyPair
}

/// The transport named on an `m=` line.
enum RTPProfile: String, Sendable {
    case plain = "RTP/AVP"
    case secure = "RTP/SAVP"
}

/// One `a=crypto` line (RFC 4568): a protection profile and the key its sender will use.
struct SDPCrypto: Equatable, Sendable {
    var tag: Int
    var key: SRTPKey

    init(tag: Int, key: SRTPKey) {
        self.tag = tag
        self.key = key
    }

    /// Nil for anything TrueLine can't honor exactly, so the line is passed over.
    init?(_ value: String) {
        let parts = value.split(separator: " ")
        guard parts.count >= 3, let tag = Int(parts[0]), let suite = SRTPSuite(rawValue: parts[1].uppercased()),
              parts[2].lowercased().hasPrefix("inline:"),
              // A window size hint is harmless; other options change how packets are made.
              parts.dropFirst(3).allSatisfy({ $0.uppercased().hasPrefix("WSH=") }) else { return nil }
        // inline:<key and salt>[|lifetime][|identifier:length]
        let fields = parts[2].dropFirst("inline:".count).split(separator: "|")
        guard let encoded = fields.first, let secret = Data(base64Encoded: String(encoded)),
              secret.count == SRTPKey.keyLength + SRTPKey.saltLength else { return nil }
        var identifierLength = 0
        if let identifier = fields.dropFirst().first(where: { $0.contains(":") }) {
            guard let length = Int(identifier.split(separator: ":").last ?? ""), (1...128).contains(length) else { return nil }
            identifierLength = length
        }
        self.tag = tag
        key = SRTPKey(suite: suite, key: Data(secret.prefix(SRTPKey.keyLength)), salt: Data(secret.suffix(SRTPKey.saltLength)),
                      identifierLength: identifierLength)
    }

    var attribute: SDPAttribute {
        SDPAttribute(name: "crypto", value: "\(tag) \(key.suite.rawValue) inline:\((key.key + key.salt).base64EncodedString())")
    }

    /// The text with every key blanked out, for the SIP log.
    static func hidingKeys(in text: String) -> String {
        text.replacing(#/(?i)inline:[^\s|;]+/#, with: "inline:(hidden)")
    }
}

// MARK: - Session description

public struct SDPAttribute: Equatable, Sendable {
    public var name: String
    public var value: String?
}

public struct SDPMedia: Equatable, Sendable {
    public var type: String
    public var port: Int
    public var proto: String
    public var formats: [String]
    public var connection: String?
    public var attributes: [SDPAttribute] = []

    func attributeValues(_ name: String) -> [String] {
        attributes.filter { $0.name == name }.compactMap(\.value)
    }

    var crypto: [SDPCrypto] { attributeValues("crypto").compactMap { SDPCrypto($0) } }

    func hasAttribute(_ name: String) -> Bool { attributes.contains { $0.name == name } }

    /// rtpmap for a payload type: (encoding, clock rate, channels).
    func rtpmap(_ pt: String) -> (String, Int, Int?)? {
        for v in attributeValues("rtpmap") {
            let parts = v.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0] == pt else { continue }
            let enc = parts[1].split(separator: "/")
            guard enc.count >= 2, let rate = Int(enc[1]) else { return nil }
            return (String(enc[0]), rate, enc.count > 2 ? Int(enc[2]) : nil)
        }
        switch pt {
        case "0": return ("PCMU", 8000, nil)
        case "8": return ("PCMA", 8000, nil)
        case "9": return ("G722", 8000, nil)
        case "18": return ("G729", 8000, nil)
        default: return nil
        }
    }

    var direction: MediaDirection? {
        for a in attributes {
            if let d = MediaDirection(rawValue: a.name) { return d }
        }
        return nil
    }
}

public struct SessionDescription: Equatable, Sendable {
    public var originUser = "-"
    public var sessionID: UInt64
    public var sessionVersion: UInt64
    public var originAddress: String
    public var sessionName = "TrueLine"
    public var connection: String?
    public var attributes: [SDPAttribute] = []
    public var media: [SDPMedia] = []

    public init(sessionID: UInt64, sessionVersion: UInt64, originAddress: String) {
        self.sessionID = sessionID
        self.sessionVersion = sessionVersion
        self.originAddress = originAddress
    }

    public init?(parsing text: String) {
        sessionID = 0
        sessionVersion = 0
        originAddress = "0.0.0.0"
        var sawVersion = false
        var current: SDPMedia?

        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmed
            guard line.count >= 2, line[line.index(after: line.startIndex)] == "=" else { continue }
            let type = line.first!
            let value = String(line.dropFirst(2))
            switch type {
            case "v":
                sawVersion = true
            case "o":
                let p = value.split(separator: " ")
                if p.count >= 6 {
                    originUser = String(p[0])
                    sessionID = UInt64(p[1]) ?? 0
                    sessionVersion = UInt64(p[2]) ?? 0
                    originAddress = String(p[5])
                }
            case "s":
                sessionName = value
            case "c":
                let p = value.split(separator: " ")
                let address = p.count >= 3 ? String(p[2].split(separator: "/").first ?? "") : nil
                if current != nil { current?.connection = address } else { connection = address }
            case "m":
                if let m = current { media.append(m) }
                let p = value.split(separator: " ").map(String.init)
                guard p.count >= 3 else { current = nil; continue }
                current = SDPMedia(type: p[0], port: Int(p[1].split(separator: "/").first ?? "") ?? 0,
                                   proto: p[2], formats: Array(p.dropFirst(3)))
            case "a":
                let attr: SDPAttribute
                if let colon = value.firstIndex(of: ":") {
                    attr = SDPAttribute(name: String(value[..<colon]), value: String(value[value.index(after: colon)...]))
                } else {
                    attr = SDPAttribute(name: value, value: nil)
                }
                if current != nil { current?.attributes.append(attr) } else { attributes.append(attr) }
            default:
                break
            }
        }
        if let m = current { media.append(m) }
        guard sawVersion else { return nil }
    }

    public var text: String {
        let addrType: (String) -> String = { $0.contains(":") ? "IP6" : "IP4" }
        var lines = [
            "v=0",
            "o=\(originUser) \(sessionID) \(sessionVersion) IN \(addrType(originAddress)) \(originAddress)",
            "s=\(sessionName)",
        ]
        if let connection { lines.append("c=IN \(addrType(connection)) \(connection)") }
        lines.append("t=0 0")
        for a in attributes { lines.append("a=\(a.name)" + (a.value.map { ":\($0)" } ?? "")) }
        for m in media {
            lines.append("m=\(m.type) \(m.port) \(m.proto) \(m.formats.joined(separator: " "))")
            if let c = m.connection { lines.append("c=IN \(addrType(c)) \(c)") }
            for a in m.attributes { lines.append("a=\(a.name)" + (a.value.map { ":\($0)" } ?? "")) }
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    var direction: MediaDirection? {
        for a in attributes {
            if let d = MediaDirection(rawValue: a.name) { return d }
        }
        return nil
    }
}

// MARK: - Offer / answer

enum SDPNegotiator {
    static let dtmfPT8k = 101
    static let dtmfPT48k = 100

    /// An offer of encryption. With the plain profile it is only a suggestion, which the far end may ignore.
    struct CryptoOffer: Equatable {
        var profile: RTPProfile
        var crypto: SDPCrypto
    }

    /// Builds our audio offer.
    static func offer(sessionID: UInt64, version: UInt64, address: String, port: Int, codecs: [AudioCodec],
                      direction: MediaDirection, crypto: CryptoOffer? = nil) -> SessionDescription {
        var sdp = SessionDescription(sessionID: sessionID, sessionVersion: version, originAddress: address)
        sdp.connection = address
        var formats = codecs.map { String($0.offerPayloadType) }
        var attrs: [SDPAttribute] = []
        for codec in codecs {
            let pt = codec.offerPayloadType
            let channels = codec.rtpmapChannels.map { "/\($0)" } ?? ""
            attrs.append(SDPAttribute(name: "rtpmap", value: "\(pt) \(codec.encodingName)/\(codec.clockRate)\(channels)"))
            if codec == .opus {
                attrs.append(SDPAttribute(name: "fmtp", value: "\(pt) maxplaybackrate=48000;sprop-maxcapturerate=48000;stereo=0;sprop-stereo=0;useinbandfec=0"))
            }
        }
        if codecs.contains(.opus) {
            formats.append(String(dtmfPT48k))
            attrs.append(SDPAttribute(name: "rtpmap", value: "\(dtmfPT48k) telephone-event/48000"))
            attrs.append(SDPAttribute(name: "fmtp", value: "\(dtmfPT48k) 0-16"))
        }
        formats.append(String(dtmfPT8k))
        attrs.append(SDPAttribute(name: "rtpmap", value: "\(dtmfPT8k) telephone-event/8000"))
        attrs.append(SDPAttribute(name: "fmtp", value: "\(dtmfPT8k) 0-16"))
        attrs.append(SDPAttribute(name: "ptime", value: "20"))
        attrs.append(SDPAttribute(name: "maxptime", value: "60"))
        if let crypto { attrs.append(crypto.crypto.attribute) }
        attrs.append(SDPAttribute(name: direction.rawValue, value: nil))
        sdp.media = [SDPMedia(type: "audio", port: port, proto: (crypto?.profile ?? .plain).rawValue, formats: formats, attributes: attrs)]
        return sdp
    }

    /// Answers a remote offer. Returns nil when there is no usable audio stream (respond 488).
    /// `localKey` gives the key we send with, which stays the same for the whole call.
    static func answer(to offer: SessionDescription, sessionID: UInt64, version: UInt64, address: String,
                       port: Int, codecs: [AudioCodec], localHold: Bool, encryption: MediaEncryption = .off,
                       localKey: (SRTPSuite) -> SRTPKey = SRTPKey.random) -> (SessionDescription, NegotiatedAudio)? {
        var sdp = SessionDescription(sessionID: sessionID, sessionVersion: version, originAddress: address)
        sdp.connection = address
        var negotiated: NegotiatedAudio?
        let chosen = chooseStream(in: offer, codecs: codecs, encryption: encryption)

        for (index, m) in offer.media.enumerated() {
            if let chosen, index == chosen.index, let pick = pickCodec(from: m, supported: codecs) {
                let remoteDir = m.direction ?? offer.direction ?? .sendrecv
                let remoteAddress = m.connection ?? offer.connection ?? "0.0.0.0"
                // The far end holds us when it stops receiving (a=sendonly / a=inactive / c=0.0.0.0).
                let remoteHold = !remoteDir.receives || remoteAddress == "0.0.0.0"
                let wanted = MediaDirection(sends: !localHold, receives: true)
                let offered = remoteDir.reversed
                let ours = MediaDirection(sends: wanted.sends && offered.sends, receives: wanted.receives && offered.receives)
                let dtmf = pickDTMF(from: m, clockRate: pick.codec.clockRate)

                var formats = [String(pick.pt)]
                var attrs = [SDPAttribute(name: "rtpmap", value: "\(pick.pt) \(pick.codec.encodingName)/\(pick.codec.clockRate)" + (pick.codec.rtpmapChannels.map { "/\($0)" } ?? ""))]
                if pick.codec == .opus {
                    attrs.append(SDPAttribute(name: "fmtp", value: "\(pick.pt) maxplaybackrate=48000;stereo=0;useinbandfec=0"))
                }
                if let dtmf {
                    formats.append(String(dtmf.pt))
                    attrs.append(SDPAttribute(name: "rtpmap", value: "\(dtmf.pt) telephone-event/\(dtmf.rate)"))
                    attrs.append(SDPAttribute(name: "fmtp", value: "\(dtmf.pt) 0-16"))
                }
                attrs.append(SDPAttribute(name: "ptime", value: "20"))
                let encrypted = chosen.crypto.map {
                    EncryptedAudio(profile: chosen.profile, tag: $0.tag, keys: SRTPKeyPair(local: localKey($0.key.suite), remote: $0.key))
                }
                if let encrypted { attrs.append(SDPCrypto(tag: encrypted.tag, key: encrypted.keys.local).attribute) }
                // While they're on hold, say so the way our offers do, rather than what we happen to do meanwhile.
                let stated = !localHold ? ours : remoteDir.receives ? .sendonly : .inactive
                attrs.append(SDPAttribute(name: stated.rawValue, value: nil))
                sdp.media.append(SDPMedia(type: "audio", port: port, proto: m.proto, formats: formats, attributes: attrs))

                negotiated = NegotiatedAudio(codec: pick.codec, payloadType: pick.pt, dtmfPayloadType: dtmf?.pt,
                                             dtmfClockRate: dtmf?.rate ?? 8000, remoteAddress: remoteAddress,
                                             remotePort: m.port, direction: ours, remoteHold: remoteHold, encryption: encrypted)
            } else {
                // Reject this stream but keep the m-line count aligned with the offer.
                sdp.media.append(SDPMedia(type: m.type, port: 0, proto: m.proto, formats: [m.formats.first ?? "0"]))
            }
        }
        guard let negotiated else { return nil }
        return (sdp, negotiated)
    }

    /// The audio stream to accept: an encrypted one if we can, whichever order they are offered in.
    private static func chooseStream(in offer: SessionDescription, codecs: [AudioCodec], encryption: MediaEncryption)
        -> (index: Int, profile: RTPProfile, crypto: SDPCrypto?)? {
        var plain: (index: Int, profile: RTPProfile, crypto: SDPCrypto?)?
        for (index, m) in offer.media.enumerated() where m.type == "audio" && m.port != 0 {
            guard let profile = RTPProfile(rawValue: m.proto.uppercased()), pickCodec(from: m, supported: codecs) != nil else { continue }
            if encryption != .off, let crypto = m.crypto.first { return (index, profile, crypto) }
            if encryption != .required, profile == .plain, plain == nil { plain = (index, profile, nil) }
        }
        return plain
    }

    /// Reads the far end's answer to our offer. Returns nil when it has no usable audio stream, which
    /// includes one that ignores our encryption when that is required.
    static func negotiate(answer: SessionDescription, codecs: [AudioCodec], localHold: Bool,
                          crypto offered: CryptoOffer? = nil, encryption: MediaEncryption = .off) -> NegotiatedAudio? {
        guard let m = answer.media.first(where: { $0.type == "audio" && $0.port != 0 }),
              let pick = pickCodec(from: m, supported: AudioCodec.allCases) else { return nil }
        var encrypted: EncryptedAudio?
        if let offered, let accepted = m.crypto.first(where: { $0.tag == offered.crypto.tag && $0.key.suite == offered.crypto.key.suite }) {
            encrypted = EncryptedAudio(profile: offered.profile, tag: accepted.tag,
                                       keys: SRTPKeyPair(local: offered.crypto.key, remote: accepted.key))
        } else if encryption == .required || m.proto.uppercased() == RTPProfile.secure.rawValue {
            return nil
        }
        let remoteDir = m.direction ?? answer.direction ?? .sendrecv
        let address = m.connection ?? answer.connection ?? "0.0.0.0"
        // The far end holds us when it stops receiving (a=sendonly / a=inactive / c=0.0.0.0).
        let remoteHold = !remoteDir.receives || address == "0.0.0.0"
        let ours = MediaDirection(sends: !localHold && remoteDir.receives, receives: remoteDir.sends)
        let dtmf = pickDTMF(from: m, clockRate: pick.codec.clockRate)
        return NegotiatedAudio(codec: pick.codec, payloadType: pick.pt, dtmfPayloadType: dtmf?.pt,
                               dtmfClockRate: dtmf?.rate ?? 8000, remoteAddress: address, remotePort: m.port,
                               direction: ours, remoteHold: remoteHold, encryption: encrypted)
    }

    private static func pickCodec(from m: SDPMedia, supported: [AudioCodec]) -> (codec: AudioCodec, pt: Int)? {
        for format in m.formats {
            guard let pt = Int(format), let map = m.rtpmap(format),
                  let codec = AudioCodec.matching(encoding: map.0, clockRate: map.1),
                  supported.contains(codec) else { continue }
            return (codec, pt)
        }
        return nil
    }

    private static func pickDTMF(from m: SDPMedia, clockRate: Int) -> (pt: Int, rate: Int)? {
        var candidates: [(Int, Int)] = []
        for format in m.formats {
            guard let pt = Int(format), let map = m.rtpmap(format),
                  map.0.caseInsensitiveCompare("telephone-event") == .orderedSame else { continue }
            candidates.append((pt, map.1))
        }
        if let exact = candidates.first(where: { $0.1 == clockRate }) { return exact }
        return candidates.first
    }
}
