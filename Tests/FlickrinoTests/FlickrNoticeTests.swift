import Foundation
import Testing
@testable import Flickrino

@Suite("Flickr's required notice")
struct FlickrNoticeTests {
    @Test("The About window shows the same notice as the app")
    @MainActor
    func aboutWindow() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let info = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let copyright = try #require(info["NSHumanReadableCopyright"] as? String)
        #expect(copyright.hasSuffix(FlickrNotice.text))
        // The links in the app open these files on GitHub.
        #expect(FlickrNotice.privacyPolicy.lastPathComponent == "PRIVACY.md")
        #expect(FlickrNotice.help.lastPathComponent == "HELP.md")
        for link in [FlickrNotice.privacyPolicy, FlickrNotice.help] {
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(link.lastPathComponent).path))
        }
    }
}
