import Foundation

// MARK: - RTP packet (RFC 3550)

struct RTPPacket {
    var marker: Bool
    var payloadType: Int
    var sequence: UInt16
    var timestamp: UInt32
    var ssrc: UInt32
    var payload: Data

    static func parse(_ bytes: UnsafeRawBufferPointer) -> RTPPacket? {
        guard bytes.count >= 12, bytes[0] >> 6 == 2 else { return nil }
        let padding = bytes[0] & 0x20 != 0
        let hasExtension = bytes[0] & 0x10 != 0
        let csrcCount = Int(bytes[0] & 0x0F)
        let marker = bytes[1] & 0x80 != 0
        let pt = Int(bytes[1] & 0x7F)
        // Payload types 72-76 are RTCP when multiplexed.
        if (72...76).contains(pt) { return nil }
        let seq = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let ts = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        let ssrc = UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11])
        var offset = 12 + csrcCount * 4
        guard bytes.count >= offset else { return nil }
        if hasExtension {
            guard bytes.count >= offset + 4 else { return nil }
            let words = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4 + words * 4
            guard bytes.count >= offset else { return nil }
        }
        var end = bytes.count
        if padding, let last = bytes.last {
            end -= Int(last)
            guard end >= offset else { return nil }
        }
        return RTPPacket(marker: marker, payloadType: pt, sequence: seq, timestamp: ts, ssrc: ssrc,
                         payload: Data(bytes[offset..<end]))
    }

    func serialized() -> Data {
        var d = Data(capacity: 12 + payload.count)
        d.append(0x80)
        d.append(UInt8(payloadType & 0x7F) | (marker ? 0x80 : 0))
        d.append(UInt8(sequence >> 8)); d.append(UInt8(sequence & 0xFF))
        d.append(UInt8(timestamp >> 24)); d.append(UInt8((timestamp >> 16) & 0xFF))
        d.append(UInt8((timestamp >> 8) & 0xFF)); d.append(UInt8(timestamp & 0xFF))
        d.append(UInt8(ssrc >> 24)); d.append(UInt8((ssrc >> 16) & 0xFF))
        d.append(UInt8((ssrc >> 8) & 0xFF)); d.append(UInt8(ssrc & 0xFF))
        d.append(payload)
        return d
    }
}

// MARK: - Jitter buffer

/// Reorders incoming packets by sequence number and reports losses.
final class JitterBuffer {
    enum Output {
        case packet(RTPPacket)
        case lost
    }

    private var packets: [Int: RTPPacket] = [:]
    private var nextSequence: Int?
    private var highest: Int?
    private let maxPackets = 50

    private(set) var received = 0
    private(set) var lost = 0
    private(set) var late = 0

    var depth: Int { packets.count }

    func reset() {
        packets.removeAll()
        nextSequence = nil
        highest = nil
    }

    func insert(_ packet: RTPPacket) {
        let ext = extend(packet.sequence)
        received += 1
        if let next = nextSequence {
            if ext < next {
                late += 1
                return
            }
            if ext - next > 500 {
                // Big jump (stream restart): resynchronise.
                packets.removeAll()
                nextSequence = ext
            }
        } else {
            nextSequence = ext
        }
        packets[ext] = packet
        if packets.count > maxPackets, let next = nextSequence, let top = highest {
            // Far behind: skip forward to keep latency bounded.
            let target = top - maxPackets / 2
            if target > next {
                for seq in next..<target { packets[seq] = nil }
                nextSequence = target
            }
        }
    }

    /// The next frame to play, a loss marker, or nil when we must wait for more packets.
    func pop() -> Output? {
        guard let next = nextSequence else { return nil }
        if let p = packets.removeValue(forKey: next) {
            nextSequence = next + 1
            return .packet(p)
        }
        // Only declare a loss when a later packet proves this one is missing.
        guard !packets.isEmpty, let top = highest, top > next else { return nil }
        nextSequence = next + 1
        lost += 1
        return .lost
    }

    /// Extends a 16-bit sequence number to an unbounded counter, handling wrap-around.
    private func extend(_ seq: UInt16) -> Int {
        guard let h = highest else {
            highest = Int(seq)
            return Int(seq)
        }
        var candidate = (h & ~0xFFFF) | Int(seq)
        if candidate - h > 32768 {
            candidate -= 65536
        } else if h - candidate > 32768 {
            candidate += 65536
        }
        if candidate > h { highest = candidate }
        return candidate
    }
}

// MARK: - DTMF

enum DTMF {
    /// RFC 4733 event code.
    static func event(for digit: Character) -> UInt8? {
        switch digit {
        case "0"..."9": return UInt8(String(digit))!
        case "*": return 10
        case "#": return 11
        case "A", "a": return 12
        case "B", "b": return 13
        case "C", "c": return 14
        case "D", "d": return 15
        default: return nil
        }
    }

