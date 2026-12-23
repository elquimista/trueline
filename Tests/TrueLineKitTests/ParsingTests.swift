@testable import TrueLineKit
import XCTest

final class ParsingTests: XCTestCase {
    func testReplaces() throws {
        // The example in RFC 3891, and the way a transfer carries it (RFC 5589).
        let value = try XCTUnwrap(Replaces("98732@sip.example.com ;from-tag=r33th4x0r ;to-tag=ff87ff"))
        XCTAssertEqual(value, Replaces(callID: "98732@sip.example.com", toTag: "ff87ff", fromTag: "r33th4x0r"))
        XCTAssertEqual(value.uriHeader, "Replaces=98732%40sip.example.com%3Bto-tag%3Dff87ff%3Bfrom-tag%3Dr33th4x0r")
        let address = try XCTUnwrap(NameAddr("<sip:carol@example.com?\(value.uriHeader)&Require=replaces>"))
        XCTAssertEqual(address.uri.headers.flatMap { Replaces(uriHeaders: $0) }, value)
        XCTAssertEqual(address.uri.user, "carol")
        XCTAssertEqual(Replaces("a;to-tag=b;from-tag=c;early-only")?.earlyOnly, true)

        XCTAssertNil(Replaces("a"))
        XCTAssertNil(Replaces("a;to-tag=b"))
        XCTAssertNil(Replaces(";to-tag=b;from-tag=c"))
        XCTAssertNil(Replaces(uriHeaders: "Subject=hello"))
        XCTAssertNil(Replaces(uriHeaders: "Replaces=a%0D%0AX-Evil:%201%3Bto-tag%3Db%3Bfrom-tag%3Dc"), "can't add headers of its own")
    }

    func testParsesRequestWithCompactAndFoldedHeaders() throws {
        let raw = """
        INVITE sip:bob@example.com SIP/2.0\r
        v: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKabc;rport\r
        Via: SIP/2.0/UDP proxy.example.com;branch=z9hG4bKdef\r
        f: "Alice, A" <sip:alice@example.com>;tag=1928301774\r
        t: <sip:bob@example.com>\r
        i: a84b4c76e66710\r
        CSeq: 314159 INVITE\r
        Subject: a long\r
         folded subject\r
        m: <sip:alice@10.0.0.1:5060>\r
        c: application/sdp\r
        l: 4\r
        \r
        test
        """
        let message = try XCTUnwrap(SIPMessage.parse(Data(raw.utf8)))
        XCTAssertEqual(message.method, "INVITE")
        XCTAssertEqual(message.requestURI, "sip:bob@example.com")
        XCTAssertEqual(message.headerValues("Via").count, 2)
        XCTAssertEqual(message.topVia?.branch, "z9hG4bKabc")
        XCTAssertEqual(message.from?.displayName, "Alice, A")
        XCTAssertEqual(message.from?.tag, "1928301774")
        XCTAssertEqual(message.callID, "a84b4c76e66710")
        XCTAssertEqual(message.cseq?.number, 314159)
        XCTAssertEqual(message.header("Subject"), "a long folded subject")
        XCTAssertEqual(message.contact?.uri.port, 5060)
        XCTAssertEqual(message.bodyText, "test")
        XCTAssertTrue(message.hasSDP)
    }

    func testSerializationRoundTrip() throws {
        var m = SIPMessage(method: "MESSAGE", uri: "sip:+15551234567@example.com")
        m.add("Via", "SIP/2.0/TCP 192.168.1.5:53000;branch=z9hG4bK1;rport")
        m.add("From", "<sip:alice@example.com>;tag=x")
        m.add("To", "<sip:+15551234567@example.com>")
        m.add("Call-ID", "abc")
        m.add("CSeq", "1 MESSAGE")
        m.add("Content-Type", "text/plain;charset=UTF-8")
        m.body = Data("Hello 👋".utf8)
        let parsed = try XCTUnwrap(SIPMessage.parse(m.serialized()))
        XCTAssertEqual(parsed.bodyText, "Hello 👋")
        XCTAssertEqual(parsed.header("Content-Length"), "\(Data("Hello 👋".utf8).count)")
        XCTAssertEqual(parsed.to?.uri.user, "+15551234567")
    }

