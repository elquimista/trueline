@testable import TrueLineKit
import XCTest

final class SRTPTests: XCTestCase {
    private func hex(_ text: String) -> Data {
        let digits = Array(text.filter { !$0.isWhitespace })
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
    }

    private var key: SRTPKey {
        SRTPKey(suite: .aes128Tag80, key: hex("E1F97A0D3E018BE0D64FA32C06DE4139"), salt: hex("0EC675AD498AFEEBB6960B3AABE6"))
    }

    private func packet(_ sequence: UInt16, ssrc: UInt32 = 0xCAFEBABE, payload: String = "hello") -> Data {
        RTPPacket(marker: false, payloadType: 0, sequence: sequence, timestamp: 1, ssrc: ssrc, payload: Data(payload.utf8)).serialized()
    }

    private func open(_ data: Data, _ receiver: inout SRTPReceiver) -> Data? {
        data.withUnsafeBytes { receiver.unprotect($0) }.map { Data($0) }
    }

    // MARK: Published values

    /// RFC 3711 appendix B.2.
    func testCounterModeMatchesTheStandard() {
        let stream = AESCounter(key: hex("2B7E151628AED2A6ABF7158809CF4F3C"))
            .keyStream(from: [UInt8](hex("F0F1F2F3F4F5F6F7F8F9FAFBFCFD")), count: 0xFF02 * 16)
        XCTAssertEqual(Data(stream[0..<48]), hex("""
            E03EAD0935C95E80E166B16DD92B4EB4 D23513162B02D0F72A43A2FE4A5F97AB 41E95B3BB0A2E8DD477901E4FCA894C0
            """))
        XCTAssertEqual(Data(stream[(0xFEFF * 16)..<(0xFF02 * 16)]), hex("""
            EC8CDF7398607CB0F2D21675EA9EA1E4 362B7C3C6773516318A077D7FC5073AE 6A2CC3787889374FBEB4C81B17BA6C44
            """))
    }

    /// RFC 3711 appendix B.3.
    func testKeyDerivationMatchesTheStandard() {
        XCTAssertEqual(Data(SRTPCipher.derive(from: key, label: 0, count: 16)), hex("C61E7A93744F39EE10734AFE3FF7A087"))
        XCTAssertEqual(Data(SRTPCipher.derive(from: key, label: 1, count: 94)), hex("""
            CEBE321F6FF7716B6FD4AB49AF256A15 6D38BAA48F0A0ACF3C34E2359E6CDBCE E049646C43D9327AD175578EF7227098
            6371C10C9A369AC2F94A8C5FBCDDDC25 6D6E919A48B610EF17C2041E47403576 6B68642C59BBFC2F34DB60DBDFB2
            """))
        XCTAssertEqual(Data(SRTPCipher.derive(from: key, label: 2, count: 14)), hex("30CBBC08863D8C85D49DB34A9AE1"))
    }

    /// The whole-packet example that Cisco's libsrtp checks itself with.
    func testProtectedPacketMatchesLibsrtp() throws {
        let plain = hex("800F1234DECAFBADCAFEBABE ABABABABABABABABABABABABABABABAB")
        let protected = hex("800F1234DECAFBADCAFEBABE 4E55DC4CE79978D88CA4D215949D2402 B78D6ACC99EA179B8DBB")
        var sender = SRTPSender(key: key), receiver = SRTPReceiver(key: key)
        XCTAssertEqual(sender.protect(plain), protected)
        XCTAssertEqual(open(protected, &receiver), plain)
    }

    // MARK: Streams

    func testBothSuitesRoundTrip() throws {
        for suite in SRTPSuite.allCases {
            let key = SRTPKey.random(suite)
            var sender = SRTPSender(key: key), receiver = SRTPReceiver(key: key)
            let sent = try XCTUnwrap(sender.protect(packet(1)))
            XCTAssertEqual(sent.count, packet(1).count + suite.tagLength)
            XCTAssertNil(sent.range(of: Data("hello".utf8)))
            XCTAssertEqual(open(sent, &receiver), packet(1))
        }
    }

