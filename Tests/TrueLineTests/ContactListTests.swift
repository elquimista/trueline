import TrueLineKit
import XCTest
@testable import TrueLine

final class ContactListTests: XCTestCase {
    private let work = UUID(), home = UUID(), old = UUID()

    private func person(_ name: String, _ numbers: String..., in account: UUID? = nil) -> PhoneContact {
        PhoneContact(id: name + (account?.uuidString ?? ""), name: name, organization: "",
                     numbers: numbers.map { .init(label: "work", value: $0) }, accountID: account)
    }

    /// Dana is in both, under another name at work.
    private func lists(work workSource: ContactSource, home homeSource: ContactSource = .mac) -> ContactLists {
        var lists = ContactLists(own: [person("Reception", "101", in: work), person("Dana (Sales)", "+14155550123", "102", in: work),
                                       person("Garage", "101", in: home)])
        lists.mac = ContactIndex([person("Dana Reed", "(415) 555-0123"), person("Mom", "+16465550182")])
        lists.accounts = [(work, workSource), (home, homeSource)]
        return lists
    }

    func testEachAccountGoesByItsOwnChoice() {
        func names(_ lists: ContactLists, _ account: UUID?) -> [String?] {
            ["4155550123", "646-555-0182", "101"].map { lists.find($0, account: account)?.contact.name }
        }
        XCTAssertEqual(names(lists(work: .mac), work), ["Dana Reed", "Mom", nil])
        XCTAssertEqual(names(lists(work: .own), work), ["Dana (Sales)", nil, "Reception"])
        XCTAssertEqual(names(lists(work: .both), work), ["Dana (Sales)", "Mom", "Reception"])
        XCTAssertEqual(names(lists(work: .both), home), ["Dana Reed", "Mom", nil], "another account's list is not for this one")
        XCTAssertEqual(names(lists(work: .own, home: .own), home), [nil, nil, "Garage"])
        XCTAssertEqual(names(lists(work: .own), old), ["Dana Reed", "Mom", nil], "calls of an account that's gone")
        XCTAssertEqual(names(lists(work: .own, home: .own), nil), ["Dana (Sales)", nil, "Reception"], "nobody uses the Mac's contacts")
        XCTAssertEqual(lists(work: .both).find("102", account: work)?.number.label, "work")
        XCTAssertNil(lists(work: .both).find("", account: work))
    }

    func testSuggestsPeopleFromTheListsInUse() {
        func names(_ lists: ContactLists, _ query: String, _ accounts: [UUID], limit: Int = 4) -> [String] {
            lists.search(query, accounts: accounts, limit: limit).map(\.contact.name)
        }
        XCTAssertEqual(names(lists(work: .mac), "dana", [work]), ["Dana Reed"])
        XCTAssertEqual(names(lists(work: .own), "dana", [work]), ["Dana (Sales)"])
        XCTAssertEqual(names(lists(work: .both), "dana", [work]), ["Dana (Sales)"], "the same person once")
        XCTAssertEqual(names(lists(work: .own), "mom", [work]), [])
        XCTAssertEqual(names(lists(work: .own), "mom", [work, home]), ["Mom"])
        XCTAssertEqual(names(lists(work: .own, home: .own), "101", [work, home]), ["Reception", "Garage"], "two people with the same extension")
        XCTAssertEqual(names(lists(work: .own, home: .own), "101", [work, home], limit: 1), ["Reception"])
        XCTAssertEqual(names(lists(work: .own), "dana", [work, home]), ["Dana (Sales)"])
        XCTAssertEqual(names(lists(work: .own), "dana", [home, work]), ["Dana Reed"], "as the account to call from knows them")
        XCTAssertEqual(names(lists(work: .both, home: .both), "mom", [work, home]), ["Mom"])

        var alone = ContactLists()
        alone.mac = ContactIndex([person("Mom", "+16465550182")])
        XCTAssertEqual(names(alone, "mom", []), ["Mom"], "before there is an account")
        XCTAssertTrue(alone.usesMac)
        XCTAssertFalse(lists(work: .own, home: .own).usesMac)
    }

    func testChangesAnAccountsList() throws {
        var lists = lists(work: .own)
        var dana = try XCTUnwrap(lists.find("102", account: work)).contact
        dana.name = "Zoe"
        dana.numbers = [.init(label: "mobile", value: "103")]
        lists.save(dana)
        XCTAssertEqual(lists.own[work]?.contacts.map(\.name), ["Reception", "Zoe"], "by name")
        XCTAssertNil(lists.find("102", account: work))
        XCTAssertEqual(lists.find("103", account: work)?.contact, dana)

        lists.save(person("Nobody's"))
        XCTAssertEqual(lists.allOwn.count, 3, "the Mac's contacts can't be changed")
        let copy = ContactLists(own: try JSONDecoder().decode([PhoneContact].self, from: JSONEncoder().encode(lists.allOwn)))
        XCTAssertEqual(copy.own[work]?.contacts, lists.own[work]?.contacts)

        lists.delete(dana)
        XCTAssertEqual(lists.own[work]?.contacts.map(\.name), ["Reception"])
        lists.deleteOwn(of: work)
        XCTAssertEqual(lists.allOwn.map(\.name), ["Garage"])
    }

    func testCleansUpWhatWasTyped() {
        var contact = person("  Dana Reed ", " 101 ", "", "101", in: work)
        XCTAssertEqual(contact.cleaned?.name, "Dana Reed")
        XCTAssertEqual(contact.cleaned?.numbers.map(\.value), ["101"])
        (contact.name, contact.organization) = (" ", "Acme ")
        XCTAssertEqual(contact.cleaned?.name, "Acme")
        contact.organization = ""
        contact.numbers = [.init(label: "phone", value: "4155550123")]
        XCTAssertEqual(contact.cleaned?.name, "(415) 555-0123")
        contact.numbers = [.init(label: "phone", value: " ")]
        XCTAssertNil(contact.cleaned)
    }

    func testAccountsKeepTheirChoice() throws {
        func account(_ json: String) throws -> AccountConfiguration { try JSONDecoder().decode(AccountConfiguration.self, from: Data(json.utf8)) }
        XCTAssertEqual(try account(#"{"username":"me"}"#).contactSource, .mac, "as before")
        XCTAssertEqual(try account(#"{"username":"me","contactSource":"later"}"#).contactSource, .mac)
        var both = try account(#"{"username":"me"}"#)
        both.contactSource = .both
        XCTAssertEqual(try JSONDecoder().decode(AccountConfiguration.self, from: JSONEncoder().encode(both)), both)
    }
}