    func testStreamFramingSplitsMessagesAndSkipsKeepAlives() throws {
        var a = SIPMessage(code: 200)
        a.add("CSeq", "1 OPTIONS")
        var b = SIPMessage(method: "MESSAGE", uri: "sip:a@b")
        b.add("CSeq", "2 MESSAGE")
        b.body = Data("hi".utf8)
        var buffer = Data("\r\n\r\n".utf8) + a.serialized() + b.serialized().prefix(10)
        XCTAssertNotNil(SIPMessage.nextStreamFrame(&buffer))
        XCTAssertNil(SIPMessage.nextStreamFrame(&buffer))
        buffer += b.serialized().dropFirst(10)
        let frame = try XCTUnwrap(SIPMessage.nextStreamFrame(&buffer))
        XCTAssertEqual(SIPMessage.parse(frame)?.bodyText, "hi")
        XCTAssertTrue(buffer.isEmpty)
    }

    func testURIAndNameAddr() throws {
        let uri = try XCTUnwrap(SIPURI("sip:alice:secret@[2001:db8::1]:5070;transport=tcp;lr?subject=x"))
        XCTAssertEqual(uri.user, "alice")
        XCTAssertEqual(uri.host, "2001:db8::1")
        XCTAssertEqual(uri.port, 5070)
        XCTAssertEqual(uri.transport, "tcp")
        XCTAssertTrue(uri.params.has("lr"))
        XCTAssertEqual(uri.description, "sip:alice:secret@[2001:db8::1]:5070;transport=tcp;lr?subject=x")

        let addr = try XCTUnwrap(NameAddr("sip:bob@example.com;tag=88"))
        XCTAssertEqual(addr.tag, "88")
        XCTAssertNil(addr.uri.params.value("tag"))

        let quoted = try XCTUnwrap(NameAddr(#""Doe \"JD\" <x>" <sip:jd@example.com>;expires=60"#))
        XCTAssertEqual(quoted.displayName, #"Doe "JD" <x>"#)
        XCTAssertEqual(quoted.params.value("expires"), "60")

        let tel = try XCTUnwrap(SIPURI("tel:+15551234567;phone-context=example.com"))
        XCTAssertEqual(tel.user, "+15551234567")
    }

    func testVia() throws {
        let via = try XCTUnwrap(Via("SIP/2.0/UDP 192.0.2.1:5060;branch=z9hG4bK776;received=203.0.113.9;rport=40000"))
        XCTAssertEqual(via.transport, "UDP")
        XCTAssertEqual(via.branch, "z9hG4bK776")
        XCTAssertEqual(via.received, "203.0.113.9")
        XCTAssertEqual(via.rport, 40000)
    }

    func testDigestMatchesRFC2617Example() throws {
        let challenge = try XCTUnwrap(DigestChallenge(header: #"Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#))
        let header = challenge.authorization(method: "GET", uri: "/dir/index.html", username: "Mufasa",
                                             password: "Circle Of Life", nonceCount: 1, cnonce: "0a4f113b")
        XCTAssertTrue(header.contains(#"response="6629fae49393a05397450978507c4ef1""#), header)
        XCTAssertTrue(header.contains("qop=auth"))
        XCTAssertTrue(header.contains(#"opaque="5ccc069c403ebaf9f0171e9517f40e41""#))
    }

    func testDigestSHA256() throws {
        // RFC 7616 section 3.9.1 example.
        let challenge = try XCTUnwrap(DigestChallenge(header: #"Digest realm="http-auth@example.org", qop="auth, auth-int", algorithm=SHA-256, nonce="7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v", opaque="FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS""#))
        let header = challenge.authorization(method: "GET", uri: "/dir/index.html", username: "Mufasa",
                                             password: "Circle of Life", nonceCount: 1,
                                             cnonce: "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ")
        XCTAssertTrue(header.contains(#"response="753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1""#), header)
    }

    func testPhoneNumberHelpers() {
        XCTAssertEqual(PhoneNumber.dialString("+1 (555) 123-4567"), "+15551234567")
        XCTAssertEqual(PhoneNumber.dialString("alice.smith"), "alice.smith")
        XCTAssertEqual(PhoneNumber.matchKey("+1 555 123 4567"), PhoneNumber.matchKey("(555) 123-4567"))
        XCTAssertEqual(PhoneNumber.pretty("5551234567"), "(555) 123-4567")
    }

    func testCPIM() {
        let body = "From: <sip:a@b>\r\nTo: <sip:c@d>\r\n\r\nContent-Type: text/plain\r\n\r\nHello there"
        XCTAssertEqual(read("message/cpim", body), MessageBody(text: "Hello there"))
        XCTAssertEqual(read("message/cpim", "From: <sip:a@b>\n\nHello\n\nthere"), MessageBody(text: "Hello\n\nthere"), "without headers of its own")
        XCTAssertTrue(read("message/cpim", "From: <sip:a@b>\r\n\r\nContent-Type: message/imdn+xml\r\n\r\n<imdn/>").isEmpty, "a receipt")
    }

    func testReadsWhenATextWasSent() {
        let sent = Date(timeIntervalSince1970: 1_289_690_940)
        for value in ["Sat, 13 Nov 2010 23:29:00 GMT", " Sat, 13 Nov 2010 23:29:00 UTC", "Sat, 13 Nov 2010 15:29:00 -0800"] {
            XCTAssertEqual(SentTime.header(value), sent, value)
        }
        for value in [nil, "", "yesterday", "2010-11-13"] { XCTAssertNil(SentTime.header(value)) }
        for time in ["2010-11-13T15:29:00-08:00", "2010-11-13T23:29:00Z", "2010-11-13T23:29:00.000Z"] {
            let body = read("message/cpim", "From: <sip:a@b>\r\nDateTime: \(time)\r\n\r\nContent-Type: text/plain\r\n\r\nDateTime: noon")
            XCTAssertEqual(body.sent, sent, time)
            XCTAssertEqual(body.text, "DateTime: noon")
        }
        XCTAssertNil(read("message/cpim", "From: <sip:a@b>\r\nDateTime: soon\r\n\r\nContent-Type: text/plain\r\n\r\nHi").sent)
    }

    func testUsesTheSentTimeOnlyForLateTexts() {
        let now = Date(), hour: TimeInterval = 3600
        XCTAssertEqual(SentTime.best(of: [now - hour], arrived: now), now - hour)
        XCTAssertEqual(SentTime.best(of: [nil, now - hour], arrived: now), now - hour)
        XCTAssertEqual(SentTime.best(of: [now + hour, now - hour], arrived: now), now - hour, "a wrong clock doesn't hide a right one")
        for (time, why) in [(now - 60, "just now"), (now + hour, "in the future"), (Date(timeIntervalSince1970: 0), "a clock that was never set")] {
            XCTAssertEqual(SentTime.best(of: [time], arrived: now), now, why)
        }
        XCTAssertEqual(SentTime.best(of: [nil, nil], arrived: now), now)
    }

    private func read(_ type: String?, _ body: String) -> MessageBody { MessageBody(contentType: type, body: Data(body.utf8)) }

    func testMessagesWithPictures() {
        XCTAssertEqual(read("text/plain;charset=UTF-8", "Hi 👋"), MessageBody(text: "Hi 👋"))
        XCTAssertEqual(read(nil, "Hi"), MessageBody(text: "Hi"))
        XCTAssertEqual(read("image/jpeg", "\u{FF}"), MessageBody(attachments: [.picture]))

        // What a phone sends: a layout, the words and the pictures. The words can be encoded, and the marker's case matters.
        var body = Data("This is for old mail apps.\r\n--Ab1\r\nContent-Type: application/smil\r\n\r\n<smil/>\r\n--Ab1\r\ncontent-type: text/plain;\r\n charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n\(Data("Look at this 👀".utf8).base64EncodedString())\r\n--Ab1\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        body += Data([0xFF, 0xD8, 0x0A, 0x0A, 0x2D, 0x2D, 0x00]) + Data("\r\n--Ab1\r\nContent-Type: video/mp4\r\n\r\nx\r\n--Ab1--\r\n".utf8)
        let mixed = MessageBody(contentType: "multipart/mixed; boundary=\"Ab1\"", body: body)
        XCTAssertEqual(mixed, MessageBody(text: "Look at this 👀", attachments: [.picture, .video]))
        XCTAssertEqual(read("multipart/related;boundary=b;x=y", "--b\n\nHi=\n--b\nContent-Type: text/plain\nContent-Transfer-Encoding: quoted-printable\n\ncaf=C3=A9 =\nole").text, "Hi=\ncafé ole",
                       "no headers, and cut off")
        XCTAssertEqual(read("multipart/alternative;boundary=b", "--b\r\nContent-Type: text/html\r\n\r\n<b>Hi</b>\r\n--b\r\nContent-Type: text/plain\r\n\r\nHi\r\n--b--").text, "Hi")

        let shared = "<file><file-info type=\"thumbnail\"><content-type>image/png</content-type></file-info><file-info type=\"file\"><content-type>video/mp4</content-type></file-info></file>"
        XCTAssertEqual(read("application/vnd.gsma.rcs-ft-http+xml", shared), MessageBody(attachments: [.video]))
        XCTAssertEqual(read("application/pdf", "x"), MessageBody(attachments: [.file]))
    }

    /// The sender is told about what we can't read, but not about what isn't for reading.
    func testMessagesNobodyCanRead() {
        XCTAssertEqual(read("application/im-iscomposing+xml", "<isComposing/>"), MessageBody())
        for type in ["application/pidf+xml", "message/external-body", "multipart/mixed", "multipart/mixed;boundary=b", "nonsense"] {
            XCTAssertEqual(read(type, "x"), MessageBody(isUnderstood: false), type)
        }
        var nested = "x"
        for level in 0..<2000 { nested = "--b\(level)\nContent-Type: multipart/mixed;boundary=b\(level - 1)\n\n" + nested }
        XCTAssertFalse(read("multipart/mixed;boundary=b1999", nested).isUnderstood, "never ends")
    }
}

final class SDPTests: XCTestCase {
    /// Whoever changes a call while we have them on hold must still be told so.
    func testAnswersSayWhenWeAreHolding() throws {
        for (theirs, held, free) in [("sendrecv", "sendonly", "sendrecv"), ("sendonly", "inactive", "recvonly"), ("inactive", "inactive", "inactive")] {
            let offer = try XCTUnwrap(SessionDescription(parsing: "v=0\r\no=- 1 1 IN IP4 1.2.3.4\r\ns=-\r\nc=IN IP4 1.2.3.4\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\na=\(theirs)\r\n"))
            for (holding, expected) in [(true, held), (false, free)] {
                let answer = SDPNegotiator.answer(to: offer, sessionID: 1, version: 1, address: "5.6.7.8", port: 6000, codecs: [.pcmu],
                                                  localHold: holding)
                XCTAssertEqual(answer?.0.media[0].direction?.rawValue, expected, "\(theirs), holding: \(holding)")
            }
        }
    }

    func testOfferAnswerPicksOffererPreferenceAndDTMF() throws {
        let offer = SDPNegotiator.offer(sessionID: 1, version: 1, address: "10.0.0.1", port: 4000,
                                        codecs: [.opus, .pcmu, .pcma], direction: .sendrecv)
        let parsed = try XCTUnwrap(SessionDescription(parsing: offer.text))
        XCTAssertEqual(parsed.media.first?.formats, ["111", "0", "8", "100", "101"])

        let (answer, negotiated) = try XCTUnwrap(SDPNegotiator.answer(to: parsed, sessionID: 2, version: 1, address: "10.0.0.2",
                                                                      port: 5000, codecs: [.pcmu, .opus], localHold: false))
        XCTAssertEqual(negotiated.codec, .opus)
        XCTAssertEqual(negotiated.dtmfPayloadType, 100)
        XCTAssertEqual(negotiated.remoteAddress, "10.0.0.1")
        XCTAssertEqual(negotiated.remotePort, 4000)
        XCTAssertEqual(negotiated.direction, .sendrecv)

        let back = try XCTUnwrap(SDPNegotiator.negotiate(answer: SessionDescription(parsing: answer.text)!,
                                                         codecs: AudioCodec.allCases, localHold: false))
        XCTAssertEqual(back.codec, .opus)
        XCTAssertEqual(back.remotePort, 5000)
    }

    func testHoldDirections() throws {
        let offer = SDPNegotiator.offer(sessionID: 1, version: 2, address: "10.0.0.1", port: 4000,
                                        codecs: [.pcmu], direction: .sendonly)
        let (answer, negotiated) = try XCTUnwrap(SDPNegotiator.answer(to: offer, sessionID: 2, version: 1, address: "10.0.0.2",
                                                                      port: 5000, codecs: [.pcmu], localHold: false))
        XCTAssertEqual(negotiated.direction, .recvonly)
        XCTAssertTrue(negotiated.remoteHold)
        XCTAssertTrue(answer.text.contains("a=recvonly"), answer.text)
    }

    func testRejectsExtraStreamsAndIncompatibleOffers() throws {
        let text = """
        v=0\r
        o=- 1 1 IN IP4 1.2.3.4\r
        s=-\r
        c=IN IP4 1.2.3.4\r
        t=0 0\r
        m=audio 4000 RTP/AVP 18 0\r
        a=rtpmap:18 G729/8000\r
        m=video 4002 RTP/AVP 96\r
        a=rtpmap:96 H264/90000\r
        """
        let offer = try XCTUnwrap(SessionDescription(parsing: text))
        let (answer, negotiated) = try XCTUnwrap(SDPNegotiator.answer(to: offer, sessionID: 1, version: 1, address: "5.6.7.8",
                                                                      port: 6000, codecs: [.pcmu], localHold: false))
        XCTAssertEqual(negotiated.codec, .pcmu)
        XCTAssertEqual(answer.media.count, 2)
        XCTAssertEqual(answer.media[1].port, 0)

        let g729Only = text.replacingOccurrences(of: "18 0", with: "18")
        XCTAssertNil(SDPNegotiator.answer(to: SessionDescription(parsing: g729Only)!, sessionID: 1, version: 1,
                                          address: "5.6.7.8", port: 6000, codecs: [.pcmu], localHold: false))
    }
}

final class MediaTests: XCTestCase {
    func testG711RoundTrip() {
        for value in stride(from: -32000, through: 32000, by: 1234) {
            let s = Int16(value)
            let u = G711.uLawToLinear(G711.linearToULaw(s))
            let a = G711.aLawToLinear(G711.linearToALaw(s))
            let tolerance = max(64, abs(Int(s)) / 12)
            XCTAssertLessThanOrEqual(abs(Int(u) - Int(s)), tolerance, "μ-law \(s) -> \(u)")
            XCTAssertLessThanOrEqual(abs(Int(a) - Int(s)), tolerance, "A-law \(s) -> \(a)")
        }
        XCTAssertEqual(G711.linearToULaw(0), 0xFF)
        XCTAssertEqual(G711.linearToALaw(0), 0xD5)
    }

    func testRTPRoundTrip() throws {
        let packet = RTPPacket(marker: true, payloadType: 111, sequence: 65535, timestamp: 0xDEADBEEF,
                               ssrc: 0x01020304, payload: Data([1, 2, 3]))
        let bytes = packet.serialized()
        let parsed = try XCTUnwrap(bytes.withUnsafeBytes { RTPPacket.parse($0) })
        XCTAssertEqual(parsed.payloadType, 111)
        XCTAssertTrue(parsed.marker)
        XCTAssertEqual(parsed.sequence, 65535)
        XCTAssertEqual(parsed.timestamp, 0xDEADBEEF)
        XCTAssertEqual(parsed.ssrc, 0x01020304)
        XCTAssertEqual(parsed.payload, Data([1, 2, 3]))
    }

    func testJitterBufferReordersAndDetectsLossAcrossWrap() {
        let buffer = JitterBuffer()
        func packet(_ seq: UInt16) -> RTPPacket {
            RTPPacket(marker: false, payloadType: 0, sequence: seq, timestamp: 0, ssrc: 1, payload: Data([UInt8(seq & 0xFF)]))
        }
        for seq: UInt16 in [65534, 0, 65535, 2] { buffer.insert(packet(seq)) }
        var order: [String] = []
        while let out = buffer.pop() {
            switch out {
            case .packet(let p): order.append(String(p.sequence))
            case .lost: order.append("lost")
            }
        }
        XCTAssertEqual(order, ["65534", "65535", "0", "lost", "2"])
        XCTAssertEqual(buffer.lost, 1)
    }

    func testOpusAvailable() {
        XCTAssertTrue(CodecFactory.opusAvailable)
        let encoder = OpusEncoder()!
        let decoder = OpusDecoder()!
        let frame = (0..<engineFrameSize).map { Float(sin(Double($0) * 2 * .pi * 440 / 48000)) * 0.3 }
        var decoded = 0
        for _ in 0..<5 {
            for payload in encoder.encode(frame) { decoded += decoder.decode(payload).count }
        }
        XCTAssertGreaterThan(decoded, engineFrameSize * 3)
    }

    func testSTUNParsesXorMappedAddress() throws {
        // XOR-MAPPED-ADDRESS for 203.0.113.9:40000
        var message: [UInt8] = [0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42] + [UInt8](repeating: 7, count: 12)
        let port = UInt16(40000) ^ 0x2112
        let ip: [UInt8] = [203 ^ 0x21, 0 ^ 0x12, 113 ^ 0xA4, 9 ^ 0x42]
        message += [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, UInt8(port >> 8), UInt8(port & 0xFF)] + ip
        let address = try XCTUnwrap(STUN.parseMappedAddress(message))
        XCTAssertEqual(address.ip, "203.0.113.9")
        XCTAssertEqual(address.port, 40000)
    }
}
