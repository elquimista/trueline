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

    func testBlindTransfer() throws {
        // Alice calls Bob, Bob transfers Alice to Carol.
        let carolLog = Recorder()
        server.passwords["carol"] = "c4rol"
        let carol = makeAgent("carol", "c4rol", recorder: carolLog)
        carol.start()
        defer {
            let done = expectation(description: "carol stopped")
            carol.stop { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        waitUntil { carolLog.registration == .registered }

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
