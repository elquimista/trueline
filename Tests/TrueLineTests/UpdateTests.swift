import XCTest
@testable import TrueLine

final class UpdateTests: XCTestCase {
    func testVersionOrder() throws {
        func version(_ text: String) throws -> AppVersion { try XCTUnwrap(AppVersion(text), text) }
        let ordered = try ["0.1.2", "0.1.3", "0.1.10", "0.2", "1.0.0", "1.0.1", "10.0"].map(version)
        XCTAssertEqual(ordered.shuffled().sorted().map(\.description), ordered.map(\.description))
        XCTAssertEqual(try version("v1.2.0"), try version("1.2"))
        XCTAssertFalse(try version("1.2") < version("1.2.0"))
        XCTAssertEqual(try version("v0.1.2").description, "0.1.2")
        for bad in ["", "v", "1.", "1..2", "1.2.3-beta.1", "-1", "+1", "1.x", "latest"] { XCTAssertNil(AppVersion(bad), bad) }
    }

    func testReleaseFromGitHub() throws {
        func release(tag: String, files: [String]) throws -> Release {
            let assets = files.map { ["name": $0, "browser_download_url": "https://example.com/\($0)"] }
            let json: [String: Any] = ["tag_name": tag, "html_url": "https://example.com/\(tag)", "assets": assets, "body": "Notes"]
            return try JSONDecoder().decode(Release.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let found = try release(tag: "v1.4.0", files: ["SHA256SUMS.txt", "TrueLine-1.4.0.zip"])
        XCTAssertEqual(found.version, AppVersion("1.4"))
        XCTAssertEqual(found.download.absoluteString, "https://example.com/TrueLine-1.4.0.zip")
        XCTAssertEqual(found.page.absoluteString, "https://example.com/v1.4.0")
        XCTAssertThrowsError(try release(tag: "v1.4.0", files: ["SHA256SUMS.txt"]), "still uploading")
        XCTAssertThrowsError(try release(tag: "nightly", files: ["TrueLine-nightly.zip"]))
    }

    func testKnowsWhereItCannotInstall() {
        XCTAssertTrue(UpdateInstaller.canReplace(FileManager.default.temporaryDirectory))
        XCTAssertFalse(UpdateInstaller.canReplace(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
        XCTAssertFalse(UpdateInstaller.canReplace(FileManager.default.temporaryDirectory.appendingPathComponent("AppTranslocation/x/TrueLine.app")))
    }

    /// Apps that are validly signed, but by someone else, or by nobody in particular.
    func testRejectsAppsFromOtherDevelopers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("TrueLine.app"), programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: programs.appendingPathComponent("TrueLine").path)
        let info: NSDictionary = ["CFBundleIdentifier": "app.trueline.mac", "CFBundleExecutable": "TrueLine",
                                  "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "9.0"]
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let codesign = try Process.run(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", app.path])
        codesign.waitUntilExit()
        XCTAssertEqual(codesign.terminationStatus, 0)

        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        for (url, identifier) in [(app, "app.trueline.mac"), (calculator, "com.apple.calculator")] {
            XCTAssertThrowsError(try UpdateInstaller.verify(url, version: AppVersion("9.0")!, identifier: identifier, team: "ABCDE12345")) {
                guard case UpdateError.untrusted = $0 else { return XCTFail("\($0)") }
            }
        }
    }
}
