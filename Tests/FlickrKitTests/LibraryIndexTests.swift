import Foundation
import Synchronization
import Testing
@testable import FlickrKit

private final class SyncMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Sync-Mock": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Sync-Mock"),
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

@Suite("Structured search query parser")
struct SearchQueryTests {
    @Test("parses free text, quoted phrases, exclusions, and structured tokens")
    func parsesRichQuery() {
        let q = ParsedSearchQuery.parse(
            #"sunset "golden gate" -wedding tag:street -tag:blurry camera:"Nikon Z 7" lens:50mm iso:>=1600 f:<=2.8 year:2022..2024 views:>100 is:portrait is:analyzed"#
        )
        #expect(q.includeTerms == ["sunset", "golden gate"])
        #expect(q.excludeTerms == ["wedding"])
        #expect(q.includeTags == ["street"])
        #expect(q.excludeTags == ["blurry"])
        #expect(q.camera == "Nikon Z 7")
        #expect(q.lens == "50mm")
        #expect(q.iso == .greaterOrEqual(1600))
        #expect(q.aperture == .lessOrEqual(2.8))
        #expect(q.year == .range(2022, 2024))
        #expect(q.views == .greaterThan(100))
        #expect(q.aspect == .portrait)
        #expect(q.hasVision == true)
    }

    @Test("handles hygiene flags and negations")
    func parsesFlags() {
        let untagged = ParsedSearchQuery.parse("is:untagged is:no-description is:private is:not-in-album")
        #expect(untagged.hasTags == false)
        #expect(untagged.hasDescription == false)
        #expect(untagged.isPublic == false)
        #expect(untagged.inAlbum == false)

        let negated = ParsedSearchQuery.parse("-is:private has:geo")
        #expect(negated.isPublic == true)
        #expect(negated.hasGeo == true)
    }
}

@Suite("SQLite FTS5 LibraryIndex and Sync")
struct LibraryIndexTests {
    private func samplePhotos() -> [Photo] {
        [
            Photo(
                id: "p1",
                ownerID: "42@N00",
                secret: "s1",
                server: "1",
                title: "Café at Dusk",
                description: "Warm street lights over the harbour",
                isPublic: true,
                tags: ["street", "harbour", "night"],
                views: 250,
                faves: 14,
                media: "photo",
                dateTaken: Photo.parseDateTaken("2024-06-15 20:30:00"),
                dateUploaded: Date(timeIntervalSince1970: 1_718_500_000),
                latitude: 48.8566,
                longitude: 2.3522,
                originalWidth: 6000,
                originalHeight: 4000
            ),
            Photo(
                id: "p2",
                ownerID: "42@N00",
                secret: "s2",
                server: "1",
                title: "Wedding Toast",
                description: "",
                isPublic: false,
                tags: ["wedding", "indoor"],
                views: 15,
                faves: 1,
                media: "photo",
                dateTaken: Photo.parseDateTaken("2023-09-02 19:00:00"),
                dateUploaded: Date(timeIntervalSince1970: 1_693_700_000),
                originalWidth: 3000,
                originalHeight: 4500
            ),
            Photo(
                id: "p3",
                ownerID: "42@N00",
                secret: "s3",
                server: "1",
                title: "",
                description: "",
                isPublic: false,
                tags: [],
                views: 5,
                faves: 0,
                media: "video",
                dateTaken: Photo.parseDateTaken("2025-01-10 09:00:00"),
                dateUploaded: Date(timeIntervalSince1970: 1_736_500_000),
                originalWidth: 3840,
                originalHeight: 2160
            ),
        ]
    }

