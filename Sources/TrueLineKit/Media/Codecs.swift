import AVFoundation
import AudioToolbox
import Foundation

/// The engine's internal audio format: 48 kHz mono Float32.
let engineSampleRate: Double = 48000
let engineFrameSize = 960 // 20 ms at 48 kHz

let engineFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: engineSampleRate, channels: 1, interleaved: false)!

// MARK: - Resampling

/// Streaming sample-rate conversion on top of AVAudioConverter.
final class Resampler {
    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let ratio: Double

    init?(from inputRate: Double, to outputRate: Double) {
        guard let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let outF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inF, to: outF) else { return nil }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter = conv
        inputFormat = inF
        outputFormat = outF
        ratio = outputRate / inputRate
    }

    func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var consumed = false
        var error: NSError?
        _ = converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        guard output.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

// MARK: - Codec protocol

protocol VoiceEncoder: AnyObject {
    /// Feeds 20 ms of 48 kHz audio; returns zero or more RTP payloads.
    func encode(_ frame: [Float]) -> [Data]
}

protocol VoiceDecoder: AnyObject {
    /// Decodes one RTP payload to 48 kHz audio.
    func decode(_ payload: Data) -> [Float]
    /// Produces a replacement for one lost 20 ms frame.
    func conceal() -> [Float]
}

enum CodecFactory {
    static func encoder(for codec: AudioCodec) -> VoiceEncoder? {
        switch codec {
        case .opus: return OpusEncoder()
        case .pcmu: return G711Encoder(aLaw: false)
        case .pcma: return G711Encoder(aLaw: true)
        }
    }

    static func decoder(for codec: AudioCodec) -> VoiceDecoder? {
        switch codec {
        case .opus: return OpusDecoder()
        case .pcmu: return G711Decoder(aLaw: false)
        case .pcma: return G711Decoder(aLaw: true)
        }
    }

    /// Opus availability depends on the system's AudioToolbox.
    static let opusAvailable: Bool = OpusEncoder() != nil && OpusDecoder() != nil
}

/// Fades a frame towards silence for packet-loss concealment.
private func fadedCopy(_ frame: [Float], gain: Float) -> [Float] {
    guard !frame.isEmpty else { return [Float](repeating: 0, count: engineFrameSize) }
    let n = frame.count
    return frame.enumerated().map { i, s in s * gain * (1 - Float(i) / Float(n) * 0.5) }
}

// MARK: - G.711

final class G711Encoder: VoiceEncoder {
    private let aLaw: Bool
    private let resampler: Resampler
    private var pending: [Float] = []

    init?(aLaw: Bool) {
        guard let r = Resampler(from: engineSampleRate, to: 8000) else { return nil }
        self.aLaw = aLaw
        resampler = r
    }

    func encode(_ frame: [Float]) -> [Data] {
        pending += resampler.process(frame)
        var out: [Data] = []
        while pending.count >= 160 {
            var payload = Data(count: 160)
            payload.withUnsafeMutableBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for i in 0..<160 {
                    let s = Int16(clamping: Int(max(-1, min(1, pending[i])) * 32767))
                    bytes[i] = aLaw ? G711.linearToALaw(s) : G711.linearToULaw(s)
                }
            }
            pending.removeFirst(160)
            out.append(payload)
        }
        return out
    }
}

final class G711Decoder: VoiceDecoder {
    private let aLaw: Bool
    private let resampler: Resampler
    private var last: [Float] = []
    private var lossRun = 0

    init?(aLaw: Bool) {
        guard let r = Resampler(from: 8000, to: engineSampleRate) else { return nil }
        self.aLaw = aLaw
        resampler = r
    }

    func decode(_ payload: Data) -> [Float] {
        let samples = payload.map { byte -> Float in
            Float(aLaw ? G711.aLawToLinear(byte) : G711.uLawToLinear(byte)) / 32768
        }
        let out = resampler.process(samples)
        last = out
        lossRun = 0
        return out
    }

    func conceal() -> [Float] {
        lossRun += 1
        if lossRun > 3 { return [Float](repeating: 0, count: engineFrameSize) }
        last = fadedCopy(last, gain: 0.6)
        return last
    }
}

/// ITU-T G.711 companding.
enum G711 {
    static func linearToULaw(_ pcm: Int16) -> UInt8 {
        let bias = 0x84
        let clip = 32635
        var sample = Int(pcm)
        let sign = (sample >> 8) & 0x80
        if sign != 0 { sample = -sample }
        if sample > clip { sample = clip }
        sample += bias
        var exponent = 7
        var mask = 0x4000
        while exponent > 0 && (sample & mask) == 0 {
            exponent -= 1
            mask >>= 1
        }
        let mantissa = (sample >> (exponent + 3)) & 0x0F
        return ~UInt8(sign | (exponent << 4) | mantissa)
    }

