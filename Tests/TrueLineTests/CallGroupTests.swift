import TrueLineKit
import XCTest
@testable import TrueLine

final class CallGroupTests: XCTestCase {
    private let account = UUID()
    private let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!

    private func call(_ user: String, minutesAgo: Double, _ outcome: CallRecord.Outcome = .missed, out: Bool = false,
                      account: UUID? = nil) -> CallRecord {
        CallRecord(id: UUID(), accountID: account ?? self.account, direction: out ? .outgoing : .incoming, remoteUser: user,
                   remoteURI: "", startedAt: noon - minutesAgo * 60, outcome: outcome)
    }

    func testGroupsRepeatedCalls() {
        let calls = [call("+14155550123", minutesAgo: 1), call("4155550123", minutesAgo: 3), call("+14155550123", minutesAgo: 6),
                     call("+16465550182", minutesAgo: 7), call("+14155550123", minutesAgo: 9)]
        let groups = CallGroup.groups(calls)
        XCTAssertEqual(groups.map(\.calls.count), [3, 1, 1], "only calls in a row")
        XCTAssertEqual(groups[0].latest.id, calls[0].id)
        XCTAssertEqual(groups.flatMap(\.callIDs), calls.map(\.id), "every call is in one group")
        XCTAssertEqual(groups[0].title("Dana"), "Dana (3)")
        XCTAssertEqual(groups[1].title("Marcus"), "Marcus")

        let another = CallGroup.groups([call("+14155550123", minutesAgo: 0)] + calls)
        XCTAssertEqual(another[0].id, groups[0].id, "the row stays the same when they call again")
        XCTAssertTrue(CallGroup.groups([]).isEmpty)
    }

    func testBlocksANumberHoweverItIsWritten() throws {
        var list = BlockList()
        for user in [" +1 (202) 555-0147", "2025550147", "Bob "] { list.block(user) }
        XCTAssertEqual(list.numbers, ["+12025550147", "Bob"])
        for user in ["2025550147", "+12025550147", "(202) 555-0147", "sip:+12025550147@example.com", "bob"] {
            XCTAssertTrue(list.blocks(user), user)
        }
        for user in ["2025550148", "5550147", "bobby", "", "anonymous"] { XCTAssertFalse(list.blocks(user), user) }
        XCTAssertEqual(try JSONDecoder().decode(BlockList.self, from: JSONEncoder().encode(list)), list)

        list.unblock("12025550147")
        XCTAssertFalse(list.blocks("+12025550147"))
        XCTAssertEqual(list.numbers, ["Bob"])
    }

    func testBlocksHiddenNumbersOnlyAllTogether() {
        var list = BlockList()
        for user in ["anonymous", "Restricted", "anonymous.invalid", "", " ", "Dana Reed"] {
            XCTAssertFalse(BlockList.canBlock(user), user)
            list.block(user)
        }
        XCTAssertTrue(list.numbers.isEmpty)
        XCTAssertFalse(list.blocks("anonymous"))
        list.blocksHiddenNumbers = true
        for user in ["anonymous", "Restricted", "anonymous.invalid"] { XCTAssertTrue(list.blocks(user), user) }
        XCTAssertFalse(list.blocks("+12025550147"))
        XCTAssertFalse(list.contains("anonymous"), "there is nothing on the list to unblock")
    }

    func testBlockedCallersAreNotMissed() {
        var blocked = call("a", minutesAgo: 1, .blocked), silenced = call("a", minutesAgo: 2, .blocked)
        blocked.detail = CallRecord.blockedCaller
        silenced.detail = CallRecord.doNotDisturb
        XCTAssertFalse(blocked.isMissed)
        XCTAssertTrue(silenced.isMissed)
        XCTAssertEqual(CallGroup.groups([blocked, silenced]).count, 2)
        XCTAssertEqual(CallGroup.groups([blocked, blocked]).count, 1)
    }

    func testKeepsDifferentCallsApart() {
        let first = call("a", minutesAgo: 1, .failed)
        for other in [call("a", minutesAgo: 2, .missed), call("a", minutesAgo: 2, .failed, out: true),
                      call("a", minutesAgo: 2, .failed, account: UUID()), call("a", minutesAgo: 24 * 60, .failed)] {
            XCTAssertEqual(CallGroup.groups([first, other]).count, 2)
        }
        XCTAssertEqual(CallGroup.groups([first, call("a", minutesAgo: 2, .failed)]).count, 1)
        XCTAssertEqual(CallGroup.groups([call("a", minutesAgo: 1, .answered), call("a", minutesAgo: 2, .answered)]).count, 2)
    }
}
