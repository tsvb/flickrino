import Foundation
import Synchronization
import Testing
@testable import FlickrKit

private final class FeatureMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeatureMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Feature-Mock": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Feature-Mock"),
              let handler = Self.handlers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func readFormBody(of request: URLRequest) -> [String: String] {
    if let data = request.httpBody {
        return OAuth1.parseFormEncoded(String(decoding: data, as: UTF8.self))
    }
    guard let stream = request.httpBodyStream else { return [:] }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 { data.append(buffer, count: count) } else { break }
    }
    return OAuth1.parseFormEncoded(String(decoding: data, as: UTF8.self))
}

@Suite("Upload Workflow, Places Map, Saved Smart Views, and Batch Date-Shift")
struct WorkflowMapSmartViewTests {
    private let creds = FlickrAppCredentials(key: "test-key", secret: "test-secret")
    private let token = FlickrAccessToken(
        token: "tok", secret: "sec", userID: "42@N00", username: "tim", fullName: "Tim"
    )

    // MARK: - Upload Scanner & Per-File Metadata

    @Test("UploadScanner recursively discovers photos/videos, skips hidden and non-media files, and deduplicates")
    func recursiveFolderScan() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("flickrino-scan-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("Day 1/Sunset", isDirectory: true)
        let bundle = root.appendingPathComponent("Ignored.app", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let img1 = root.appendingPathComponent("IMG_001.JPG")
        let img2 = nested.appendingPathComponent("DSC_002.heic")
        let vid1 = nested.appendingPathComponent("CLIP_003.mov")
        let hidden = root.appendingPathComponent(".DS_Store")
        let textFile = root.appendingPathComponent("notes.txt")
        let insideBundle = bundle.appendingPathComponent("icon.png")

        try Data(repeating: 0xAA, count: 120).write(to: img1)
        try Data(repeating: 0xBB, count: 340).write(to: img2)
        try Data(repeating: 0xCC, count: 512).write(to: vid1)
        try Data("hidden".utf8).write(to: hidden)
        try Data("readme".utf8).write(to: textFile)
        try Data(repeating: 0xDD, count: 64).write(to: insideBundle)

        let scanned = UploadScanner.scan(urls: [root])
        #expect(scanned.count == 3)

        let byName = Dictionary(uniqueKeysWithValues: scanned.map { ($0.url.lastPathComponent, $0) })
        #expect(byName["IMG_001.JPG"]?.fileSize == 120)
        #expect(byName["IMG_001.JPG"]?.isVideo == false)
        #expect(byName["IMG_001.JPG"]?.relativeFolder == root.lastPathComponent)

        #expect(byName["DSC_002.heic"]?.fileSize == 340)
        #expect(byName["DSC_002.heic"]?.isVideo == false)
        #expect(byName["DSC_002.heic"]?.relativeFolder == "\(root.lastPathComponent)/Day 1/Sunset")

        #expect(byName["CLIP_003.mov"]?.fileSize == 512)
        #expect(byName["CLIP_003.mov"]?.isVideo == true)

        // Excluding already-staged files avoids duplicates
        let secondScan = UploadScanner.scan(urls: [root, img1], excluding: [img1])
        #expect(secondScan.count == 2)
        #expect(!secondScan.contains(where: { $0.url.lastPathComponent == "IMG_001.JPG" }))
    }

    @Test("UploadMetadata resolves per-file title overrides and deduplicates merged tags")
    func uploadMetadataResolution() {
        let file = URL(fileURLWithPath: "/tmp/IMG_4200.jpg")

        #expect(UploadMetadata.resolvedTitle(fileURL: file, customTitle: "Golden Gate", batchPrefix: "SF") == "Golden Gate")
        #expect(UploadMetadata.resolvedTitle(fileURL: file, customTitle: "   ", batchPrefix: "SF") == "SF IMG_4200")
        #expect(UploadMetadata.resolvedTitle(fileURL: file, customTitle: "", batchPrefix: "") == "IMG_4200")

        let merged = UploadMetadata.resolvedTags(
            batchTags: ["travel", "California"],
            customTags: ["california", "sunset", "golden gate", "TRAVEL"]
        )
        #expect(merged == ["travel", "California", "sunset", "golden gate"])
    }

    @Test("Photo(infoJSON:) hydrates newly uploaded photo metadata from flickr.photos.getInfo")
    func photoFromGetInfo() async throws {
        let session = FeatureMockURLProtocol.makeSession { request in
            let body = """
            {
              "stat": "ok",
              "photo": {
                "id": "99001",
                "secret": "abc123",
                "server": "65535",
                "farm": 66,
                "owner": {"nsid": "42@N00", "username": "tim"},
                "title": {"_content": "Kyoto Alley"},
                "description": {"_content": "Lanterns after rain"},
                "visibility": {"ispublic": 0, "isfriend": 1, "isfamily": 0},
                "dates": {"posted": "1718500000", "taken": "2024-06-15 21:14:05"},
                "views": "12",
                "comments": {"_content": "3"},
                "media": "photo",
                "originalsecret": "orig99",
                "originalformat": "jpg",
                "tags": {
                  "tag": [
                    {"raw": "kyoto", "_content": "kyoto"},
                    {"raw": "night street", "_content": "nightstreet"}
                  ]
                },
                "location": {"latitude": "35.0116", "longitude": "135.7681"}
              }
            }
            """
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)
        let photo = try await client.photo(for: "99001")

        #expect(photo.id == "99001")
        #expect(photo.ownerID == "42@N00")
        #expect(photo.title == "Kyoto Alley")
        #expect(photo.description == "Lanterns after rain")
        #expect(photo.visibility == .friends)
        #expect(photo.tags == ["kyoto", "night street"])
        #expect(photo.comments == 3)
        #expect(photo.latitude == 35.0116)
        #expect(photo.longitude == 135.7681)
        #expect(photo.dateTaken.map(Photo.formatDateTaken) == "2024-06-15 21:14:05")
        #expect(photo.url(size: .large)?.absoluteString == "https://live.staticflickr.com/65535/99001_abc123_b.jpg")
    }

    // MARK: - Batch Date-Shift & flickr.photos.setDates

    @Test("DateShift computes offsets, reference deltas, and skips undated photos")
    func dateShiftCalculations() throws {
        let base = try #require(Photo.parseDateTaken("2024-07-04 14:30:00"))
        let plusTwoHalf = BulkMetadata.DateShift(direction: .forward, days: 0, hours: 2, minutes: 30, seconds: 0)
        #expect(plusTwoHalf.summary == "+2h 30m")
        #expect(Photo.formatDateTaken(plusTwoHalf.applying(to: base)) == "2024-07-04 17:00:00")

        let minusOneDayThreeHours = BulkMetadata.DateShift(direction: .backward, days: 1, hours: 3, minutes: 0, seconds: 15)
        #expect(minusOneDayThreeHours.summary == "−1d 3h 15s")
        #expect(Photo.formatDateTaken(minusOneDayThreeHours.applying(to: base)) == "2024-07-03 11:29:45")

        let target = try #require(Photo.parseDateTaken("2024-07-04 08:15:00"))
        let fromRef = BulkMetadata.DateShift.between(from: base, to: target)
        #expect(fromRef.direction == .backward)
        #expect(fromRef.hours == 6)
        #expect(fromRef.minutes == 15)
        #expect(Photo.formatDateTaken(fromRef.applying(to: base)) == "2024-07-04 08:15:00")

        let photos = [
            Photo(id: "1", dateTaken: base),
            Photo(id: "2", dateTaken: nil),
        ]
        let plan = BulkMetadata.dateShiftPlan(for: photos, shift: plusTwoHalf)
        #expect(plan.count == 1)
        #expect(plan[0].photo.id == "1")
        #expect(Photo.formatDateTaken(plan[0].newDate) == "2024-07-04 17:00:00")

        #expect(BulkMetadata.dateShiftPlan(for: photos, shift: BulkMetadata.DateShift()).isEmpty)
    }

    @Test("FlickrClient.setDates posts formatted GMT date_taken and granularity to flickr.photos.setDates")
    func setDatesAPI() async throws {
        let captured = Mutex<[String: String]>([:])
        let session = FeatureMockURLProtocol.makeSession { request in
            captured.withLock { $0 = readFormBody(of: request) }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)
        let newDate = try #require(Photo.parseDateTaken("2025-03-10 09:45:12"))

        try await client.setDates(photoID: "555", dateTaken: newDate, dateTakenGranularity: 0)
        let params = captured.withLock { $0 }
        #expect(params["method"] == "flickr.photos.setDates")
        #expect(params["photo_id"] == "555")
        #expect(params["date_taken"] == "2025-03-10 09:45:12")
        #expect(params["date_taken_granularity"] == "0")
        #expect(params["date_posted"] == nil)

        // Read-only token must be rejected before calling the network.
        let readOnly = FlickrClient(app: creds, token: token, permission: .read, session: session)
        do {
            try await readOnly.setDates(photoID: "555", dateTaken: newDate)
            Issue.record("expected permissionRequired(.write) for read-only token")
        } catch FlickrError.permissionRequired(.write) {
            // Expected
        }
    }

    // MARK: - Saved Smart Views & Codable PhotoFilter

    @Test("SavedSmartView round-trips via Codable, suggests names/icons, and merges with live refinements")
    func savedSmartViewsAndMerging() async throws {
        var filter = PhotoFilter()
        filter.text = "camera:nikon year:2024 is:untagged"
        filter.geo = .tagged
        filter.sort = .dateTakenDesc
        filter.tags = ["travel"]

        let saved = SavedSmartView(
            name: SavedSmartView.suggestedName(for: filter),
            icon: SavedSmartView.suggestedIcon(for: filter),
            filter: filter
        )
        #expect(saved.name == "camera:nikon year:2024 is:untagged")
        #expect(saved.icon == "camera")
        #expect(saved.summary.contains("camera:nikon year:2024 is:untagged"))

        let encoded = try JSONEncoder().encode([saved])
        let decoded = try JSONDecoder().decode([SavedSmartView].self, from: encoded)
        #expect(decoded == [saved])

        var overlay = PhotoFilter()
        overlay.text = "paris"
        overlay.tags = ["night", "travel"]
        overlay.media = .photos

        let combined = saved.applying(to: overlay)
        #expect(combined.text == "camera:nikon year:2024 is:untagged paris")
        #expect(combined.tags == ["travel", "night"])
        #expect(combined.geo == .tagged)
        #expect(combined.media == .photos)
        #expect(combined.sort == .dateTakenDesc)

        // Verify SavedSmartView queries execute accurately against LibraryIndex
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(
                id: "match",
                title: "Paris Bridge",
                tags: [],
                dateTaken: Photo.parseDateTaken("2024-05-01 12:00:00"),
                latitude: 48.8566,
                longitude: 2.3522
            ),
            Photo(
                id: "tagged",
                title: "Paris Cafe",
                tags: ["street"],
                dateTaken: Photo.parseDateTaken("2024-05-02 12:00:00"),
                latitude: 48.8570,
                longitude: 2.3530
            ),
        ])
        try await index.updateExif([
            "match": [ExifEntry(tag: "Make", raw: "NIKON"), ExifEntry(tag: "Model", raw: "Z 8")],
            "tagged": [ExifEntry(tag: "Make", raw: "NIKON"), ExifEntry(tag: "Model", raw: "Z 8")],
        ])

