import TrueLineKit
import XCTest
@testable import TrueLine

final class MessageTests: XCTestCase {
    private func links(_ text: String) -> [String] { MessageText.links(in: text).map(\.url.absoluteString) }

    func testFindsLinksAndPhoneNumbers() {
        XCTAssertEqual(links("Parking: https://example.com/visit/parking."), ["https://example.com/visit/parking"])
        XCTAssertEqual(links("See www.example.com or mail me@example.com"), ["http://www.example.com", "mailto:me@example.com"])
        XCTAssertEqual(links("Call me at (415) 555-0199 👍 or +44 20 7946 0958"), ["tel:4155550199", "tel:+442079460958"])

        let text = "👋 (415) 555-0199"
        let runs = MessageText.attributed(text, phoneScheme: "app.trueline.mac").runs.compactMap { run in run.link.map { ($0.absoluteString, run.range) } }
        XCTAssertEqual(runs.map(\.0), ["app.trueline.mac:4155550199"])
        XCTAssertEqual(String(MessageText.attributed(text).characters), text)
    }

    func testLeavesOtherTextAlone() {
        for text in ["Your verification code is 482913.", "Code: 123-456", "See you at 10:30, 48 Harbor St", "*bold* [x](https://)", ""] {
            XCTAssertEqual(links(text), [], text)
        }
        // Clicking a text must never open files, settings or other apps.
        for text in ["file:///etc/passwd", "x-apple.systempreferences:com.apple.preference.security", "ssh://example.com", "javascript:alert(1)"] {
            XCTAssertEqual(links(text), [], text)
        }
    }

    func testFindsCodes() {
        let codes = [
            "Your verification code is 482913. It expires in 10 minutes.": "482913",
            "G-482913 is your Google verification code.": "482913",
            "123-456 is your passcode": "123456",
            "Your code: 1234": "1234",
            "Use 87654321 as your one-time password. Don't share it.": "87654321",
            "Acme: 551122 is your OTP for order 4821": "551122",
            "Your login code is 771204. Questions? Call (415) 555-0199": "771204",
            "Code 771204, valid until 12/22/2026 10:30": "771204",
        ]
        for (text, code) in codes { XCTAssertEqual(MessageText.code(in: text), code, text) }
        for text in ["See you at 1030", "Order 4821 has shipped", "My zip code is 94105", "Use discount code 2025 today", "Code word: banana",
                     "Your code was sent to (415) 555-0199", "Reset code: https://example.com/482913", "It has a barcode 12345678",
                     "The code costs $1500", "Your code has 12 digits", ""] {
            XCTAssertNil(MessageText.code(in: text), text)
        }
    }

    private let account = UUID()
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func message(_ peer: String, ago seconds: TimeInterval, out: Bool = false, name: String? = nil) -> ChatMessage {
        ChatMessage(id: UUID(), accountID: account, peer: peer, peerName: name, text: "Hi", date: now - seconds, isOutgoing: out,
                    status: out ? .sent : .received, isRead: true)
    }

    func testGroupsMessages() {
        let rows = ThreadRow.rows(for: [message("a", ago: 4000), message("a", ago: 3950), message("a", ago: 3940, out: true),
                                        message("a", ago: 3800, out: true), message("a", ago: 10, out: true), message("a", ago: 5, out: true)])
        XCTAssertEqual(rows.map(\.showsDate), [true, false, false, false, true, false])
        XCTAssertEqual(rows.map(\.joinsPrevious), [false, true, false, false, false, true])
        XCTAssertEqual(rows.map(\.joinsNext), [true, false, false, false, true, false])
        XCTAssertTrue(ThreadRow.rows(for: []).isEmpty)
    }

