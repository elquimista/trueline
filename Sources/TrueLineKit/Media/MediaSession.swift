import Foundation

/// One call's RTP stream: socket, codec, jitter buffer, DTMF and ringback.
/// All mutable state lives on the media engine's queue.
public final class MediaSession: @unchecked Sendable {
    let socket: UDPSocket
    public let localPort: Int
    /// Public address discovered via STUN, if configured.
    public private(set) var mappedAddress: SocketAddress?
    private weak var engine: MediaEngine?
    private var queue: DispatchQueue { engine?.queue ?? .global() }

    private var negotiated: NegotiatedAudio?
    private var remote: SocketAddress?
    private var encoder: VoiceEncoder?
    private var decoder: VoiceDecoder?
    private var codec: AudioCodec?

    /// Set while the audio is encrypted; then nothing is sent or played without them.
    private var sender: SRTPSender?
    private var receiver: SRTPReceiver?

    private let ssrc = UInt32.random(in: 1...UInt32.max)
    /// Starts low, so losing the first packets can't hide a wrap-around from the far end (RFC 3711 section 3.3.1).
    private var sequence = UInt16.random(in: 0..<0x8000)
    private var timestamp = UInt32.random(in: 0...UInt32.max)
    private var sentFirstPacket = false

    private var muted = false
    private var held = false
    private var ringback = false
    private var ringbackTone = RingbackTone()

    let playRing = FloatRing(capacity: 96000)
    private let jitter = JitterBuffer()
    private var remoteSSRC: UInt32?
    private var lastReceive: DispatchTime?
    private var jitterMs: Double = 0
    private var lastTransit: Double?
    private var latch: (address: SocketAddress, count: Int)?

    private var pendingDigits: [Character] = []
    private var dtmf: (event: UInt8, startTimestamp: UInt32, frames: Int)?
    private var dtmfGapFrames = 0

    private var isActive = false
    private var isClosed = false

    private let statsLock = UnfairLock()
    private var stats = CallQuality()

    init(engine: MediaEngine, socket: UDPSocket) {
        self.engine = engine
        self.socket = socket
        self.localPort = Int(socket.localPort)
    }

    func discoverPublicAddress(stun server: SocketAddress) {
        mappedAddress = STUN.mappedAddress(using: socket, server: server)
    }

    func startReceiving() {
        socket.startReceiving(on: queue) { [weak self] bytes, from in
            self?.receive(bytes, from: from)
        }
    }

    // MARK: Control (thread-safe)

    /// Applies a (re)negotiated stream and starts audio.
    func apply(_ audio: NegotiatedAudio) {
        queue.async { [self] in
            guard !isClosed else { return }
            if codec != audio.codec || negotiated?.payloadType != audio.payloadType {
                encoder = CodecFactory.encoder(for: audio.codec)
                decoder = CodecFactory.decoder(for: audio.codec)
                codec = audio.codec
                jitter.reset()
                playRing.clear()
                remoteSSRC = nil
            }
            // Packet counts belong to a key, so they only start over when the key changes.
            let keys = audio.encryption?.keys, oldKeys = negotiated?.encryption?.keys
            if keys?.local != oldKeys?.local { sender = keys.map { SRTPSender(key: $0.local) } }
            if keys?.remote != oldKeys?.remote { receiver = keys.map { SRTPReceiver(key: $0.remote) } }
            negotiated = audio
            if audio.remotePort > 0, audio.remoteAddress != "0.0.0.0" {
                // Hostnames in SDP are rare; resolve synchronously if needed.
                let ip = SocketAddress(ip: audio.remoteAddress, port: 0) != nil
                    ? audio.remoteAddress
                    : (Resolver.ipv4Addresses(for: audio.remoteAddress).first ?? audio.remoteAddress)
                if let address = SocketAddress(ip: ip, port: UInt16(clamping: audio.remotePort)), latch == nil || remote == nil {
                    remote = address
                }
            }
            activate()
        }
    }

    func setRingback(_ on: Bool) {
        queue.async { [self] in
            guard !isClosed else { return }
            ringback = on
            if on {
                activate()
            } else {
                playRing.clear()
            }
        }
    }

    func setMuted(_ on: Bool) { queue.async { self.muted = on } }

    func setHeld(_ on: Bool) {
        queue.async { [self] in
            held = on
            if on { playRing.clear() }
        }
    }

    func sendDTMF(_ digit: Character) {
        queue.async { [self] in
            guard !isClosed else { return }
            if DTMF.event(for: digit) != nil { pendingDigits.append(digit) }
            if let f = DTMF.frequencies(for: digit) {
                engine?.audio.mixer.tones.play(f.0, f.1, milliseconds: 140)
            }
        }
    }

    func close() {
        queue.async { [self] in
            guard !isClosed else { return }
            isClosed = true
            engine?.deactivate(self)
            socket.close()
        }
    }

    var quality: CallQuality { statsLock.withLock { stats } }

    // MARK: Engine hooks (media queue)

    private func activate() {
        guard !isActive else { return }
        isActive = true
        engine?.activate(self)
    }

    /// Sends one 20 ms frame of captured audio.
    func sendFrame(_ frame: [Float]) {
        guard !isClosed, let audio = negotiated, let remote else { return }
        defer { if let codec { timestamp &+= UInt32(codec.samplesPerFrame) } }
        guard audio.direction.sends else { return }

        if sendDTMFFrame(audio: audio, remote: remote) { return }

        guard let encoder else { return }
        let input = (muted || held) ? [Float](repeating: 0, count: frame.count) : frame
        for payload in encoder.encode(input) {
            let packet = RTPPacket(marker: !sentFirstPacket, payloadType: audio.payloadType, sequence: sequence,
                                   timestamp: timestamp, ssrc: ssrc, payload: payload)
            send(packet, to: remote)
            sequence &+= 1
            sentFirstPacket = true
        }
    }

