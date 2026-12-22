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

/// Microphone and speaker I/O, with or without Apple's voice processing.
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
    /// One unit for both directions with voice processing; otherwise one for each.
    private var units: [DeviceUnit] = []
    private let levelLock = UnfairLock()
    private var _inputLevel: Float = 0

    var voiceProcessing = true
    var inputDeviceUID: String?
    var outputDeviceUID: String?
    /// Called (on an arbitrary queue) when a device's format changes; see `needsRestart`.
    var onConfigurationChange: (() -> Void)?

    var isRunning: Bool { !units.isEmpty && units.allSatisfy(\.isRunning) }

    /// Smoothed microphone level, 0...1, for meters.
    var inputLevel: Float { levelLock.withLock { _inputLevel } }

    /// Starts audio. With `capture == false` only the speaker path runs (no microphone access).
    func start(capture: Bool = true) throws {
        if isRunning { return }
        stop()
        do {
            if capture && voiceProcessing {
                do {
                    try startVoiceProcessed()
                } catch {
                    // Some devices can't do it. A call with echo beats a call without a microphone.
                    mediaLog.error("Voice processing unavailable: \(error.localizedDescription, privacy: .public)")
                    stop()
                    try startSeparately(capture: true)
                }
            } else {
                try startSeparately(capture: capture)
            }
        } catch {
            stop()
            throw error
        }
        capturing = capture
        mediaLog.info("Audio started (capture: \(capture, privacy: .public), input rate \(self.inputSampleRate, privacy: .public))")
    }

    private(set) var capturing = false

    private func startVoiceProcessed() throws {
        let devices = wantedDevices
        guard let input = devices.input, let output = devices.output else { throw Self.noDevice }
        try run(DeviceUnit(.voice(input: input, output: output), capture: captured, render: mixer.render,
                           onFormatChange: formatChanged))
    }

    private func startSeparately(capture: Bool) throws {
        let devices = wantedDevices
        guard let output = devices.output else { throw Self.noDevice }
        try run(DeviceUnit(.playback(output), render: mixer.render, onFormatChange: formatChanged))
        guard capture else { return }
        guard let input = devices.input else { throw Self.noDevice }
        try run(DeviceUnit(.recording(input), capture: captured, onFormatChange: formatChanged))
    }

    private func run(_ unit: DeviceUnit) throws {
        units.append(unit)
        if unit.input != nil { inputSampleRate = unit.captureSampleRate }
        try unit.start()
    }

    private static let noDevice = NSError(domain: "TrueLine", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "No microphone or speaker is available"])

    private func formatChanged() { onConfigurationChange?() }

    /// Takes microphone samples on the real-time thread.
    private func captured(_ samples: UnsafePointer<Float>, frames: Int) {
        captureRing.write(samples, count: frames)
        var sum: Float = 0
        for i in 0..<frames { sum += samples[i] * samples[i] }
        let rms = frames > 0 ? (sum / Float(frames)).squareRoot() : 0
        levelLock.withLock { _inputLevel = _inputLevel * 0.7 + min(1, rms * 4) * 0.3 }
    }

    func stop() {
        units.forEach { $0.stop() }
        units = []
        capturing = false
        captureRing.clear()
        levelLock.withLock { _inputLevel = 0 }
    }

    // MARK: Devices

    /// The chosen devices, or the system's default for any that isn't chosen or isn't connected.
    private var wantedDevices: (input: AudioDeviceID?, output: AudioDeviceID?) {
        (inputDeviceUID.flatMap(AudioDevices.deviceID) ?? AudioDevices.defaultInput,
         outputDeviceUID.flatMap(AudioDevices.deviceID) ?? AudioDevices.defaultOutput)
    }

    /// The devices in use right now.
    var currentDevices: (input: AudioDeviceID?, output: AudioDeviceID?) {
        (units.lazy.compactMap(\.input).first, units.lazy.compactMap(\.output).first)
    }

    /// Whether other devices should be in use (one was plugged in, unplugged or made the default), or
    /// the current ones have to be opened again.
    var needsRestart: Bool {
        guard !units.isEmpty else { return false }
        let wanted = wantedDevices, current = currentDevices
        return !isRunning || units.contains(where: \.isOutdated) || wanted.output != current.output
            || (capturing && wanted.input != current.input)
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
    /// Posted on the main thread when a device comes or goes, or a system default changes.
    public static let didChange = Notification.Name("TrueLineAudioDevicesDidChange")

    /// Starts posting `didChange`; safe to call more than once.
    public static func startObserving() { _ = observing }

    private static let observing: Bool = {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                         kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
                NotificationCenter.default.post(name: didChange, object: nil)
            }
        }
        return true
    }()

    public static func isConnected(_ uid: String) -> Bool { deviceID(forUID: uid) != nil }
    public static var defaultInputName: String? { defaultInput.flatMap { string($0, kAudioObjectPropertyName) } }
    public static var defaultOutputName: String? { defaultOutput.flatMap { string($0, kAudioObjectPropertyName) } }

    static var defaultInput: AudioDeviceID? { systemDevice(kAudioHardwarePropertyDefaultInputDevice) }
    static var defaultOutput: AudioDeviceID? { systemDevice(kAudioHardwarePropertyDefaultOutputDevice) }

    private static func systemDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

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