    func testRefusesAlteredAndForeignPackets() throws {
        var sender = SRTPSender(key: key)
        let sent = try XCTUnwrap(sender.protect(packet(7)))
        for position in sent.indices {
            var altered = sent
            altered[position] ^= 0x01
            var receiver = SRTPReceiver(key: key)
            XCTAssertNil(open(altered, &receiver), "byte \(position)")
        }
        var receiver = SRTPReceiver(key: key), other = SRTPReceiver(key: .random(.aes128Tag80))
        XCTAssertNil(open(sent, &other))
        XCTAssertNil(open(packet(7), &receiver), "plain RTP")
        for length in 0..<sent.count { XCTAssertNil(open(sent.prefix(length), &receiver), "cut to \(length)") }
        XCTAssertEqual(open(sent, &receiver), packet(7), "refused packets must not get in the way of real ones")
    }

    func testRefusesReplaysButAcceptsLatePackets() throws {
        var sender = SRTPSender(key: key), receiver = SRTPReceiver(key: key)
        let sent = try (1...100).map { try XCTUnwrap(sender.protect(packet(UInt16($0)))) }
        XCTAssertNotNil(open(sent[0], &receiver))
        XCTAssertNil(open(sent[0], &receiver))
        XCTAssertNotNil(open(sent[70], &receiver))
        XCTAssertNotNil(open(sent[69], &receiver), "one late packet")
        XCTAssertNil(open(sent[69], &receiver), "the same packet again")
        XCTAssertNotNil(open(sent[7], &receiver), "the oldest still allowed")
        XCTAssertNil(open(sent[6], &receiver), "too old to tell")
        XCTAssertNil(open(sent[0], &receiver))
        XCTAssertNotNil(open(sent[99], &receiver))
    }

    func testSequenceNumbersWrapAround() throws {
        var sender = SRTPSender(key: key), receiver = SRTPReceiver(key: key)
        var sequence: UInt16 = 65_000, delayed: Data?
        for count in 0..<140_000 { // more than two full turns
            let plain = packet(sequence)
            let sent = try XCTUnwrap(sender.protect(plain))
            if sequence == 65_535 {
                delayed = sent // arrives after the wrap
            } else if count % 97 != 0 { // some never arrive
                XCTAssertEqual(open(sent, &receiver), plain, "packet \(count)")
            }
            if sequence == 3, let late = delayed { XCTAssertEqual(open(late, &receiver), packet(65_535)) }
            sequence &+= 1
        }
    }

    func testEachSourceIsCountedSeparately() throws {
        var first = SRTPSender(key: key), second = SRTPSender(key: key), receiver = SRTPReceiver(key: key)
        XCTAssertNotNil(open(try XCTUnwrap(first.protect(packet(40_000, ssrc: 1))), &receiver))
        XCTAssertNotNil(open(try XCTUnwrap(second.protect(packet(5, ssrc: 2))), &receiver))
        XCTAssertNotNil(open(try XCTUnwrap(first.protect(packet(40_001, ssrc: 1))), &receiver))
    }

    func testSkipsHeaderExtensionsAndKeyIdentifiers() throws {
        // One extra source and a one-word extension, which stay readable.
        let header = hex("910003E8 00000001 CAFEBABE 11111111 BEDE0001 10AA0000")
        let plain = header + Data("hello".utf8)
        var sender = SRTPSender(key: key)
        let sent = try XCTUnwrap(sender.protect(plain))
        XCTAssertEqual(sent.prefix(header.count), header)

        let tagged = sent.dropLast(10) + hex("01") + sent.suffix(10)
        var identified = key
        identified.identifierLength = 1
        var receiver = SRTPReceiver(key: identified)
        let opened = try XCTUnwrap(open(Data(tagged), &receiver))
        XCTAssertEqual(opened, plain)
        XCTAssertEqual(opened.withUnsafeBytes { RTPPacket.parse($0) }?.payload, Data("hello".utf8))
    }

    // MARK: Session descriptions

    private let secret = "inline:PS1uQCVeeCFCanVmcjkpPywjNWhcYD0mXXtxaVBR"