    private func send(_ packet: RTPPacket, to remote: SocketAddress) {
        let plain = packet.serialized()
        if sender == nil {
            socket.send(plain, to: remote)
        } else if let encrypted = sender?.protect(plain) {
            socket.send(encrypted, to: remote)
        }
    }

    /// Returns true when this frame was used for an RFC 4733 event.
    private func sendDTMFFrame(audio: NegotiatedAudio, remote: SocketAddress) -> Bool {
        guard let pt = audio.dtmfPayloadType else {
            pendingDigits.removeAll()
            return false
        }
        if dtmf == nil {
            if dtmfGapFrames > 0 {
                dtmfGapFrames -= 1
                return false
            }
            guard !pendingDigits.isEmpty, let event = DTMF.event(for: pendingDigits.removeFirst()) else { return false }
            dtmf = (event, timestamp, 0)
        }
        guard var state = dtmf else { return false }
        state.frames += 1
        let unitsPerFrame = audio.dtmfClockRate / 50
        let duration = UInt16(clamping: state.frames * unitsPerFrame)
        let ending = state.frames >= 6
        let flags: UInt8 = (ending ? 0x80 : 0) | 10 // volume -10 dBm0
        let payload = Data([state.event, flags, UInt8(duration >> 8), UInt8(duration & 0xFF)])
        let repeats = ending ? 3 : 1
        for _ in 0..<repeats {
            let packet = RTPPacket(marker: state.frames == 1, payloadType: pt, sequence: sequence,
                                   timestamp: state.startTimestamp, ssrc: ssrc, payload: payload)
            send(packet, to: remote)
            sequence &+= 1
        }
        if ending {
            dtmf = nil
            dtmfGapFrames = 3
        } else {
            dtmf = state
        }
        return true
    }

    /// Moves decoded audio from the jitter buffer into the playback ring.
    func pumpPlayout() {
        guard !isClosed else { return }
        let now = DispatchTime.now()
        let hearingRemote = lastReceive.map { now.uptimeNanoseconds - $0.uptimeNanoseconds < 1_000_000_000 } ?? false

        if ringback && !hearingRemote {
            playRing.primeThreshold = 0
            while playRing.count < engineFrameSize * 3 { playRing.write(ringbackTone.nextFrame()) }
            return
        }

        guard let audio = negotiated, let decoder else { return }
        if held || !audio.direction.receives {
            while jitter.pop() != nil {}
            return
        }

        let jitterSamples = Int(jitterMs * 2.5 * engineSampleRate / 1000)
        let target = min(max(engineFrameSize * 3, engineFrameSize * 2 + jitterSamples), engineFrameSize * 15)
        playRing.primeThreshold = target

        while playRing.count < target + engineFrameSize {
            guard let item = jitter.pop() else { break }
            switch item {
            case .packet(let p): playRing.write(decoder.decode(p.payload))
            case .lost: playRing.write(decoder.conceal())
            }
        }
        // Bound latency: if far more is queued than needed, drop the oldest audio.
        while jitter.depth > 12, let item = jitter.pop() {
            if case .packet(let p) = item { playRing.write(decoder.decode(p.payload)) }
        }
        let excess = playRing.count - (target + engineFrameSize * 6)
        if excess > 0 { playRing.discard(excess) }

        statsLock.withLock {
            stats.packetsReceived = jitter.received
            stats.packetsLost = jitter.lost
            stats.jitterMs = jitterMs
            stats.bufferMs = Double(playRing.count) / engineSampleRate * 1000
        }
    }

    private func receive(_ bytes: UnsafeRawBufferPointer, from: SocketAddress) {
        guard !isClosed, let audio = negotiated else { return }
        let received = receiver == nil ? RTPPacket.parse(bytes) : receiver?.unprotect(bytes)?.withUnsafeBytes { RTPPacket.parse($0) }
        guard let packet = received else { return }
        guard packet.payloadType == audio.payloadType || packet.payloadType == audio.dtmfPayloadType else { return }

        // Symmetric RTP: follow the far end if it sends from somewhere other than its SDP address (NAT).
        if from != remote {
            if latch?.address == from { latch!.count += 1 } else { latch = (from, 1) }
            if latch!.count >= 3 {
                remote = from
                latch = nil
            }
        } else {
            latch = nil
        }

        lastReceive = DispatchTime.now()
        guard packet.payloadType == audio.payloadType else { return }
        if remoteSSRC != packet.ssrc {
            if remoteSSRC != nil {
                jitter.reset()
                lastTransit = nil
            }
            remoteSSRC = packet.ssrc
        }
        jitter.insert(packet)

        // RFC 3550 interarrival jitter, in milliseconds.
        let clock = Double(audio.codec.clockRate)
        let arrival = Double(DispatchTime.now().uptimeNanoseconds) / 1e9 * clock
        let transit = arrival - Double(packet.timestamp)
        if let last = lastTransit {
            var d = abs(transit - last)
            if d > clock { d = 0 } // timestamp jump, ignore
            jitterMs += (d / clock * 1000 - jitterMs) / 16
        }
        lastTransit = transit
    }
}