        var cleanFilter = PhotoFilter()
        cleanFilter.text = "camera:nikon year:2024 is:untagged"
        let smart = SavedSmartView(name: "Nikon 2024 Untagged", filter: cleanFilter)
        let hits = try await index.search(scope: .all, filter: smart.applying(to: PhotoFilter()))
        #expect(hits.photos.map(\.id) == ["match"])
    }

    // MARK: - SQLite Geotagged Query & Spatial Map Clustering

    @Test("LibraryIndex.geotaggedPhotos and PhotoMapClusterer cluster by zoom level and frame bounding regions")
    func mapQueryAndClustering() async throws {
        let index = LibraryIndex(inMemory: true)
        let photos = [
            Photo(
                id: "paris-1",
                title: "Eiffel Tower",
                dateTaken: Photo.parseDateTaken("2024-06-01 10:00:00"),
                latitude: 48.8584,
                longitude: 2.2945
            ),
            Photo(
                id: "paris-2",
                title: "Louvre",
                dateTaken: Photo.parseDateTaken("2024-06-02 15:00:00"),
                latitude: 48.8606,
                longitude: 2.3376
            ),
            Photo(
                id: "tokyo-1",
                title: "Shibuya",
                dateTaken: Photo.parseDateTaken("2024-08-10 20:00:00"),
                latitude: 35.6595,
                longitude: 139.7004
            ),
            Photo(
                id: "no-geo",
                title: "Studio",
                dateTaken: Photo.parseDateTaken("2024-08-12 11:00:00")
            ),
        ]
        try await index.upsertPhotos(photos)

        let stats = try await index.stats()
        #expect(stats.geotaggedCount == 3)

        let allGeo = try await index.geotaggedPhotos()
        #expect(allGeo.count == 3)
        #expect(!allGeo.contains(where: { $0.id == "no-geo" }))

        // Filtered geotagged query (only Paris)
        var parisFilter = PhotoFilter()
        parisFilter.text = "eiffel"
        let filteredGeo = try await index.geotaggedPhotos(filter: parisFilter)
        #expect(filteredGeo.map(\.id) == ["paris-1"])

        // World zoom clusters Paris photos together while keeping Tokyo separate
        let worldClusters = PhotoMapClusterer.cluster(photos: allGeo, visibleRegion: .world)
        #expect(worldClusters.count == 2)
        let parisCluster = try #require(worldClusters.first(where: { $0.isCluster }))
        #expect(parisCluster.photos.map(\.id) == ["paris-2", "paris-1"]) // newest first

        // City-level zoom over Paris splits Eiffel Tower & Louvre into 2 distinct pins and excludes Tokyo
        let parisViewport = GeoRegion(
            center: GeoCoordinate(latitude: 48.8595, longitude: 2.316),
            latitudeDelta: 0.08,
            longitudeDelta: 0.12
        )
        let cityClusters = PhotoMapClusterer.cluster(photos: allGeo, visibleRegion: parisViewport)
        #expect(cityClusters.count == 2)
        #expect(cityClusters.allSatisfy { !$0.isCluster })
        #expect(Set(cityClusters.map(\.representativePhoto.id)) == ["paris-1", "paris-2"])

        // Fit region covers all geotagged photos with positive spans
        let fit = try #require(PhotoMapClusterer.fitRegion(for: allGeo))
        #expect(fit.latitudeDelta > 10)
        #expect(fit.longitudeDelta > 100)
    }
}
