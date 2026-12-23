@testable import TrueLineKit
import XCTest

/// End-to-end tests: two TrueLine agents talking through a local registrar/proxy over real UDP sockets.
final class CallFlowTests: XCTestCase {
    final class Recorder {
        var registration: RegistrationState = .unregistered
        var calls: [UUID: CallInfo] = [:]
        var incoming: [CallInfo] = []
        var messages: [IncomingMessage] = []
        var statuses: [UUID: MessageDeliveryStatus] = [:]

        func handle(_ event: AgentEvent) {
            switch event {
            case .registration(let state): registration = state
            case .incomingCall(let info):
                incoming.append(info)
                calls[info.id] = info
            case .callUpdated(let info): calls[info.id] = info
            case .message(let message): messages.append(message)
            case .messageStatus(let id, let status): statuses[id] = status
            case .voicemail: break
            }
        }
    }

    private var server: TestSIPServer!
    private var engine: PhoneEngine!
    private var alice: SIPAgent!
    private var bob: SIPAgent!
    private let aliceLog = Recorder()
    private let bobLog = Recorder()

    override func setUpWithError() throws {
        server = try TestSIPServer(passwords: ["alice": "wonderland", "bob": "builder"])
        engine = PhoneEngine(headless: true)
        alice = makeAgent("alice", "wonderland", recorder: aliceLog)
        bob = makeAgent("bob", "builder", recorder: bobLog)
        alice.start()
        bob.start()
        waitUntil { self.aliceLog.registration == .registered && self.bobLog.registration == .registered }
    }

    override func tearDown() {
        let done = expectation(description: "stopped")
        let agents = [alice, bob].compactMap { $0 }
        done.expectedFulfillmentCount = agents.count
        for agent in agents { agent.stop { done.fulfill() } }
        wait(for: [done], timeout: 5)
        server.stop()
    }

    private func makeAgent(_ user: String, _ password: String, recorder: Recorder,
                           encryption: MediaEncryption? = nil) -> SIPAgent {
        var account = AccountConfiguration()
        account.chosenEncryption = encryption
        account.username = user
        account.displayName = user.capitalized
        account.domain = "127.0.0.1:\(server.port)"
        account.transport = .udp
        // The pool keeps the main thread from holding on to agents a test expects to be freed.
        return autoreleasepool { engine.makeAgent(account: account, password: password) { recorder.handle($0) } }
    }

