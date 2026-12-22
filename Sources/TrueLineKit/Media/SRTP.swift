import CommonCrypto
import CryptoKit
import Foundation

// Encrypted RTP (RFC 3711): AES in counter mode, with a truncated HMAC-SHA1 tag on each packet.
// TrueLine doesn't send or read RTCP, so there is no SRTCP here.

/// The protection profiles TrueLine speaks. They differ only in the length of the tag.
enum SRTPSuite: String, CaseIterable, Sendable {
    case aes128Tag80 = "AES_CM_128_HMAC_SHA1_80"
    case aes128Tag32 = "AES_CM_128_HMAC_SHA1_32"

    var tagLength: Int { self == .aes128Tag80 ? 10 : 4 }
}

/// One direction's master key and salt. Never log this.
struct SRTPKey: Equatable, Sendable {
    static let keyLength = 16
    static let saltLength = 14

    var suite: SRTPSuite
    var key: Data
    var salt: Data
    /// Length of the key identifier the sender puts before each tag; usually there is none.
    var identifierLength = 0

    init(suite: SRTPSuite, key: Data, salt: Data, identifierLength: Int = 0) {
        precondition(key.count == Self.keyLength && salt.count == Self.saltLength)
        self.suite = suite
        self.key = key
        self.salt = salt
        self.identifierLength = identifierLength
    }

    static func random(_ suite: SRTPSuite) -> SRTPKey {
        var generator = SystemRandomNumberGenerator()
        func bytes(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }) }
        return SRTPKey(suite: suite, key: bytes(keyLength), salt: bytes(saltLength))
    }
}

/// The keys for both directions of a call.
struct SRTPKeyPair: Equatable, Sendable {
    var local: SRTPKey
    var remote: SRTPKey
}

// MARK: - Building blocks

/// AES-128 in counter mode, making the key stream that RTP payloads are combined with.
final class AESCounter {
    private let cryptor: CCCryptorRef

    init(key: Data) {
        var created: CCCryptorRef?
        let status = key.withUnsafeBytes {
            CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            $0.baseAddress, key.count, nil, &created)
        }
        guard status == kCCSuccess, let created else { preconditionFailure("AES is unavailable (\(status))") }
        cryptor = created
    }

    deinit { CCCryptorRelease(cryptor) }

    /// `start` is the first 14 bytes of the counter block; the last two count blocks.
    func keyStream(from start: [UInt8], count: Int) -> [UInt8] {
        let blocks = (count + 15) / 16
        guard blocks > 0 else { return [] }
        var counters = [UInt8]()
        counters.reserveCapacity(blocks * 16)
        for block in 0..<blocks {
            counters += start
            counters.append(UInt8(truncatingIfNeeded: block >> 8))
            counters.append(UInt8(truncatingIfNeeded: block))
        }
        var stream = [UInt8](repeating: 0, count: counters.count)
        var moved = 0
        let status = CCCryptorUpdate(cryptor, counters, counters.count, &stream, stream.count, &moved)
        precondition(status == kCCSuccess && moved == counters.count, "AES failed (\(status))")
        stream.removeLast(stream.count - count)
        return stream
    }
}

/// The working keys made from a master key, and what they do to a packet.
struct SRTPCipher {
    private let suite: SRTPSuite
    private let cipher: AESCounter
    private let salt: [UInt8]
    private let authentication: HMAC<Insecure.SHA1>

    init(_ master: SRTPKey) {
        suite = master.suite
        cipher = AESCounter(key: Data(Self.derive(from: master, label: 0, count: 16)))
        authentication = HMAC(key: SymmetricKey(data: Self.derive(from: master, label: 1, count: 20)))
        salt = Self.derive(from: master, label: 2, count: 14)
    }

    /// RFC 3711 section 4.3. TrueLine never asks for keys to be derived again during a call.
    static func derive(from master: SRTPKey, label: UInt8, count: Int) -> [UInt8] {
        var start = [UInt8](master.salt)
        start[7] ^= label
        return AESCounter(key: master.key).keyStream(from: start, count: count)
    }

    /// Encrypts or decrypts everything from `offset` to `end`; the two are the same operation.
    func apply(to packet: inout [UInt8], from offset: Int, to end: Int, ssrc: UInt32, index: UInt64) {
        var start = salt
        for i in 0..<4 { start[4 + i] ^= UInt8(truncatingIfNeeded: ssrc >> (24 - 8 * i)) }
        for i in 0..<6 { start[8 + i] ^= UInt8(truncatingIfNeeded: index >> (40 - 8 * i)) }
        for (i, byte) in cipher.keyStream(from: start, count: end - offset).enumerated() { packet[offset + i] ^= byte }
    }

