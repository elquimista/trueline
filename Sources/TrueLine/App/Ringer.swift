import AppKit
import AVFoundation
import TrueLineKit

/// Ringtones synthesized at launch, so the app ships no audio files.
///
/// All playback happens on a private serial queue: starting an audio output can block for seconds
/// (Bluetooth devices waking up, virtual drivers), and that must never freeze the UI during a call.
final class Ringer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.trueline.ringer", qos: .userInitiated)
    private var ringPlayer: AVAudioPlayer?
    private var waitingPlayer: AVAudioPlayer?
    private var previewPlayer: AVAudioPlayer?
    private var waitingTimer: DispatchSourceTimer?
    private var ringing = false

    private var volume: Float {
        Float(UserDefaults.standard.object(forKey: Preferences.ringVolume) as? Double ?? 0.8)
    }

    func startRinging() {
        queue.async { [self] in
            stopCallWaitingLocked()
            guard !ringing else { return }
            ringing = true
            if ringPlayer == nil { ringPlayer = try? AVAudioPlayer(data: Self.ringtone) }
            route(ringPlayer, to: Preferences.ringDevice)
            ringPlayer?.numberOfLoops = -1
            ringPlayer?.volume = volume
            ringPlayer?.currentTime = 0
            ringPlayer?.play()
        }
    }

    /// A discreet double beep while you're already on a call.
    func startCallWaiting() {
        queue.async { [self] in
            stopRingingLocked()
            guard waitingTimer == nil else { return }
            if waitingPlayer == nil { waitingPlayer = try? AVAudioPlayer(data: Self.callWaiting) }
            // You're on a call, so the beep belongs where you're listening.
            route(waitingPlayer, to: Preferences.outputDevice)
            waitingPlayer?.volume = min(1, volume * 0.7)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 4)
            timer.setEventHandler { [weak self] in
                self?.waitingPlayer?.currentTime = 0
                self?.waitingPlayer?.play()
            }
            waitingTimer = timer
            timer.resume()
        }
    }

    /// Plays the ringtone once, as an incoming call would.
    func previewRingtone() {
        preview(on: Preferences.ringDevice, volume: volume)
    }

    /// Plays a sound where calls are heard.
    func previewSpeaker() {
        preview(on: Preferences.outputDevice, volume: 0.8)
    }

    private func preview(on device: String, volume: Float) {
        queue.async { [self] in
            previewPlayer = try? AVAudioPlayer(data: Self.ringtone)
            route(previewPlayer, to: device)
            previewPlayer?.volume = volume
            previewPlayer?.play()
        }
    }

    func stopPreview() {
        queue.async { [self] in previewPlayer?.stop() }
    }

    /// Sends a player to the device chosen under `key`, or the system default if it isn't connected.
    private func route(_ player: AVAudioPlayer?, to key: String) {
        let uid = UserDefaults.standard.string(forKey: key) ?? ""
        player?.currentDevice = AudioDevices.isConnected(uid) ? uid : nil
    }

    func stop() {
        queue.async { [self] in
            stopRingingLocked()
            stopCallWaitingLocked()
        }
    }

    private func stopRingingLocked() {
        ringing = false
        ringPlayer?.stop()
    }

    private func stopCallWaitingLocked() {
        waitingTimer?.cancel()
        waitingTimer = nil
        waitingPlayer?.stop()
    }

    // MARK: Synthesis

    private static let sampleRate = 44100.0

    /// A soft marimba-like arpeggio (E5 G♯5 B5, twice) followed by a pause; loops every 3 s.
    static let ringtone: Data = {
        var samples = [Float](repeating: 0, count: Int(sampleRate * 3.0))
        let notes: [(Double, Double)] = [
            (0.00, 659.25), (0.13, 830.61), (0.26, 987.77),
            (0.62, 659.25), (0.75, 830.61), (0.88, 987.77), (1.01, 1318.5),
        ]
        for (start, frequency) in notes {
            addNote(&samples, start: start, frequency: frequency, length: 0.9, gain: 0.32)
        }
        return wav(samples)
    }()

    static let callWaiting: Data = {
        var samples = [Float](repeating: 0, count: Int(sampleRate * 0.6))
        addNote(&samples, start: 0.0, frequency: 880, length: 0.18, gain: 0.25)
        addNote(&samples, start: 0.25, frequency: 880, length: 0.18, gain: 0.25)
        return wav(samples)
    }()

    private static func addNote(_ samples: inout [Float], start: Double, frequency: Double, length: Double, gain: Float) {
        let begin = Int(start * sampleRate)
        let count = min(Int(length * sampleRate), samples.count - begin)
        guard count > 0 else { return }
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let attack = min(1, t / 0.004)
            let envelope = attack * exp(-t * 7.5)
            let tone = sin(2 * .pi * frequency * t) + 0.35 * sin(2 * .pi * frequency * 4 * t) * exp(-t * 30)
            samples[begin + i] += gain * Float(envelope * tone)
        }
    }

    private static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate) * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        for s in samples { append(Int16(max(-1, min(1, s)) * 32767)) }
        return data
    }
}
