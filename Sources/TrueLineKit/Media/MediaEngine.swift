import AVFoundation
import Foundation

/// Owns the audio device and drives every active media session on a 10 ms clock.
/// The microphone is only open while a call needs audio or its level is being tested.
public final class MediaEngine: @unchecked Sendable {
    let queue = DispatchQueue(label: "app.trueline.media", qos: .userInteractive)
    let audio = AudioIO()

    private var sessions: [MediaSession] = []
    private var timer: DispatchSourceTimer?
    private var resampler: Resampler?
    private var resamplerRate: Double = 0
    private var captureFIFO: [Float] = []
    private var lastCapture = DispatchTime.now()
    private var silenceClock: UInt64?

    /// When true no audio hardware is touched (tests, CI); media still flows with silence.
    let headless: Bool

    /// Audio hardware is started and stopped here, never on the media clock or the main thread:
    /// opening a device can block for seconds (Bluetooth wake-up, virtual drivers).
    private let deviceQueue = DispatchQueue(label: "app.trueline.audio-device", qos: .userInitiated)
    /// Whether anything needs audio (owned by `queue`).
    private var audioWanted = false
    /// The microphone is open for a level test, without a call (owned by `queue`).
    private var monitoring = false
    private var deviceObserver: NSObjectProtocol?

    init(headless: Bool = false) {
        self.headless = headless
        guard !headless else { return }
        audio.onConfigurationChange = { [weak self] in self?.checkDevices() }
        AudioDevices.startObserving()
        deviceObserver = NotificationCenter.default.addObserver(forName: AudioDevices.didChange, object: nil, queue: nil) { [weak self] _ in
            self?.checkDevices()
        }
    }

    deinit { deviceObserver.map(NotificationCenter.default.removeObserver) }

    // MARK: Settings

    /// Turns Apple voice processing (echo cancellation, noise suppression, AGC) on or off.
    public func setVoiceProcessing(_ enabled: Bool) {
        deviceQueue.async {
            guard self.audio.voiceProcessing != enabled else { return }
            self.audio.voiceProcessing = enabled
            self.restartDevice()
        }
    }

    /// Selects audio devices by Core Audio UID; nil follows the system default.
    public func setDevices(input: String?, output: String?) {
        deviceQueue.async {
            guard self.audio.inputDeviceUID != input || self.audio.outputDeviceUID != output else { return }
            self.audio.inputDeviceUID = input
            self.audio.outputDeviceUID = output
            self.restartDevice()
        }
    }

    public var inputLevel: Float { audio.inputLevel }

    /// Opens the microphone without a call, so `inputLevel` can be tried out in Settings.
    public func setMonitoring(_ on: Bool) {
        queue.async {
            self.monitoring = on
            self.updateAudio()
        }
    }

    /// Plays a short local keypad tone (feedback only, nothing is sent).
    public func playKeypadFeedback(_ digit: Character) {
        if let f = DTMF.frequencies(for: digit) { audio.mixer.tones.play(f.0, f.1, milliseconds: 120) }
    }

    // MARK: Sessions

    /// Creates an RTP session on a free port; runs STUN discovery when a server is given.
    func makeSession(stunServer: String?, completion: @escaping (Result<MediaSession, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let socket = try UDPSocket.bindInRange(16384...32766, even: true, trafficClass: 0xB8) // DSCP EF
                let session = MediaSession(engine: self, socket: socket)
                if let stunServer, !stunServer.isEmpty, let hp = parseHostPort(stunServer),
                   let ip = Resolver.ipv4Addresses(for: hp.host).first,
                   let server = SocketAddress(ip: ip, port: UInt16(hp.port ?? 3478)) {
                    session.discoverPublicAddress(stun: server)
                }
                session.startReceiving()
                completion(.success(session))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func activate(_ session: MediaSession) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !sessions.contains(where: { $0 === session }) else { return }
        sessions.append(session)
        audio.mixer.add(session.playRing)
        updateAudio()
    }

    func deactivate(_ session: MediaSession) {
        dispatchPrecondition(condition: .onQueue(queue))
        audio.mixer.remove(session.playRing)
        sessions.removeAll { $0 === session }
        updateAudio()
    }

    /// Opens or closes the audio devices to match what's needed.
    private func updateAudio() {
        let wanted = monitoring || !sessions.isEmpty
        guard wanted != audioWanted else { return }
        if wanted {
            audioWanted = true
            lastCapture = DispatchTime.now()
            if !headless { deviceQueue.async { self.startDevice() } }
            startTimerIfNeeded()
        } else {
            timer?.cancel()
            timer = nil
            audioWanted = false
            captureFIFO.removeAll()
            resampler = nil
            if !headless { deviceQueue.async { self.audio.stop() } }
        }
    }

    // Device control (deviceQueue)

    private func startDevice() {
        guard !audio.isRunning, queue.sync(execute: { audioWanted }) else { return }
        do {
            try audio.start(capture: true)
        } catch {
            mediaLog.error("Microphone unavailable (\(error.localizedDescription, privacy: .public)); continuing with playback only")
            do { try audio.start(capture: false) } catch {
                mediaLog.error("Audio output unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
        // A call may have ended while the device was starting.
        if !queue.sync(execute: { audioWanted }) { audio.stop() }
    }

    /// Follows device changes. They come in bursts, so it waits for them to settle.
    private func checkDevices() {
        deviceQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.audio.needsRestart else { return }
            self.restartDevice()
        }
    }

    private func restartDevice() {
        guard !headless, audio.isRunning || queue.sync(execute: { audioWanted }) else { return }
        audio.stop()
        startDevice()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        let raw = audio.captureRing.readAll()
        if !raw.isEmpty {
            lastCapture = DispatchTime.now()
            silenceClock = nil
            let rate = audio.inputSampleRate
            if rate <= 0 || rate == engineSampleRate {
                captureFIFO += raw
            } else {
                if resampler == nil || resamplerRate != rate {
                    resampler = Resampler(from: rate, to: engineSampleRate)
                    resamplerRate = rate
                }
                captureFIFO += resampler?.process(raw) ?? []
            }
        } else if now - lastCapture.uptimeNanoseconds > 120_000_000 {
            // No microphone data: keep the RTP clock running with silence.
            var clock = silenceClock ?? now
            while clock + 20_000_000 <= now {
                captureFIFO += [Float](repeating: 0, count: engineFrameSize)
                clock += 20_000_000
            }
            silenceClock = clock
        }

        if captureFIFO.count > engineFrameSize * 10 {
            captureFIFO.removeFirst(captureFIFO.count - engineFrameSize * 3)
        }
        while captureFIFO.count >= engineFrameSize {
            let frame = Array(captureFIFO[0..<engineFrameSize])
            captureFIFO.removeFirst(engineFrameSize)
            for session in sessions { session.sendFrame(frame) }
        }
        for session in sessions { session.pumpPlayout() }
    }
}