    /// The examples in RFC 4568, and lines TrueLine can't honor.
    func testReadsCryptoLines() throws {
        let line = try XCTUnwrap(SDPCrypto("1 AES_CM_128_HMAC_SHA1_80 \(secret)|2^20|1:32"))
        XCTAssertEqual(line.tag, 1)
        XCTAssertEqual(line.key.suite, .aes128Tag80)
        XCTAssertEqual(line.key.identifierLength, 32)
        XCTAssertEqual((line.key.key + line.key.salt).base64EncodedString(), String(secret.dropFirst(7)))
        XCTAssertEqual(SDPCrypto("2 AES_CM_128_HMAC_SHA1_32 \(secret)|2^20 WSH=128")?.key.suite, .aes128Tag32)
        XCTAssertEqual(SDPCrypto("1 AES_CM_128_HMAC_SHA1_80 \(secret)")?.attribute.value, "1 AES_CM_128_HMAC_SHA1_80 \(secret)")

        XCTAssertNil(SDPCrypto("1 F8_128_HMAC_SHA1_80 \(secret)"))
        XCTAssertNil(SDPCrypto("1 AES_CM_128_HMAC_SHA1_80 \(secret) UNENCRYPTED_SRTP"))
        XCTAssertNil(SDPCrypto("1 AES_CM_128_HMAC_SHA1_80 \(secret) KDR=1"))
        XCTAssertNil(SDPCrypto("1 AES_CM_128_HMAC_SHA1_80 inline:c2hvcnQ="))
        XCTAssertNil(SDPCrypto("1 AES_CM_128_HMAC_SHA1_80 \(secret)|2^20|1:4;\(secret)|2^20|2:4"))
        XCTAssertNil(SDPCrypto(""))
    }

    func testHidesKeysInTheLog() {
        let text = "a=crypto:1 AES_CM_128_HMAC_SHA1_80 \(secret)|2^20|1:4;\(secret)\r\na=sendrecv\r\n"
        XCTAssertEqual(SDPCrypto.hidingKeys(in: text),
                       "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:(hidden)|2^20|1:4;inline:(hidden)\r\na=sendrecv\r\n")
    }

    private func offer(_ streams: String...) throws -> SessionDescription {
        try XCTUnwrap(SessionDescription(parsing: "v=0\r\no=- 1 1 IN IP4 1.2.3.4\r\ns=-\r\nc=IN IP4 1.2.3.4\r\nt=0 0\r\n"
            + streams.joined()))
    }

    private func answer(_ offer: SessionDescription, _ encryption: MediaEncryption) -> (SessionDescription, NegotiatedAudio)? {
        SDPNegotiator.answer(to: offer, sessionID: 1, version: 1, address: "5.6.7.8", port: 6000, codecs: [.pcmu],
                             localHold: false, encryption: encryption)
    }

    func testAnswersEveryWayEncryptionIsOffered() throws {
        let plain = "m=audio 4000 RTP/AVP 0\r\n"
        let secure = "m=audio 4002 RTP/SAVP 0\r\na=crypto:1 F8_128_HMAC_SHA1_80 \(secret)\r\na=crypto:4 AES_CM_128_HMAC_SHA1_32 \(secret)\r\n"
        let suggested = plain + "a=crypto:1 AES_CM_128_HMAC_SHA1_80 \(secret)\r\n"

        // Only encrypted: take the first line we know, under its own number, with a key of our own.
        XCTAssertNil(answer(try offer(secure), .off))
        let (reply, audio) = try XCTUnwrap(answer(try offer(secure), .whenAvailable))
        XCTAssertEqual(reply.media[0].proto, "RTP/SAVP")
        XCTAssertEqual(reply.media[0].crypto, [SDPCrypto(tag: 4, key: try XCTUnwrap(audio.encryption).keys.local)])
        XCTAssertEqual(audio.encryption?.keys.remote.suite, .aes128Tag32)
        XCTAssertNotEqual(audio.encryption?.keys.local.key, audio.encryption?.keys.remote.key)

        // Two streams to choose from.
        let both = try offer(plain, secure)
        XCTAssertEqual(answer(both, .required)?.0.media.map(\.port), [0, 6000])
        XCTAssertEqual(answer(both, .whenAvailable)?.0.media.map(\.port), [0, 6000])
        XCTAssertEqual(answer(both, .off)?.0.media.map(\.port), [6000, 0])

        // Suggested on a plain stream.
        let accepted = try XCTUnwrap(answer(try offer(suggested), .whenAvailable))
        XCTAssertEqual(accepted.0.media[0].proto, "RTP/AVP")
        XCTAssertEqual(accepted.0.media[0].crypto.count, 1)
        XCTAssertNotNil(accepted.1.encryption)
        let ignored = try XCTUnwrap(answer(try offer(suggested), .off))
        XCTAssertTrue(ignored.0.media[0].crypto.isEmpty)
        XCTAssertNil(ignored.1.encryption)

        XCTAssertNil(answer(try offer(plain), .required))
        XCTAssertNil(answer(try offer("m=audio 4002 RTP/SAVP 0\r\n"), .whenAvailable), "encrypted, but no key")
    }