    func testDatesInAConversation() throws {
        let calendar = Calendar.current
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 12)))
        func text(_ year: Int, _ month: Int, _ day: Int) throws -> String {
            Format.dayAndTime(try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 9, minute: 41))), now: noon)
        }
        XCTAssertTrue(try text(2026, 12, 22).hasPrefix("Today "))
        XCTAssertTrue(try text(2026, 12, 21).hasPrefix("Yesterday "))
        let weekday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16))).formatted(.dateTime.weekday(.wide))
        XCTAssertTrue(try text(2026, 12, 16).hasPrefix(weekday))
        XCTAssertFalse(try text(2026, 12, 15).contains("2026"))
        XCTAssertTrue(try text(2025, 12, 22).contains("2025"))
    }

    func testSuggestsRecentPeople() {
        func conversation(_ peer: String, ago: TimeInterval, name: String? = nil) -> Conversation {
            let last = message(peer, ago: ago)
            return Conversation(id: last.conversationKey, accountID: account, peer: peer, peerName: name, lastMessage: last, unreadCount: 0, hasReceived: true)
        }
        func call(_ peer: String, ago: TimeInterval, name: String? = nil) -> CallRecord {
            CallRecord(id: UUID(), accountID: account, direction: .incoming, remoteUser: peer, remoteName: name, remoteURI: "", startedAt: now - ago, outcome: .answered)
        }
        func find(_ query: String, limit: Int = 4) -> [RecentPerson] {
            RecentPerson.matching(query, conversations: [conversation("+16465550182", ago: 100, name: "Marcus Bell"), conversation("72345", ago: 50)],
                                  history: [call("6465550182", ago: 20, name: "Marcus Bell"), call("+14155550134", ago: 200, name: "Maya Ortiz"),
                                            call("anonymous", ago: 5, name: "Mango")], limit: limit) { $1 ?? $0 }
        }
        XCTAssertEqual(find("ma").map(\.name), ["Marcus Bell", "Maya Ortiz"], "latest first, once each, nobody who hides their number")
        XCTAssertEqual(find("ma").map(\.wasCall), [true, true])
        XCTAssertEqual(find("ma", limit: 1).count, 1)
        XCTAssertEqual(find("(646) 555").map(\.peer), ["6465550182"])
        XCTAssertEqual(find("723").map(\.peer), ["72345"])
        XCTAssertEqual(find("  "), [])
        XCTAssertEqual(find("ma")[0].lastContact(now: now), "called today")

        let calledBack = RecentPerson.matching("maya", conversations: [], history: [call("4155550134", ago: 10), call("+14155550134", ago: 200, name: "Maya Ortiz")],
                                               limit: 4) { $1 ?? $0 }
        XCTAssertEqual(calledBack.map(\.name), ["Maya Ortiz"], "still known by name after calling them back")
        XCTAssertEqual(calledBack.map(\.peer), ["4155550134"])
    }

    func testSearchFindsEveryText() {
        var texts = [message("+14155550123", ago: 9000, name: "Dana Reed"), message("+14155550123", ago: 50, name: "Dana Reed"),
                     message("+16465550182", ago: 400, out: true), message("+16465550182", ago: 10)]
        for (i, text) in ["The STAIRS are being painted", "Thanks", "Meet me by the stairs", "See you, Dana"].enumerated() { texts[i].text = text }
        let conversations = [Conversation(id: texts[1].conversationKey, accountID: account, peer: "+14155550123", peerName: "Dana Reed",
                                          lastMessage: texts[1], unreadCount: 0, hasReceived: true)]
        func search(_ query: String, limit: Int = 200) -> MessageSearch {
            MessageSearch(query, conversations: conversations, messages: texts, limit: limit) { $0.peerName ?? $0.peer }
        }
        XCTAssertEqual(search("stairs").messages.map(\.id), [texts[2].id, texts[0].id], "older texts too, latest first")
        XCTAssertTrue(search("stairs").conversations.isEmpty)
        XCTAssertEqual(search("dana").conversations.count, 1)
        XCTAssertEqual(search("dana").messages.map(\.id), [texts[3].id])
        XCTAssertEqual(search("(415) 555").conversations.count, 1)
        XCTAssertTrue(search("elevator").isEmpty)
        let limited = search("stairs", limit: 1)
        XCTAssertEqual(limited.messages.map(\.id), [texts[2].id])
        XCTAssertEqual(limited.messageCount, 2)
    }

    func testSearchMatchesPeople() {
        func matches(_ query: String, _ number: String = "+14155550123", name: String = "Zoë Reed") -> Bool {
            MessageSearch.person(name, number: number, matches: query)
        }
        for query in ["zoe", "REED", "(415) 555", "415-555-0123", "+1 (415) 555-0123", "5550123"] { XCTAssertTrue(matches(query), query) }
        XCTAssertTrue(matches("rec", "reception"))
        XCTAssertTrue(matches("2", "+14155550199", name: "Line 2"))
        for query in ["dana", "646", "apt 415"] { XCTAssertFalse(matches(query), query) }
    }

    func testMarksWhatWasSearchedFor() {
        func found(_ query: String, _ text: String) -> [String] { MessageSearch.ranges(of: query, in: text).map { String(text[$0]) } }
        XCTAssertEqual(found("on", "On the phone, not online"), ["On", "on", "on"])
        XCTAssertEqual(found("cafe", "Café 🙂 or CAFE"), ["Café", "CAFE"])
        XCTAssertEqual(found("I'll", "🙂 I’ll go, then I'll call"), ["I’ll", "I'll"])
        XCTAssertEqual(found("“hi”", "She said \"Hi\""), ["\"Hi\""])
        XCTAssertEqual(found("bye", "Hi"), [])

        XCTAssertEqual(MessageSearch.snippet("Take the\nstairs", around: "stairs"), "Take the stairs")
        let long = "The elevator in the main building is out until Friday, so please take the stairs on the left."
        let snippet = MessageSearch.snippet(long, around: "stairs")
        XCTAssertTrue(snippet.hasPrefix("…"), snippet)
        XCTAssertTrue(snippet.hasSuffix("take the stairs on the left."), snippet)
        XCTAssertLessThan(snippet.count, 60)
        XCTAssertTrue(MessageSearch.snippet(String(repeating: "a", count: 90) + "b", around: "b").hasSuffix("ab"))
    }

    func testSearchIsQuickWithManyTexts() {
        let texts = (0..<10_000).map { i in
            var text = message("+1415555\(1000 + i % 60)", ago: Double(i) * 60)
            text.text = "Text number \(i), about the meeting on Thursday and what to bring"
            return text
        }
        for query in ["e", "number 77", "it’s", "nothing like it"] {
            let start = ContinuousClock.now
            _ = MessageSearch(query, conversations: [], messages: texts) { $0.peer }
            let time = ContinuousClock.now - start
            print("SEARCH '\(query)': \(time)")
            XCTAssertLessThan(time, .seconds(1), query)
        }
    }

    func testReturnCallsThePersonTyped() {
        let people = [("Rita Reception", "+14155550134"), ("Reception", "reception"), ("Maya Ortiz", "+15105550134")].map { name, number in
            Suggestion(id: number, name: name, avatarName: name, detail: "", number: number)
        }
        func call(_ text: String) -> String? { Suggestion.toCall(text, from: people)?.number }
        XCTAssertEqual(call("rec"), "+14155550134", "the first one")
        XCTAssertEqual(call("Reception"), "reception", "a phone with exactly that name")
        for text in ["510555", "+1 (510) 555-0134", "*97", "rita@example.com", "sip:rita"] { XCTAssertNil(call(text), "\(text) is dialed as typed") }
        XCTAssertNil(Suggestion.toCall("zoe", from: []))
    }

    func testDraftsStayWithTheirConversation() throws {
        var drafts = Drafts()
        drafts["a"] = "half-written"
        drafts["b"] = "other"
        XCTAssertEqual(drafts["a"], "half-written")
        XCTAssertEqual(drafts["c"], "")
        drafts["b"] = ""
        var expected = Drafts()
        expected["a"] = "half-written"
        XCTAssertEqual(drafts, expected)
        XCTAssertEqual(try JSONDecoder().decode(Drafts.self, from: JSONEncoder().encode(drafts)), drafts)
    }

    func testNewMessageNeverReachesSomeoneElse() {
        let key = { (peer: String) in "key-" + peer }
        var drafts = Drafts()
        drafts.startNewMessage(to: "ann", key: key)
        drafts[Drafts.newMessage] = "for Ann"

        drafts.startNewMessage(to: "", key: key)
        XCTAssertEqual(drafts.recipient, "ann", "⇧⌘N continues the unfinished message")
        XCTAssertEqual(drafts[Drafts.newMessage], "for Ann")

        drafts.startNewMessage(to: "ben", key: key)
        XCTAssertEqual(drafts.recipient, "ben")
        XCTAssertEqual(drafts[Drafts.newMessage], "")

        drafts.startNewMessage(to: "ann", key: key)
        XCTAssertEqual(drafts[Drafts.newMessage], "for Ann")
        XCTAssertEqual(drafts[key("ann")], "")

        drafts.clearNewMessage()
        drafts[Drafts.newMessage] = "no one yet"
        drafts.startNewMessage(to: "ben", key: key)
        XCTAssertEqual(drafts[Drafts.newMessage], "no one yet")

        drafts.clearNewMessage()
        drafts.recipient = "ann"
        drafts.startNewMessage(to: "", key: key)
        XCTAssertEqual(drafts.recipient, "", "nothing was written, so start over")
    }
}
