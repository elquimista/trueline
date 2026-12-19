import AVFoundation
import CoreAudio
import Foundation

/// Mixes every active call's playback ring plus local tones; called on the real-time render thread.
final class PlaybackMixer: @unchecked Sendable {
    private let lock = UnfairLock()
    private var rings: [FloatRing] = []
    let tones = ToneGenerator()

    func add(_ ring: FloatRing) { lock.withLock { if !rings.contains(where: { $0 === ring }) { rings.append(ring) } } }
    func remove(_ ring: FloatRing) { lock.withLock { rings.removeAll { $0 === ring } } }

    func render(into out: UnsafeMutablePointer<Float>, count: Int) {
        out.update(repeating: 0, count: count)
        lock.withLock {
            for ring in rings { ring.mix(into: out, count: count) }
        }
        tones.mix(into: out, count: count)
        for i in 0..<count { out[i] = max(-1, min(1, out[i])) }
    }
}

/// Microphone and speaker I/O through AVAudioEngine with Apple's voice processing
/// (echo cancellation, noise suppression and automatic gain control).
final class AudioIO: @unchecked Sendable {
    let captureRing = FloatRing(capacity: 96000)
    let mixer = PlaybackMixer()

    private let rateLock = UnfairLock()
    private var _inputSampleRate: Double = 48000
    /// The capture rate; read from the media clock while the device queue may change it.
    var inputSampleRate: Double {
        get { rateLock.withLock { _inputSampleRate } }
        set { rateLock.withLock { _inputSampleRate = newValue } }
    }
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let levelLock = UnfairLock()
    private var _inputLevel: Float = 0

    var voiceProcessing = true
    var inputDeviceUID: String?
    var outputDeviceUID: String?
    /// Called (on an arbitrary queue) when the hardware configuration changes and the engine stopped.
    var onConfigurationChange: (() -> Void)?

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Smoothed microphone level, 0...1, for meters.
    var inputLevel: Float { levelLock.withLock { _inputLevel } }

    /// Starts audio. With `capture == false` only the speaker path runs (no microphone access).
    func start(capture: Bool = true) throws {
        if engine?.isRunning == true { return }
        stop()
        let engine = AVAudioEngine()
        let output = engine.outputNode
        if let uid = outputDeviceUID, let id = AudioDevices.deviceID(forUID: uid) {
            setDevice(id, on: output)
        }
        if capture {
            try attachCapture(to: engine)
        }

        let mixer = self.mixer
        let source = AVAudioSourceNode(format: engineFormat) { _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            let frames = Int(frameCount)
            guard let first = buffers.first, let data = first.mData else { return noErr }
            let out = data.assumingMemoryBound(to: Float.self)
            mixer.render(into: out, count: frames)
            for extra in buffers.dropFirst() {
                extra.mData?.assumingMemoryBound(to: Float.self).update(from: out, count: frames)
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: engineFormat)

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.onConfigurationChange?()
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            configObserver = nil
            throw error
        }
        self.engine = engine
        capturing = capture
        mediaLog.info("Audio started (capture: \(capture, privacy: .public), input rate \(self.inputSampleRate, privacy: .public))")
    }

    private(set) var capturing = false

    private func attachCapture(to engine: AVAudioEngine) throws {
        let input = engine.inputNode
        if voiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                if #available(macOS 14.0, *) {
                    // Keep other apps' audio (music, videos) from being ducked to a whisper during calls.
                    input.voiceProcessingOtherAudioDuckingConfiguration =
                        AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: true, duckingLevel: .min)
                }
            } catch {
                mediaLog.error("Voice processing unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }

        if let uid = inputDeviceUID, let id = AudioDevices.deviceID(forUID: uid) {
            setDevice(id, on: input)
        }

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "TrueLine", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone is available"])
        }
        inputSampleRate = inputFormat.sampleRate

        let ring = captureRing
        let levelLock = self.levelLock
        let sink = AVAudioSinkNode { [weak self] _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
            guard let first = buffers.first, let data = first.mData else { return noErr }
            let frames = Int(frameCount)
            let samples = data.assumingMemoryBound(to: Float.self)
            let stride = max(1, Int(first.mNumberChannels))
            if stride == 1 {
                ring.write(samples, count: frames)
            } else {
                ring.writeStrided(samples, frames: frames, stride: stride)
            }
            var sum: Float = 0
            for i in 0..<frames {
                let s = samples[i * stride]
                sum += s * s
            }
            let rms = frames > 0 ? (sum / Float(frames)).squareRoot() : 0
            if let self {
                levelLock.withLock { self._inputLevel = self._inputLevel * 0.7 + min(1, rms * 4) * 0.3 }
            }
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: inputFormat)
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard let engine else { return }
        engine.stop()
        if capturing && voiceProcessing { try? engine.inputNode.setVoiceProcessingEnabled(false) }
        self.engine = nil
        capturing = false
        captureRing.clear()
        levelLock.withLock { _inputLevel = 0 }
    }

    private func setDevice(_ id: AudioDeviceID, on node: AVAudioIONode) {
        guard let unit = node.audioUnit else { return }
        var device = id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr {
            mediaLog.error("Could not select audio device \(id, privacy: .public): \(status, privacy: .public)")
        }
    }
}

// MARK: - Device enumeration

public struct AudioDevice: Identifiable, Hashable, Sendable {
    public let uid: String
    public let name: String
    public let hasInput: Bool
    public let hasOutput: Bool
    public var id: String { uid }
}

public enum AudioDevices {
    public static func all() -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            let input = channelCount(id, scope: kAudioDevicePropertyScopeInput) > 0
            let output = channelCount(id, scope: kAudioDevicePropertyScopeOutput) > 0
            guard input || output else { return nil }
            // Hide the private aggregate devices voice processing creates.
            if uid.hasPrefix("VPAUAggregateAudioDevice") || name.hasPrefix("VPAUAggregate") { return nil }
            return AudioDevice(uid: uid, name: name, hasInput: input, hasOutput: output)
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