    static func uLawToLinear(_ value: UInt8) -> Int16 {
        let u = Int(~value)
        var t = ((u & 0x0F) << 3) + 0x84
        t <<= (u & 0x70) >> 4
        return Int16((u & 0x80) != 0 ? 0x84 - t : t - 0x84)
    }

    static func linearToALaw(_ pcm: Int16) -> UInt8 {
        var value = Int(pcm) >> 3
        let mask: Int
        if value >= 0 {
            mask = 0xD5
        } else {
            mask = 0x55
            value = -value - 1
        }
        let segmentEnds = [0x1F, 0x3F, 0x7F, 0xFF, 0x1FF, 0x3FF, 0x7FF, 0xFFF]
        var segment = 8
        for (i, end) in segmentEnds.enumerated() where value <= end {
            segment = i
            break
        }
        if segment >= 8 { return UInt8(0x7F ^ mask) }
        var aval = segment << 4
        aval |= segment < 2 ? (value >> 1) & 0x0F : (value >> segment) & 0x0F
        return UInt8(aval ^ mask)
    }

    static func aLawToLinear(_ value: UInt8) -> Int16 {
        let a = Int(value) ^ 0x55
        var t = (a & 0x0F) << 4
        let segment = (a & 0x70) >> 4
        switch segment {
        case 0: t += 8
        case 1: t += 0x108
        default:
            t += 0x108
            t <<= segment - 1
        }
        return Int16((a & 0x80) != 0 ? t : -t)
    }
}

// MARK: - Opus (system AudioToolbox)

private func makeOpusFormat() -> AVAudioFormat? {
    var asbd = AudioStreamBasicDescription(
        mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
        mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
    return AVAudioFormat(streamDescription: &asbd)
}

final class OpusEncoder: VoiceEncoder {
    private let converter: AVAudioConverter
    private let opusFormat: AVAudioFormat
    private let maxPacket: Int

    init?(bitRate: Int = 32000) {
        guard let opus = makeOpusFormat(), let conv = AVAudioConverter(from: engineFormat, to: opus) else { return nil }
        conv.bitRate = bitRate
        converter = conv
        opusFormat = opus
        maxPacket = max(conv.maximumOutputPacketSize, 1500)
    }

    func encode(_ frame: [Float]) -> [Data] {
        guard frame.count == engineFrameSize,
              let input = AVAudioPCMBuffer(pcmFormat: engineFormat, frameCapacity: AVAudioFrameCount(engineFrameSize)) else { return [] }
        input.frameLength = AVAudioFrameCount(engineFrameSize)
        frame.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: engineFrameSize) }
        let output = AVAudioCompressedBuffer(format: opusFormat, packetCapacity: 1, maximumPacketSize: maxPacket)
        var consumed = false
        var error: NSError?
        _ = converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        guard output.packetCount > 0, output.byteLength > 0 else { return [] }
        return [Data(bytes: output.data, count: Int(output.byteLength))]
    }
}

final class OpusDecoder: VoiceDecoder {
    private let converter: AVAudioConverter
    private let opusFormat: AVAudioFormat
    private var last: [Float] = []
    private var lossRun = 0

    init?() {
        guard let opus = makeOpusFormat(), let conv = AVAudioConverter(from: opus, to: engineFormat) else { return nil }
        converter = conv
        opusFormat = opus
    }

    func decode(_ payload: Data) -> [Float] {
        guard !payload.isEmpty else { return conceal() }
        let input = AVAudioCompressedBuffer(format: opusFormat, packetCapacity: 1, maximumPacketSize: payload.count)
        payload.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
        input.packetCount = 1
        input.byteLength = UInt32(payload.count)
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                     mDataByteSize: UInt32(payload.count))
        // Opus packets carry up to 120 ms.
        guard let output = AVAudioPCMBuffer(pcmFormat: engineFormat, frameCapacity: 5760) else { return [] }
        var consumed = false
        var error: NSError?
        _ = converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        let out = Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        if !out.isEmpty {
            last = out
            lossRun = 0
        }
        return out
    }

    func conceal() -> [Float] {
        lossRun += 1
        if lossRun > 3 { return [Float](repeating: 0, count: engineFrameSize) }
        last = fadedCopy(last, gain: 0.6)
        return last
    }
}
