import FlickrKit
import Foundation
import Testing
@testable import Flickrino

@MainActor
@Suite("Image loading")
struct ImagePipelineTests {
    @Test("A stand-in for a missing photo is neither shown nor kept, and the photo loads once it is back")
    func unavailablePhoto() async throws {
        let pixel = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"))
        let server = FakeFlickr(["1": .init(file: pixel)])
        server.state.withLock { $0.unavailable = ["1"] }
        try await withTemporaryFolder { folder in
            let pipeline = ImagePipeline(diskDirectory: folder, session: FakeFlickrProtocol.makeSession(for: server))
            let url = try #require(URL(string: "https://live.staticflickr.com/1/1_x_n.jpg"))
            await #expect(throws: VisionError.self) { _ = try await pipeline.rawData(for: url) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

            server.state.withLock { $0.unavailable = [] }
            #expect(try await pipeline.rawData(for: url) == pixel)
            #expect(try await pipeline.rawData(for: url) == pixel)
            #expect(server.requestCount("download") == 2)
        }
    }
}