    func testReadsAnswersToAnEncryptedOffer() throws {
        let mine = SDPCrypto(tag: 1, key: .random(.aes128Tag80))
        func read(_ stream: String, _ encryption: MediaEncryption) throws -> NegotiatedAudio? {
            SDPNegotiator.negotiate(answer: try offer(stream), codecs: [.pcmu], localHold: false,
                                    crypto: .init(profile: .secure, crypto: mine), encryption: encryption)
        }
        let good = "m=audio 4000 RTP/SAVP 0\r\na=crypto:1 AES_CM_128_HMAC_SHA1_80 \(secret)\r\n"
        XCTAssertEqual(try read(good, .required)?.encryption?.keys.local, mine.key)
        XCTAssertNotNil(try read(good, .whenAvailable)?.encryption)
        XCTAssertNil(try read("m=audio 4000 RTP/AVP 0\r\n", .required))
        let plain = try XCTUnwrap(try read("m=audio 4000 RTP/AVP 0\r\n", .whenAvailable))
        XCTAssertNil(plain.encryption)
        XCTAssertNil(try read("m=audio 4000 RTP/SAVP 0\r\n", .whenAvailable), "encrypted, but no key")
        XCTAssertNil(try read(good.replacingOccurrences(of: "crypto:1", with: "crypto:2"), .required), "not a line we offered")
    }

    // MARK: Settings and streams

    func testEncryptionFollowsTheTransportUntilChosen() throws {
        var account = try JSONDecoder().decode(AccountConfiguration.self, from: Data(#"{"username":"me","transport":"tls"}"#.utf8))
        XCTAssertEqual(account.encryption, .whenAvailable, "accounts saved before this setting existed")
        account.transport = .udp
        XCTAssertEqual(account.encryption, .off)
        account.chosenEncryption = .required
        let copy = try JSONDecoder().decode(AccountConfiguration.self, from: JSONEncoder().encode(account))
        XCTAssertEqual(copy.encryption, .required)
    }

    /// What leaves the Mac is encrypted, and plain packets that arrive are ignored.
    func testNothingPlainIsSentOrPlayed() throws {
        let engine = PhoneEngine(headless: true)
        let far = try UDPSocket(port: 0)
        defer { far.close() }
        let keys = SRTPKeyPair(local: .random(.aes128Tag80), remote: .random(.aes128Tag80))
        let lock = NSLock()
        var received: [Data] = [], sources: [SocketAddress] = []
        far.startReceiving(on: DispatchQueue(label: "far")) { bytes, from in
            lock.withLock {
                received.append(Data(bytes))
                sources.append(from)
            }
        }
        let ready = expectation(description: "session")
        var made: MediaSession?
        engine.media.makeSession(stunServer: nil) { made = try? $0.get(); ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let session = try XCTUnwrap(made)
        defer { session.close() }
        session.apply(NegotiatedAudio(codec: .pcmu, payloadType: 0, dtmfPayloadType: 101, dtmfClockRate: 8000,
                                      remoteAddress: "127.0.0.1", remotePort: Int(far.localPort), direction: .sendrecv,
                                      remoteHold: false, encryption: EncryptedAudio(profile: .secure, tag: 1, keys: keys)))
        session.sendDTMF("5")
        let deadline = Date().addingTimeInterval(5)
        while lock.withLock({ received.count }) < 40, Date() < deadline { usleep(20_000) }

        var receiver = SRTPReceiver(key: keys.local)
        let packets = lock.withLock { received }
        let opened = packets.compactMap { data in open(data, &receiver).flatMap { $0.withUnsafeBytes { RTPPacket.parse($0) } } }
        XCTAssertGreaterThanOrEqual(packets.count, 40)
        XCTAssertEqual(opened.count, packets.count)
        XCTAssertTrue(opened.contains { $0.payloadType == 101 }, "keypad tones too")

        let destination = try XCTUnwrap(lock.withLock { sources.first })
        var sender = SRTPSender(key: keys.remote)
        for sequence in UInt16(1)...20 { far.send(packet(sequence), to: destination) }
        usleep(200_000)
        XCTAssertEqual(session.quality.packetsReceived, 0)
        for sequence in UInt16(1)...20 { far.send(try XCTUnwrap(sender.protect(packet(sequence))), to: destination) }
        usleep(200_000)
        XCTAssertEqual(session.quality.packetsReceived, 20)
    }
}