    /// Low and high tone frequencies for local feedback.
    static func frequencies(for digit: Character) -> (Double, Double)? {
        let rows: [Double] = [697, 770, 852, 941]
        let cols: [Double] = [1209, 1336, 1477, 1633]
        let layout: [Character] = ["1", "2", "3", "A", "4", "5", "6", "B", "7", "8", "9", "C", "*", "0", "#", "D"]
        guard let i = layout.firstIndex(of: Character(digit.uppercased())) else { return nil }
        return (rows[i / 4], cols[i % 4])
    }
}

// MARK: - Tone generation

/// Generates tones at 48 kHz; thread-safe so it can be mixed from the render thread.
final class ToneGenerator: @unchecked Sendable {
    private let lock = UnfairLock()
    private var f1 = 0.0, f2 = 0.0
    private var remaining = 0
    private var phase1 = 0.0, phase2 = 0.0
    private var amplitude: Float = 0

    func play(_ f1: Double, _ f2: Double, milliseconds: Int, amplitude: Float = 0.08) {
        lock.withLock {
            self.f1 = f1
            self.f2 = f2
            self.amplitude = amplitude
            remaining = Int(engineSampleRate) * milliseconds / 1000
        }
    }

    /// Adds the current tone into `buffer`.
    func mix(into buffer: UnsafeMutablePointer<Float>, count: Int) {
        lock.withLock {
            guard remaining > 0 else { return }
            let n = min(count, remaining)
            let w1 = 2 * Double.pi * f1 / engineSampleRate
            let w2 = 2 * Double.pi * f2 / engineSampleRate
            for i in 0..<n {
                let fade = Float(min(1, Double(min(i + (remaining - n), remaining - i)) / 240))
                buffer[i] += amplitude * fade * Float(sin(phase1) + sin(phase2)) * 0.5
                phase1 += w1
                phase2 += w2
            }
            phase1 = phase1.truncatingRemainder(dividingBy: 2 * .pi)
            phase2 = phase2.truncatingRemainder(dividingBy: 2 * .pi)
            remaining -= n
        }
    }
}

/// North American ringback (440 + 480 Hz, 2 s on, 4 s off), generated in 20 ms frames.
struct RingbackTone {
    private var sampleIndex = 0
    private var phase1 = 0.0, phase2 = 0.0

    mutating func nextFrame() -> [Float] {
        var out = [Float](repeating: 0, count: engineFrameSize)
        let period = Int(engineSampleRate) * 6
        let on = Int(engineSampleRate) * 2
        let w1 = 2 * Double.pi * 440 / engineSampleRate
        let w2 = 2 * Double.pi * 480 / engineSampleRate
        for i in 0..<engineFrameSize {
            let pos = sampleIndex % period
            if pos < on {
                let edge = Float(min(1, Double(min(pos, on - pos)) / 480))
                out[i] = 0.07 * edge * Float(sin(phase1) + sin(phase2))
            }
            phase1 += w1
            phase2 += w2
            sampleIndex += 1
        }
        phase1 = phase1.truncatingRemainder(dividingBy: 2 * .pi)
        phase2 = phase2.truncatingRemainder(dividingBy: 2 * .pi)
        return out
    }
}

// MARK: - STUN (RFC 5389 binding)

enum STUN {
    /// Asks a STUN server for our public address as seen from `socket` (blocking, short timeout).
    static func mappedAddress(using socket: UDPSocket, server: SocketAddress, timeout: TimeInterval = 0.6) -> SocketAddress? {
        var request = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42])
        var transaction = [UInt8](repeating: 0, count: 12)
        for i in 0..<12 { transaction[i] = UInt8.random(in: 0...255) }
        request.append(contentsOf: transaction)

        let deadline = Date().addingTimeInterval(timeout)
        var attempt = 0
        while Date() < deadline {
            if attempt < 3 { socket.send(request, to: server) }
            attempt += 1
            var pfd = pollfd(fd: socket.fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 1500)
            let n = recv(socket.fd, &buffer, buffer.count, 0)
            guard n >= 20, buffer[0] == 0x01, buffer[1] == 0x01,
                  Array(buffer[8..<20]) == transaction else { continue }
            return parseMappedAddress(Array(buffer[0..<n]))
        }
        return nil
    }

    static func parseMappedAddress(_ message: [UInt8]) -> SocketAddress? {
        var i = 20
        var fallback: SocketAddress?
        while i + 4 <= message.count {
            let type = Int(message[i]) << 8 | Int(message[i + 1])
            let length = Int(message[i + 2]) << 8 | Int(message[i + 3])
            let value = i + 4
            guard value + length <= message.count else { break }
            if (type == 0x0020 || type == 0x0001), length >= 8, message[value + 1] == 0x01 {
                var port = UInt16(message[value + 2]) << 8 | UInt16(message[value + 3])
                var ip = Array(message[(value + 4)..<(value + 8)])
                if type == 0x0020 {
                    port ^= 0x2112
                    let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
                    for k in 0..<4 { ip[k] ^= cookie[k] }
                }
                let addr = SocketAddress(ip: ip.map(String.init).joined(separator: "."), port: port)
                if type == 0x0020 { return addr }
                fallback = addr
            }
            i = value + ((length + 3) & ~3)
        }
        return fallback
    }
}