    private func waitUntil(timeout: TimeInterval = 6, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    func testRegistrationUsesDigestAuth() {
        XCTAssertGreaterThanOrEqual(server.requests("REGISTER"), 4) // challenge + authorised, per agent
    }

    /// Quitting drops the last reference to the agent right after `stop`; the sign-out still has to finish.
    func testStopSignsOutQuicklyAfterTheAgentIsReleased() {
        XCTAssertTrue(server.isRegistered("alice"))
        let done = expectation(description: "stopped")
        let started = Date()
        weak var released: SIPAgent?
        released = alice
        autoreleasepool {
            alice.stop { done.fulfill() }
            alice = nil
        }
        wait(for: [done], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertFalse(server.isRegistered("alice"))
        waitUntil(timeout: 3) { released == nil }
    }

    func testStopGivesUpSoonWhenTheServerIsGone() {
        server.stop()
        let done = expectation(description: "stopped")
        let started = Date()
        alice.stop { done.fulfill() }
        alice = nil
        wait(for: [done], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.3)
    }

    func testCallAnswerHoldDTMFAndHangup() throws {
        let callID = alice.call("bob")
        waitUntil { self.bobLog.incoming.count == 1 }
        let incoming = try XCTUnwrap(bobLog.incoming.first)
        XCTAssertEqual(incoming.remoteUser, "alice")
        XCTAssertEqual(incoming.remoteName, "Alice")
        waitUntil { self.aliceLog.calls[callID]?.phase == .ringing }

        bob.answer(incoming.id)
        waitUntil { self.aliceLog.calls[callID]?.phase == .active && self.bobLog.calls[incoming.id]?.phase == .active }
        XCTAssertEqual(aliceLog.calls[callID]?.codec, .opus)
        XCTAssertNotNil(aliceLog.calls[callID]?.connectedAt)

        // Media flows both ways (headless engine sends encoded silence every 20 ms).
        waitUntil { (self.alice.quality(for: callID)?.packetsReceived ?? 0) > 25
            && (self.bob.quality(for: incoming.id)?.packetsReceived ?? 0) > 25 }

        alice.setHold(callID, true)
        waitUntil { self.bobLog.calls[incoming.id]?.isRemoteOnHold == true && self.aliceLog.calls[callID]?.isOnHold == true }
        alice.setHold(callID, false)
        waitUntil { self.bobLog.calls[incoming.id]?.isRemoteOnHold == false && self.aliceLog.calls[callID]?.isOnHold == false }

        alice.sendDTMF(callID, "5")
        alice.setMuted(callID, true)
        waitUntil { self.aliceLog.calls[callID]?.isMuted == true }

        alice.hangup(callID)
        waitUntil { self.bobLog.calls[incoming.id]?.phase == .ended(.remoteHangup) }
        XCTAssertEqual(aliceLog.calls[callID]?.phase, .ended(.localHangup))
    }

    func testCallerCancelsWhileRinging() throws {
        let callID = alice.call("bob")
        waitUntil { self.bobLog.incoming.count == 1 && self.aliceLog.calls[callID]?.phase == .ringing }
        alice.hangup(callID)
        let incoming = try XCTUnwrap(bobLog.incoming.first)
        waitUntil { self.bobLog.calls[incoming.id]?.phase == .ended(.missed) }
        XCTAssertEqual(aliceLog.calls[callID]?.phase, .ended(.cancelled))
    }

    func testCalleeDeclines() throws {
        let callID = alice.call("bob")
        waitUntil { self.bobLog.incoming.count == 1 }
        bob.decline(try XCTUnwrap(bobLog.incoming.first).id)
        waitUntil { self.aliceLog.calls[callID]?.phase == .ended(.busy) }
    }

    func testUnknownNumber() {
        let callID = alice.call("nobody")
        waitUntil { self.aliceLog.calls[callID]?.phase == .ended(.notFound) }
    }

    func testTextMessagesBothWays() throws {
        let id = alice.sendMessage(to: "bob", text: "Hello from TrueLine 👋")
        waitUntil { self.aliceLog.statuses[id] == .sent && self.bobLog.messages.count == 1 }
        let message = try XCTUnwrap(bobLog.messages.first)
        XCTAssertEqual(message.text, "Hello from TrueLine 👋")
        XCTAssertEqual(message.fromUser, "alice")

        let reply = bob.sendMessage(to: "alice", text: "Hi!")
        waitUntil { self.bobLog.statuses[reply] == .sent && self.aliceLog.messages.first?.text == "Hi!" }

        let failed = alice.sendMessage(to: "ghost", text: "anyone?")
        waitUntil {
            if case .failed = self.aliceLog.statuses[failed] { return true }
            return false
        }
    }

    func testTextWithPicture() throws {
        server.challengeMessages = false
        let phone = try UDPSocket()
        defer { phone.close() }
        let address = try XCTUnwrap(SocketAddress(ip: "127.0.0.1", port: UInt16(server.port)))
        func send(_ id: String, _ type: String, _ body: String, date: String? = nil) {
            var message = SIPMessage(method: "MESSAGE", uri: "sip:bob@127.0.0.1")
            message.add("Via", "SIP/2.0/UDP 127.0.0.1:\(phone.localPort);branch=z9hG4bK\(id)")
            message.add("From", "<sip:maya@127.0.0.1>;tag=\(id)")
            message.add("To", "<sip:bob@127.0.0.1>")
            message.add("Call-ID", id)
            message.add("CSeq", "1 MESSAGE")
            message.add("Content-Type", type)
            if let date { message.add("Date", date) }
            message.body = Data(body.utf8)
            phone.send(message.serialized(), to: address)
        }
        func answer(_ id: String) -> Int? { server.messages.last { !$0.isRequest && $0.callID == id }?.statusCode }

        send("both", "multipart/mixed;boundary=B", "--B\r\nContent-Type: text/plain\r\n\r\nLook at this\r\n--B\r\nContent-Type: image/jpeg\r\n\r\nxxxx\r\n--B--")
        waitUntil { answer("both") == 200 && self.bobLog.messages.count == 1 }
        XCTAssertEqual(bobLog.messages.first?.text, "Look at this")
        XCTAssertEqual(bobLog.messages.first?.attachments, [.picture])
        XCTAssertEqual(try XCTUnwrap(bobLog.messages.first).date.timeIntervalSinceNow, 0, accuracy: 10)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        send("late", "text/plain", "Running late", date: formatter.string(from: Date() - 5 * 3600))
        waitUntil { self.bobLog.messages.count == 2 }
        XCTAssertEqual(try XCTUnwrap(bobLog.messages.last).date.timeIntervalSinceNow, -5 * 3600, accuracy: 10, "when it was sent")

        send("strange", "application/pidf+xml", "<presence/>")
        waitUntil { answer("strange") == 415 }
        send("typing", "application/im-iscomposing+xml", "<isComposing/>")
        waitUntil { answer("typing") == 200 }
        XCTAssertEqual(bobLog.messages.count, 2)
    }

    /// A third person, who signs out again after the test.
    private func addCarol(encryption: MediaEncryption? = nil) -> (SIPAgent, Recorder) {
        let log = Recorder()
        server.passwords["carol"] = "c4rol"
        let carol = makeAgent("carol", "c4rol", recorder: log, encryption: encryption)
        addTeardownBlock { [self] in
            let done = expectation(description: "carol stopped")
            carol.stop { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        carol.start()
        waitUntil { log.registration == .registered }
        return (carol, log)
    }

    func testTextsWrittenOfflineAreSentOnceOnline() throws {
        alice.networkLost()
        waitUntil { self.aliceLog.registration == .failed("No network connection") }
        let texts = (1...3).map { "Message \($0)" }
        let ids = texts.map { alice.sendMessage(to: "bob", text: $0) }
        waitUntil { ids.allSatisfy { self.aliceLog.statuses[$0] == .waiting } }
        XCTAssertEqual(server.requests("MESSAGE"), 0)

        XCTAssertEqual(alice.withdrawMessages([ids[1], UUID()]), [ids[1]])
        alice.networkChanged()
        waitUntil { [ids[0], ids[2]].allSatisfy { self.aliceLog.statuses[$0] == .sent } && self.bobLog.messages.count >= 2 }
        XCTAssertEqual(bobLog.messages.map(\.text), [texts[0], texts[2]])
        XCTAssertEqual(aliceLog.statuses[ids[1]], .waiting, "withdrawn, so it never went anywhere")
        XCTAssertEqual(alice.withdrawMessages(Set(ids)), [], "too late once sent")
    }

    /// A text can be written before the account has signed in for the first time.
    func testTextsWaitForTheFirstSignIn() throws {
        let log = Recorder()
        server.passwords["carol"] = "singer"
        let carol = makeAgent("carol", "singer", recorder: log)
        defer { carol.stop() }
        carol.start()
        let id = carol.sendMessage(to: "bob", text: "Hello")
        waitUntil { log.statuses[id] == .sent && self.bobLog.messages.count == 1 }
    }

    func testBlindTransfer() throws {
        // Alice calls Bob, Bob transfers Alice to Carol.
        let (carol, carolLog) = addCarol()

        let callID = alice.call("bob")
        waitUntil { self.bobLog.incoming.count == 1 }
        let bobCall = try XCTUnwrap(bobLog.incoming.first).id
        bob.answer(bobCall)
        waitUntil { self.aliceLog.calls[callID]?.phase == .active }

        bob.transfer(bobCall, to: "carol")
        waitUntil { carolLog.incoming.count == 1 }
        carol.answer(try XCTUnwrap(carolLog.incoming.first).id)
        waitUntil { self.bobLog.calls[bobCall]?.phase == .ended(.transferred) }
        let transferred = aliceLog.calls.values.first { $0.transferredFrom == callID }
        XCTAssertEqual(transferred?.phase, .active)
    }

    // MARK: Attended transfer

    private struct Consultation {
        var carol: SIPAgent
        var carolLog: Recorder
        /// Alice's call to Bob, as each of them sees it.
        var alice: UUID, bobAlice: UUID
        /// Bob's call to Carol, as each of them sees it.
        var bobCarol: UUID, carol1: UUID
    }

    /// Alice calls Bob, who puts her on hold and talks to Carol.
    private func consult(carolEncryption: MediaEncryption? = nil) throws -> Consultation {
        let (carol, carolLog) = addCarol(encryption: carolEncryption)
        let first = try connect()
        bob.setHold(first.bob, true)
        waitUntil { self.aliceLog.calls[first.alice]?.isRemoteOnHold == true }
        let second = bob.call("carol")
        waitUntil { carolLog.incoming.count == 1 }
        let carolCall = try XCTUnwrap(carolLog.incoming.first).id
        carol.answer(carolCall)
        waitUntil { self.bobLog.calls[second]?.phase == .active && carolLog.calls[carolCall]?.phase == .active }
        return Consultation(carol: carol, carolLog: carolLog, alice: first.alice, bobAlice: first.bob, bobCarol: second, carol1: carolCall)
    }

    /// Checks that Bob is out and Alice and Carol can hear each other, and returns their new calls.
    @discardableResult
    private func checkConnected(_ c: Consultation, file: StaticString = #filePath, line: UInt = #line) throws -> (alice: CallInfo, carol: CallInfo) {
        waitUntil(file: file, line: line) {
            self.bobLog.calls[c.bobAlice]?.phase.isEnded == true && self.bobLog.calls[c.bobCarol]?.phase.isEnded == true
                && self.aliceLog.calls[c.alice]?.phase.isEnded == true && c.carolLog.calls[c.carol1]?.phase.isEnded == true
        }
        let newAlice = try XCTUnwrap(aliceLog.calls.values.first { $0.transferredFrom == c.alice }, file: file, line: line)
        let newCarol = try XCTUnwrap(c.carolLog.calls.values.first { $0.transferredFrom == c.carol1 }, file: file, line: line)
        XCTAssertEqual(newAlice.phase, .active, file: file, line: line)
        XCTAssertEqual(newCarol.phase, .active, file: file, line: line)
        XCTAssertEqual(aliceLog.incoming.count + c.carolLog.incoming.count, 1, "nobody's phone rings again", file: file, line: line)
        return (newAlice, newCarol)
    }

    private func waitForAudio(alice aliceCall: UUID, carol: SIPAgent, _ carolCall: UUID, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil(file: file, line: line) {
            (self.alice.quality(for: aliceCall)?.packetsReceived ?? 0) > 25 && (carol.quality(for: carolCall)?.packetsReceived ?? 0) > 25
        }
    }

    func testAttendedTransfer() throws {
        let c = try consult()
        bob.transfer(c.bobAlice, toCall: c.bobCarol)
        let new = try checkConnected(c)
        XCTAssertEqual(new.alice.remoteUser, "carol")
        XCTAssertEqual(new.carol.remoteUser, "alice")
        XCTAssertEqual(bobLog.calls[c.bobAlice]?.phase, .ended(.transferred))
        XCTAssertEqual(c.carolLog.calls[c.carol1]?.phase, .ended(.transferred))
        waitForAudio(alice: new.alice.id, carol: c.carol, new.carol.id)
        XCTAssertTrue(server.messages.contains { $0.isRequest && $0.method == "INVITE" && $0.header("Supported") == "replaces" })
    }

    /// The other way around: the person Bob called is the one asked to call the first caller.
    func testAttendedTransferFromTheSecondCall() throws {
        let c = try consult()
        bob.transfer(c.bobCarol, toCall: c.bobAlice)
        waitUntil { self.bobLog.calls[c.bobAlice]?.phase.isEnded == true && self.bobLog.calls[c.bobCarol]?.phase.isEnded == true }
        let new = try checkConnected(c)
        XCTAssertEqual(new.alice.direction, .incoming)
        waitForAudio(alice: new.alice.id, carol: c.carol, new.carol.id)
    }

    func testAttendedTransferKeepsMuteAndHold() throws {
        let c = try consult()
        c.carol.setMuted(c.carol1, true)
        c.carol.setHold(c.carol1, true)
        waitUntil { self.bobLog.calls[c.bobCarol]?.isRemoteOnHold == true }
        bob.transfer(c.bobAlice, toCall: c.bobCarol)
        let new = try checkConnected(c)
        XCTAssertTrue(new.carol.isMuted)
        XCTAssertTrue(new.carol.isOnHold)
        XCTAssertTrue(new.alice.isRemoteOnHold)
        c.carol.setHold(new.carol.id, false)
        waitUntil { self.aliceLog.calls[new.alice.id]?.isRemoteOnHold == false }
        XCTAssertEqual(c.carolLog.calls[new.carol.id]?.isMuted, true)
    }

    func testAttendedTransferStaysEncrypted() throws {
        use(alice: .required, bob: .required)
        let c = try consult(carolEncryption: .required)
        bob.transfer(c.bobAlice, toCall: c.bobCarol)
        let new = try checkConnected(c)
        XCTAssertTrue(new.alice.isEncrypted && new.carol.isEncrypted)
        waitForAudio(alice: new.alice.id, carol: c.carol, new.carol.id)
        XCTAssertTrue(server.sessionDescriptions.allSatisfy { !$0.contains("RTP/AVP") })
        // Alice and Bob, Bob and Carol, Alice and Carol: no key is used in more than one call.
        var callsByKey: [Data: Set<String>] = [:]
        for message in server.messages where message.hasSDP {
            let key = try XCTUnwrap(SessionDescription(parsing: message.bodyText)?.media.first?.crypto.first?.key.key)
            callsByKey[key, default: []].insert(try XCTUnwrap(message.callID))
        }
        XCTAssertEqual(Set(callsByKey.values.flatMap { $0 }).count, 3)
        XCTAssertTrue(callsByKey.values.allSatisfy { $0.count == 1 })
    }

    /// Carol insists on encryption, which Alice doesn't have, so they can't be connected.
    func testFailedAttendedTransferKeepsBothCalls() throws {
        use(alice: .off, bob: .whenAvailable)
        let c = try consult(carolEncryption: .required)
        bob.transfer(c.bobAlice, toCall: c.bobCarol)
        waitUntil { self.bobLog.calls[c.bobAlice]?.transfer == .failed("Not Acceptable Here (488)") }
        XCTAssertEqual(bobLog.calls[c.bobCarol]?.transfer, .failed("Not Acceptable Here (488)"))
        XCTAssertEqual(bobLog.calls[c.bobAlice]?.phase, .active)
        XCTAssertEqual(bobLog.calls[c.bobCarol]?.phase, .active)
        XCTAssertEqual(c.carolLog.calls.count, 1, "Carol doesn't see a missed call")

        // Bob can go back to Alice, who was put on hold to follow the transfer.
        bob.setHold(c.bobCarol, true)
        bob.setHold(c.bobAlice, false)
        waitUntil {
            self.aliceLog.calls[c.alice].map { !$0.isOnHold && !$0.isRemoteOnHold } == true
                && self.bobLog.calls[c.bobAlice].map { !$0.isOnHold && !$0.isRemoteOnHold } == true
        }
        waitForAudio(c.alice, c.bobAlice)
        XCTAssertEqual(c.carolLog.calls[c.carol1]?.phase, .active)
    }

    /// Only someone who knows the details of a live call can take it over.
    func testRefusesToReplaceOtherCalls() throws {
        let call = try connect()
        let answer = try XCTUnwrap(server.messages.last { !$0.isRequest && $0.statusCode == 200 && $0.cseq?.method == "INVITE" })
        let (id, bobTag, aliceTag) = (try XCTUnwrap(answer.callID), try XCTUnwrap(answer.to?.tag), try XCTUnwrap(answer.from?.tag))
        let bobAddress = try XCTUnwrap(server.address(of: "bob"))

        let stranger = try UDPSocket(port: 0)
        defer { stranger.close() }
        let lock = NSLock()
        var replies: [String: Int] = [:]
        stranger.startReceiving(on: DispatchQueue(label: "stranger")) { bytes, _ in
            guard let reply = SIPMessage.parse(Data(bytes)), !reply.isRequest, reply.statusCode > 100, let id = reply.callID else { return }
            lock.withLock { replies[id] = reply.statusCode }
        }
        func reply(to replaces: String...) -> Int? {
            let here = "127.0.0.1:\(stranger.localPort)", newID = Random.callID()
            var invite = SIPMessage(method: "INVITE", uri: "sip:bob@\(bobAddress)")
            invite.add("Via", "SIP/2.0/UDP \(here);branch=\(Random.branch())")
            invite.add("From", "<sip:mallory@\(here)>;tag=m")
            invite.add("To", "<sip:bob@127.0.0.1>")
            invite.add("Call-ID", newID)
            invite.add("CSeq", "1 INVITE")
            invite.add("Contact", "<sip:mallory@\(here)>")
            for value in replaces { invite.add("Replaces", value) }
            stranger.send(invite.serialized(), to: bobAddress)
            waitUntil { lock.withLock { replies[newID] } != nil }
            return lock.withLock { replies[newID] }
        }
        XCTAssertEqual(reply(to: "someone-else;to-tag=\(bobTag);from-tag=\(aliceTag)"), 481)
        XCTAssertEqual(reply(to: "\(id);to-tag=\(bobTag);from-tag=guess"), 481)
        XCTAssertEqual(reply(to: "\(id);to-tag=\(aliceTag);from-tag=\(bobTag)"), 481, "the tags are the wrong way around")
        XCTAssertEqual(reply(to: "\(id);to-tag=\(bobTag);from-tag=\(aliceTag);early-only"), 486)
        XCTAssertEqual(reply(to: "\(id)"), 400)
        XCTAssertEqual(reply(to: "\(id);to-tag=\(bobTag);from-tag=\(aliceTag)", "\(id);to-tag=\(bobTag);from-tag=\(aliceTag)"), 400)
        XCTAssertEqual(bobLog.calls[call.bob]?.phase, .active)
        waitForAudio(call.alice, call.bob)

        alice.hangup(call.alice)
        waitUntil { self.bobLog.calls[call.bob]?.phase.isEnded == true }
        XCTAssertEqual(reply(to: "\(id);to-tag=\(bobTag);from-tag=\(aliceTag)"), 603)
        XCTAssertEqual(bobLog.incoming.count, 1)
        XCTAssertEqual(bobLog.calls.count, 1)
    }

    // MARK: Encrypted audio

    /// Signs both people in again with these settings.
    private func use(alice aliceEncryption: MediaEncryption, bob bobEncryption: MediaEncryption) {
        let done = expectation(description: "signed out")
        done.expectedFulfillmentCount = 2
        for agent in [alice!, bob!] { agent.stop { done.fulfill() } }
        wait(for: [done], timeout: 5)
        alice = makeAgent("alice", "wonderland", recorder: aliceLog, encryption: aliceEncryption)
        bob = makeAgent("bob", "builder", recorder: bobLog, encryption: bobEncryption)
        (aliceLog.registration, bobLog.registration) = (.unregistered, .unregistered)
        alice.start()
        bob.start()
        waitUntil { self.aliceLog.registration == .registered && self.bobLog.registration == .registered }
    }

    /// Alice calls Bob, who answers; returns once each has heard the other.
    private func connect(file: StaticString = #filePath, line: UInt = #line) throws -> (alice: UUID, bob: UUID) {
        let callID = alice.call("bob")
        waitUntil(file: file, line: line) { self.bobLog.incoming.count == 1 }
        let incoming = try XCTUnwrap(bobLog.incoming.first, file: file, line: line).id
        bob.answer(incoming)
        waitUntil(file: file, line: line) {
            self.aliceLog.calls[callID]?.phase == .active && self.bobLog.calls[incoming]?.phase == .active
        }
        waitForAudio(callID, incoming, file: file, line: line)
        return (callID, incoming)
    }

    private func waitForAudio(_ aliceCall: UUID, _ bobCall: UUID, file: StaticString = #filePath, line: UInt = #line) {
        let before = (alice.quality(for: aliceCall)?.packetsReceived ?? 0, bob.quality(for: bobCall)?.packetsReceived ?? 0)
        waitUntil(file: file, line: line) {
            (self.alice.quality(for: aliceCall)?.packetsReceived ?? 0) > before.0 + 25
                && (self.bob.quality(for: bobCall)?.packetsReceived ?? 0) > before.1 + 25
        }
    }

    func testEncryptedCallStaysEncryptedThroughHold() throws {
        use(alice: .required, bob: .required)
        SIPTrace.shared.clear()
        let call = try connect()
        XCTAssertEqual(aliceLog.calls[call.alice]?.isEncrypted, true)
        XCTAssertEqual(bobLog.calls[call.bob]?.isEncrypted, true)
        XCTAssertEqual(aliceLog.calls[call.alice]?.isPrivate, false, "the keys went over UDP in the clear")

        alice.setHold(call.alice, true)
        waitUntil { self.bobLog.calls[call.bob]?.isRemoteOnHold == true }
        alice.setHold(call.alice, false)
        waitUntil { self.bobLog.calls[call.bob]?.isRemoteOnHold == false }
        bob.setHold(call.bob, true)
        waitUntil { self.aliceLog.calls[call.alice]?.isRemoteOnHold == true }
        bob.setHold(call.bob, false)
        waitUntil { self.aliceLog.calls[call.alice]?.isRemoteOnHold == false }
        waitForAudio(call.alice, call.bob)
        XCTAssertEqual(aliceLog.calls[call.alice]?.isEncrypted, true)
        XCTAssertEqual(bobLog.calls[call.bob]?.isEncrypted, true)

        XCTAssertTrue(server.sessionDescriptions.allSatisfy { $0.contains("RTP/SAVP") && !$0.contains("RTP/AVP") })
        let keys = Set(server.sessionDescriptions.compactMap { SessionDescription(parsing: $0)?.media.first?.crypto.first?.key.key })
        let log = SIPTrace.shared.snapshot().map(\.text).joined()
        XCTAssertTrue(log.contains("inline:(hidden)"))
        for description in server.sessionDescriptions {
            let secret = try XCTUnwrap(description.firstMatch(of: #/inline:(\S+)/#)).output.1
            XCTAssertFalse(log.contains(secret))
        }
        XCTAssertGreaterThanOrEqual(keys.count, 2, "each side has its own key")
    }

    func testEncryptionWhenAvailable() throws {
        use(alice: .whenAvailable, bob: .whenAvailable)
        let call = try connect()
        XCTAssertEqual(aliceLog.calls[call.alice]?.isEncrypted, true)
        XCTAssertEqual(bobLog.calls[call.bob]?.isEncrypted, true)
    }

    func testFallsBackToPlainAudio() throws {
        use(alice: .whenAvailable, bob: .off)
        let call = try connect()
        XCTAssertEqual(aliceLog.calls[call.alice]?.isEncrypted, false)
        XCTAssertEqual(bobLog.calls[call.bob]?.isEncrypted, false)
        alice.setHold(call.alice, true)
        waitUntil { self.bobLog.calls[call.bob]?.isRemoteOnHold == true }
        alice.setHold(call.alice, false)
        waitUntil { self.bobLog.calls[call.bob]?.isRemoteOnHold == false }
        waitForAudio(call.alice, call.bob)
    }

    func testRequiredEncryptionRefusesToCallWithoutIt() {
        use(alice: .required, bob: .off)
        let callID = alice.call("bob")
        waitUntil { self.aliceLog.calls[callID]?.phase == .ended(.notEncrypted) }
        XCTAssertTrue(bobLog.incoming.isEmpty)
        XCTAssertTrue(server.sessionDescriptions.allSatisfy { !$0.contains("RTP/AVP") })
    }

    func testRequiredEncryptionRefusesPlainCallers() {
        use(alice: .off, bob: .required)
        let callID = alice.call("bob")
        waitUntil { self.aliceLog.calls[callID]?.phase == .ended(.incompatibleMedia) }
        waitUntil { self.bobLog.calls.values.first?.phase == .ended(.notEncrypted) }
        XCTAssertEqual(bobLog.calls.values.first?.remoteUser, "alice")
        XCTAssertTrue(bobLog.incoming.isEmpty, "it must not ring")
    }

    func testKeysAreNotSentWithoutTLSUnlessAskedFor() throws {
        _ = try connect()
        XCTAssertFalse(server.sessionDescriptions.isEmpty)
        XCTAssertTrue(server.sessionDescriptions.allSatisfy { !$0.contains("crypto") && !$0.contains("RTP/SAVP") })
    }
}
