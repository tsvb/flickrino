import FlickrKit
import Foundation
import Synchronization
import Testing
@testable import Flickrino

@MainActor
@Suite("Image loading")
struct ImagePipelineTests {
    @Test("The AI gets the best size a new upload has, whose sizes aren't known yet")
    func sizesOfNewUpload() async throws {
        let photo = Photo(id: "1", secret: "s", server: "1", originalSecret: "x", originalFormat: "png")
        let asked = Mutex<[String]>([])
        let data = try await VisionRunner.imageData(for: photo) { url in
            asked.withLock { $0.append(url.lastPathComponent) }
            guard url.lastPathComponent == "1_x_o.png" else { throw VisionError.imageUnreadable }
            return Data([1])
        }
        #expect(data == Data([1]))
        #expect(asked.withLock { $0 } == ["1_s_b.jpg", "1_s_z.jpg", "1_s_n.jpg", "1_x_o.png"])
        await #expect(throws: URLError.self) {
            _ = try await VisionRunner.imageData(for: photo) { _ in throw URLError(.timedOut) }
        }
    }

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
