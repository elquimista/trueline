import AudioToolbox
import CoreAudio
import Foundation

/// One Core Audio unit playing to and/or recording from specific devices.
///
/// The units are used directly because AVAudioEngine, which wraps the same ones, doesn't keep to
/// chosen devices: with voice processing on it goes back to the default speaker when it starts, and
/// without it a chosen device makes it reset itself over and over.
final class DeviceUnit: @unchecked Sendable {
    enum Mode {
        /// Both directions through Apple's voice processing (echo cancellation, noise suppression and
        /// automatic gain control), which has to hear the speaker to cancel its echo.
        case voice(input: AudioDeviceID, output: AudioDeviceID)
        case playback(AudioDeviceID)
        case recording(AudioDeviceID)
    }

    let input: AudioDeviceID?
    let output: AudioDeviceID?
    /// The rate of recorded samples: the engine's with voice processing, otherwise the device's own.
    private(set) var captureSampleRate = engineSampleRate

    private var unit: AudioUnit?
    private let isVoice: Bool
    private let capture: (UnsafePointer<Float>, Int) -> Void
    private let render: (UnsafeMutablePointer<Float>, Int) -> Void
    private let onFormatChange: () -> Void
    private let scratch: UnsafeMutablePointer<Float>
    private static let capacity = 16384

    /// `capture` and `render` get mono samples on real-time audio threads.
    init(_ mode: Mode, capture: @escaping (UnsafePointer<Float>, Int) -> Void = { _, _ in },
         render: @escaping (UnsafeMutablePointer<Float>, Int) -> Void = { _, _ in },
         onFormatChange: @escaping () -> Void) throws {
        switch mode {
        case .voice(let input, let output): (self.input, self.output, isVoice) = (input, output, true)
        case .playback(let output): (self.input, self.output, isVoice) = (nil, output, false)
        case .recording(let input): (self.input, self.output, isVoice) = (input, nil, false)
        }
        self.capture = capture
        self.render = render
        self.onFormatChange = onFormatChange
        scratch = .allocate(capacity: Self.capacity)
        do {
            try configure()
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
        scratch.deallocate()
    }

    /// Element 0 of a unit is its speaker side, element 1 its microphone side.
    private func configure() throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: isVoice ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw Self.error(kAudioUnitErr_InvalidElement, "find")
        }
        try Self.check(AudioComponentInstanceNew(component, &unit), "create")
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(output == nil ? 0 : 1), "enable speaker")
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(input == nil ? 0 : 1), "enable microphone")

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let output {
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, output, "choose speaker")
            // Fill left and right: a plain unit would play a single channel on the left only.
            let channels = isVoice ? 1 : max(1, min(2, deviceFormat(kAudioUnitScope_Output, 0)?.mChannelsPerFrame ?? 2))
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                    Self.format(rate: engineSampleRate, channels: channels), "speaker format")
            let callback = AURenderCallbackStruct(inputProc: { context, _, _, _, frames, buffers in
                guard let buffers = UnsafeMutableAudioBufferListPointer(buffers), let data = buffers.first?.mData else { return noErr }
                let samples = data.assumingMemoryBound(to: Float.self)
                Unmanaged<DeviceUnit>.fromOpaque(context).takeUnretainedValue().render(samples, Int(frames))
                for other in buffers.dropFirst() {
                    other.mData?.assumingMemoryBound(to: Float.self).update(from: samples, count: Int(frames))
                }
                return noErr
            }, inputProcRefCon: context)
            try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, callback, "speaker callback")
        }
        if let input {
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, isVoice ? 1 : 0, input, "choose microphone")
            // Only voice processing converts the microphone's sample rate.
            if !isVoice {
                guard let rate = deviceFormat(kAudioUnitScope_Input, 1)?.mSampleRate, rate > 0 else {
                    throw Self.error(kAudioUnitErr_FormatNotSupported, "microphone format")
                }
                captureSampleRate = rate
            }
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                    Self.format(rate: captureSampleRate, channels: 1), "microphone format")
            let callback = AURenderCallbackStruct(inputProc: { context, flags, time, _, frames, _ in
                Unmanaged<DeviceUnit>.fromOpaque(context).takeUnretainedValue().pull(flags, time, frames)
            }, inputProcRefCon: context)
            try set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, isVoice ? 1 : 0, callback, "microphone callback")
        }
        if isVoice {
            // Keep other apps' audio (music, videos) from being ducked to a whisper during calls.
            try? set(kAUVoiceIOProperty_OtherAudioDuckingConfiguration, kAudioUnitScope_Global, 0,
                     AUVoiceIOOtherAudioDuckingConfiguration(mEnableAdvancedDucking: true, mDuckingLevel: .min), "ducking")
        }
        try Self.check(AudioUnitInitialize(unit!), "initialize")
        AudioUnitAddPropertyListener(unit!, kAudioUnitProperty_StreamFormat, { context, _, _, _, _ in
            Unmanaged<DeviceUnit>.fromOpaque(context).takeUnretainedValue().onFormatChange()
        }, context)
    }

    private func pull(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                      _ frames: UInt32) -> OSStatus {
        guard let unit, frames <= Self.capacity else { return kAudioUnitErr_TooManyFramesToProcess }
        var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 1, mDataByteSize: frames * 4, mData: UnsafeMutableRawPointer(scratch)))
        let status = AudioUnitRender(unit, flags, time, 1, frames, &buffers)
        if status == noErr { capture(scratch, Int(frames)) }
        return status
    }

    func start() throws {
        guard let unit else { throw Self.error(kAudioUnitErr_Uninitialized, "start") }
        try Self.check(AudioOutputUnitStart(unit), "start")
    }

    /// Returns once no callback is running; the unit can't be started again.
    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    var isRunning: Bool { value(kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, UInt32(0)) ?? 0 != 0 }

    /// Whether the microphone's own sample rate changed since the unit was set up, as when a
    /// Bluetooth headset switches to its call mode.
    var isOutdated: Bool {
        guard input != nil, !isVoice, let rate = deviceFormat(kAudioUnitScope_Input, 1)?.mSampleRate else { return false }
        return rate > 0 && rate != captureSampleRate
    }

    // MARK: Properties

    private static func format(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    private func deviceFormat(_ scope: AudioUnitScope, _ element: AudioUnitElement) -> AudioStreamBasicDescription? {
        value(kAudioUnitProperty_StreamFormat, scope, element, AudioStreamBasicDescription())
    }

    private func value<T: BitwiseCopyable>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
                                           _ element: AudioUnitElement, _ initial: T) -> T? {
        guard let unit else { return nil }
        var result = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioUnitGetProperty(unit, property, scope, element, &result, &size) == noErr ? result : nil
    }

    private func set<T: BitwiseCopyable>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
                                         _ element: AudioUnitElement, _ value: T, _ step: String) throws {
        var value = value
        try Self.check(AudioUnitSetProperty(unit!, property, scope, element, &value, UInt32(MemoryLayout<T>.size)), step)
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw error(status, step) }
    }

    private static func error(_ status: OSStatus, _ step: String) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Audio unit: \(step) failed (\(status))"])
    }
}
