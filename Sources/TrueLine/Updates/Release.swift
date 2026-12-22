import Foundation

/// A version such as 1.2.3. Missing parts count as zero, so 1.2 and 1.2.0 are the same.
struct AppVersion: Comparable, CustomStringConvertible {
    let description: String
    private let parts: [Int]

    /// Accepts a tag (v1.2.3) or plain version. Anything else, such as a pre-release, is nil.
    init?(_ text: String) {
        description = text.hasPrefix("v") ? String(text.dropFirst()) : text
        var parts: [Int] = []
        for part in description.split(separator: ".", omittingEmptySubsequences: false) {
            guard part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part) else { return nil }
            parts.append(number)
        }
        while parts.last == 0 { parts.removeLast() }
        self.parts = parts
    }

    static func == (a: AppVersion, b: AppVersion) -> Bool { a.parts == b.parts }
    static func < (a: AppVersion, b: AppVersion) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

/// A published release, as GitHub describes it.
struct Release: Decodable {
    let version: AppVersion
    /// The release's web page.
    let page: URL
    /// The zipped app.
    let download: URL

    private enum Key: String, CodingKey { case tag = "tag_name", page = "html_url", assets }
    private struct Asset: Decodable {
        let name: String
        let url: URL
        enum CodingKeys: String, CodingKey { case name, url = "browser_download_url" }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        guard let version = AppVersion(try values.decode(String.self, forKey: .tag)) else {
            throw DecodingError.dataCorruptedError(forKey: .tag, in: values, debugDescription: "Not a version")
        }
        // scripts and release.yml name it TrueLine-<version>.zip.
        guard let zip = try values.decode([Asset].self, forKey: .assets).first(where: { $0.name == "TrueLine-\(version).zip" }) else {
            throw DecodingError.dataCorruptedError(forKey: .assets, in: values, debugDescription: "No app to download")
        }
        self.version = version
        page = try values.decode(URL.self, forKey: .page)
        download = zip.url
    }
}