    /// The tag covers the packet and how often its sequence number has wrapped around.
    func tag(for packet: ArraySlice<UInt8>, rollovers: UInt32) -> [UInt8] {
        var hmac = authentication
        packet.withUnsafeBytes { hmac.update(data: $0) }
        withUnsafeBytes(of: rollovers.bigEndian) { hmac.update(data: $0) }
        return Array(hmac.finalize().prefix(suite.tagLength))
    }
}

/// Where a packet's payload starts: after the header, its sources and any extension.
private func payloadOffset(_ packet: ArraySlice<UInt8>) -> Int? {
    guard packet.count >= 12, packet[0] >> 6 == 2 else { return nil }
    var offset = 12 + Int(packet[0] & 0x0F) * 4
    if packet[0] & 0x10 != 0 {
        guard packet.count >= offset + 4 else { return nil }
        offset += 4 + (Int(packet[offset + 2]) << 8 | Int(packet[offset + 3])) * 4
    }
    return packet.count >= offset ? offset : nil
}

private func sequenceNumber(_ packet: ArraySlice<UInt8>) -> UInt16 { UInt16(packet[2]) << 8 | UInt16(packet[3]) }

private func source(_ packet: ArraySlice<UInt8>) -> UInt32 { packet[8..<12].reduce(0) { $0 << 8 | UInt32($1) } }

// MARK: - Sending

/// Encrypts one outgoing stream. Packets must be given in order.
struct SRTPSender {
    private let cipher: SRTPCipher
    private var rollovers: UInt32 = 0
    private var last: UInt16?

    init(key: SRTPKey) { cipher = SRTPCipher(key) }

    /// Nil when the packet can't be protected; it must not be sent then.
    mutating func protect(_ data: Data) -> Data? {
        var packet = [UInt8](data)
        guard let offset = payloadOffset(packet[...]) else { return nil }
        let sequence = sequenceNumber(packet[...])
        if let last, sequence < last { rollovers &+= 1 }
        last = sequence
        cipher.apply(to: &packet, from: offset, to: packet.count, ssrc: source(packet[...]),
                     index: UInt64(rollovers) << 16 | UInt64(sequence))
        return Data(packet + cipher.tag(for: packet[...], rollovers: rollovers))
    }
}

// MARK: - Receiving

/// Checks and decrypts what the far end sends. Forged, altered and repeated packets are refused.
struct SRTPReceiver {
    private struct Stream {
        var highest: UInt64
        /// Bit n is set when the packet n before the highest has been seen.
        var seen: UInt64 = 1

        func accepts(_ index: UInt64) -> Bool {
            if index > highest { return true }
            let age = highest - index
            return age < 64 && seen & (1 << age) == 0
        }

        mutating func record(_ index: UInt64) {
            if index > highest {
                let step = index - highest
                seen = step < 64 ? seen << step | 1 : 1
                highest = index
            } else {
                seen |= 1 << (highest - index)
            }
        }
    }

    private let cipher: SRTPCipher
    private let tagLength: Int
    private let identifierLength: Int
    /// Only packets with a valid tag add to this.
    private var streams: [UInt32: Stream] = [:]

    init(key: SRTPKey) {
        cipher = SRTPCipher(key)
        tagLength = key.suite.tagLength
        identifierLength = key.identifierLength
    }

    /// The plain RTP packet, or nil if this one can't be trusted.
    mutating func unprotect(_ bytes: UnsafeRawBufferPointer) -> [UInt8]? {
        let bodyLength = bytes.count - tagLength - identifierLength
        guard bodyLength >= 12 else { return nil }
        var packet = [UInt8](bytes[..<bodyLength])
        guard let offset = payloadOffset(packet[...]) else { return nil }
        let ssrc = source(packet[...])
        guard let index = index(for: sequenceNumber(packet[...]), in: streams[ssrc]),
              streams[ssrc]?.accepts(index) ?? true else { return nil }

        // Compare every byte, so the time taken says nothing about where a forged tag goes wrong.
        let expected = cipher.tag(for: packet[...], rollovers: UInt32(truncatingIfNeeded: index >> 16))
        guard zip(expected, bytes.suffix(tagLength)).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else { return nil }

        streams[ssrc, default: Stream(highest: index)].record(index)
        cipher.apply(to: &packet, from: offset, to: packet.count, ssrc: ssrc, index: index)
        return packet
    }

    /// The full packet number: whichever wrap-around puts this sequence number nearest the newest
    /// packet so far (RFC 3711 section 3.3.1).
    private func index(for sequence: UInt16, in stream: Stream?) -> UInt64? {
        guard let stream else { return UInt64(sequence) }
        let newest = Int(stream.highest & 0xFFFF), distance = Int(sequence) - newest
        var rollovers = stream.highest >> 16
        if distance > 32768 {
            guard rollovers > 0 else { return nil } // from before the stream began
            rollovers -= 1
        } else if distance < -32768 {
            rollovers += 1
        }
        return rollovers << 16 | UInt64(sequence)
    }
}