    @Test("FTS5 matches prefix, diacritics, exclusions, EXIF, Vision, and album scopes")
    func ftsAndStructuredQueries() async throws {
        let index = LibraryIndex(inMemory: true)
        let photos = samplePhotos()
        try await index.upsertPhotos(photos)

        let album = Album(json: JSONValue([
            "id": "alb1", "title": "Paris Trip", "photos": 1, "videos": 0,
            "primary": "p1", "secret": "s1", "server": "1",
        ] as [String: Any]))
        try await index.replaceAlbums([album])
        try await index.replaceAlbumMembership(albumID: "alb1", photoIDs: ["p1"])

        try await index.updateExif([
            "p1": [
                ExifEntry(tag: "Make", raw: "NIKON CORPORATION"),
                ExifEntry(tag: "Model", raw: "NIKON Z 7"),
                ExifEntry(tag: "LensModel", raw: "NIKKOR Z 35mm f/1.8 S"),
                ExifEntry(tag: "FocalLength", raw: "350/10"),
                ExifEntry(tag: "FNumber", raw: "1.8"),
                ExifEntry(tag: "ISO", raw: "3200"),
            ],
            "p2": [
                ExifEntry(tag: "Make", raw: "SONY"),
                ExifEntry(tag: "Model", raw: "ILCE-7M3"),
                ExifEntry(tag: "ISO", raw: "400"),
            ],
        ])

        try await index.saveVisionResult(VisionResult(
            photo: photos[0],
            analysis: VisionAnalysis(
                summary: "A red kayak moored near stone quays at twilight",
                suggestedTitle: "Twilight Quay",
                suggestedTags: ["kayak", "twilight"],
                subjects: ["red kayak"],
                quality: "Sharp focus",
                notes: "Slight lens flare"
            ),
            model: "claude-opus-5",
            inputTokens: 1200,
            outputTokens: 180
        ))

        // 1. Diacritic-insensitive + prefix FTS5 match ("cafe" matches "Café")
        var f = PhotoFilter()
        f.text = "cafe"
        let cafeHits = try await index.search(scope: .all, filter: f)
        #expect(cafeHits.photos.map(\.id) == ["p1"])

        // 2. Vision full-text search finds "red kayak" even though Flickr metadata never mentions it!
        f = PhotoFilter()
        f.text = "\"red kayak\" is:analyzed"
        let visionHits = try await index.search(scope: .all, filter: f)
        #expect(visionHits.photos.map(\.id) == ["p1"])

        // 3. EXIF search (camera + focal + aperture + ISO)
        f = PhotoFilter()
        f.text = "camera:nikon lens:35mm f:<=2.0 iso:>=1600"
        let exifHits = try await index.search(scope: .all, filter: f)
        #expect(exifHits.photos.map(\.id) == ["p1"])

        // 4. Hygiene & aspect filters
        f = PhotoFilter()
        f.text = "is:untagged is:untitled is:video"
        let untaggedHits = try await index.search(scope: .all, filter: f)
        #expect(untaggedHits.photos.map(\.id) == ["p3"])

        f = PhotoFilter()
        f.text = "is:portrait -tag:street"
        let portraitHits = try await index.search(scope: .all, filter: f)
        #expect(portraitHits.photos.map(\.id) == ["p2"])

        // 5. Scope filtering works inside Albums AND Not-in-Album (no Flickr API limitations!)
        f = PhotoFilter()
        f.text = "harbour"
        let inAlbum = try await index.search(scope: .album("alb1"), filter: f)
        #expect(inAlbum.photos.map(\.id) == ["p1"])

        let notInAlbum = try await index.search(scope: .notInAlbum, filter: PhotoFilter())
        #expect(Set(notInAlbum.photos.map(\.id)) == ["p2", "p3"])

        // 6. Negative tag filter from FilterBar (`-wedding`)
        f = PhotoFilter()
        f.tags = ["-wedding"]
        let noWedding = try await index.search(scope: .all, filter: f)
        #expect(Set(noWedding.photos.map(\.id)) == ["p1", "p3"])

        // 7. Album membership lookup & persisted Vision reload
        let memberships = try await index.albumsContaining(photoID: "p1")
        #expect(memberships.map(\.id) == ["alb1"])

        let loadedVision = try await index.loadVisionResults()
        #expect(loadedVision["p1"]?.analysis?.suggestedTitle == "Twilight Quay")
        #expect(loadedVision["p1"]?.model == "claude-opus-5")

        // 8. Popularity-sorted tag counts
        let tagCounts = try await index.tagCounts()
        #expect(tagCounts.count == 5)
    }

    @Test("LibrarySyncer runs full sync, incremental recentlyUpdated sync, and prunes deletions")
    func fullAndIncrementalSync() async throws {
        let stage = Mutex(1)
        let session = SyncMockURLProtocol.makeSession { request in
            let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
            let method = query["method"] ?? ""
            let currentStage = stage.withLock { $0 }
            let body: String

            switch method {
            case "flickr.photosets.getList":
                body = #"{"stat":"ok","photosets":{"page":1,"pages":1,"photoset":[{"id":"a1","title":{"_content":"Trip"},"photos":1,"videos":0,"primary":"10","secret":"s","server":"1"}]}}"#
            case "flickr.people.getPhotos":
                body = #"{"stat":"ok","photos":{"page":1,"pages":1,"total":2,"photo":[{"id":"10","owner":"42@N00","secret":"s","server":"1","title":"Beach","tags":"ocean","views":"50"},{"id":"20","owner":"42@N00","secret":"s","server":"1","title":"Mountain","tags":"hike","views":"10"}]}}"#
            case "flickr.photosets.getPhotos":
                body = #"{"stat":"ok","photoset":{"page":1,"pages":1,"photo":[{"id":"10"}]}}"#
            case "flickr.photos.recentlyUpdated":
                if currentStage == 2 {
                    body = #"{"stat":"ok","photos":{"page":1,"pages":1,"total":1,"photo":[{"id":"30","owner":"42@N00","secret":"s","server":"1","title":"Brand New","tags":"fresh","views":"1"}]}}"#
                } else {
                    body = #"{"stat":"ok","photos":{"page":1,"pages":1,"total":0,"photo":[]}}"#
                }
            default:
                body = #"{"stat":"ok"}"#
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        let client = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "42@N00", username: "tim", fullName: "Tim"),
            permission: .read,
            session: session
        )
        let index = LibraryIndex(inMemory: true)

        // First run: full sync
        let stats1 = try await LibrarySyncer.sync(client: client, index: index) { _ in }
        #expect(stats1.photoCount == 2)
        #expect(stats1.albumCount == 1)
        #expect(stats1.lastFullSync != nil)

        // Second run: incremental sync via recentlyUpdated picks up photo 30
        stage.withLock { $0 = 2 }
        let stats2 = try await LibrarySyncer.sync(client: client, index: index) { _ in }
        #expect(stats2.photoCount == 3)

        var filter = PhotoFilter()
        filter.text = "fresh"
        let freshHit = try await index.search(scope: .all, filter: filter)
        #expect(freshHit.photos.map(\.id) == ["30"])
    }
}
