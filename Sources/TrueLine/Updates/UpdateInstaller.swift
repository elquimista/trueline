import Foundation
import Security

enum UpdateError: LocalizedError {
    case server(Int)
    case unpack
    case untrusted
    case wrongVersion
    case needsNewerSystem(String)

    var errorDescription: String? {
        switch self {
        case .server(let code): "GitHub answered with an error (\(code)). Try again later."
        case .unpack: "The download couldn't be opened. Try again later."
        case .untrusted: "The download isn't signed by TrueLine's developer, so it wasn't installed."
        case .wrongVersion: "The download isn't the version it should be, so it wasn't installed."
        case .needsNewerSystem(let version): "It needs macOS \(version) or later."
        }
    }
}

/// Downloads a release and puts it in place of the running app.
enum UpdateInstaller {
    /// The developer team that signed the running app; nil for ad-hoc builds, which can't tell
    /// a genuine update from any other.
    static let team: String? = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    /// Whether the app at this location can be replaced. It can't where the user may not write, or
    /// while macOS runs a freshly downloaded app from a read-only copy.
    static func canReplace(_ app: URL) -> Bool {
        !app.path.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: app.path)
            && FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    static func install(_ release: Release, over app: URL, identifier: String, team: String, session: URLSession) async throws {
        let (zip, response) = try await session.download(from: release.download)
        defer { try? FileManager.default.removeItem(at: zip) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError.server(status) }

        // On the app's own volume, so that it can be swapped in one step.
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try unpack(zip, into: folder)
        let update = folder.appendingPathComponent("TrueLine.app")
        try verify(update, version: release.version, identifier: identifier, team: team)
        try Task.checkCancellation()
        _ = try FileManager.default.replaceItemAt(app, withItemAt: update, options: .usingNewMetadataOnly)
    }

    private static func unpack(_ zip: URL, into folder: URL) throws {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, folder.path]
        ditto.standardError = FileHandle.nullDevice
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw UpdateError.unpack }
    }

    /// Accepts only an intact app of the given version, signed by the given team. Going by the team
    /// rather than the certificate allows for renewing it or moving to a Developer ID.
    static func verify(_ app: URL, version: AppVersion, identifier: String, team: String) throws {
        let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else { throw UpdateError.untrusted }

        // The signature covers Info.plist too. An old version offered as a new one is genuine but wrong.
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let found = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), found == version else {
            throw UpdateError.wrongVersion
        }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let needed = (info?["LSMinimumSystemVersion"] as? String).flatMap(AppVersion.init),
           let current = AppVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"), current < needed {
            throw UpdateError.needsNewerSystem(needed.description)
        }
    }

    /// Opens the app again once this process has quit.
    static func reopenAfterQuitting(_ app: URL) {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$1\"",
                           String(ProcessInfo.processInfo.processIdentifier), app.path]
        try? shell.run()
    }
}
