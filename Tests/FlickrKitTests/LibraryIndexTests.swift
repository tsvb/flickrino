import Foundation
import SQLite3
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
        #expect(q.includeCameras == ["Nikon Z 7"])
        #expect(q.includeLenses == ["50mm"])
        #expect(q.iso == [.greaterOrEqual(1600)])
        #expect(q.aperture == [.lessOrEqual(2.8)])
        #expect(q.year == [.range(2022, 2024)])
        #expect(q.views == [.greaterThan(100)])
        #expect(q.includeAspects == [.portrait])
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

    @Test("hardens against oversized inputs, excessive tokens, NUL bytes, non-finite numbers, and malformed quotes")
    func securityHardening() {
        // 1. Non-finite numeric inputs are rejected cleanly (never parsed into NumericFilter).
        #expect(ParsedSearchQuery.parseNumeric("nan") == nil)
        #expect(ParsedSearchQuery.parseNumeric("inf") == nil)
        #expect(ParsedSearchQuery.parseNumeric("-infinity") == nil)
        #expect(ParsedSearchQuery.parseNumeric(">=inf") == nil)
        #expect(ParsedSearchQuery.parseNumeric("<=nan") == nil)
        #expect(ParsedSearchQuery.parseNumeric(">1e999") == nil)
        #expect(ParsedSearchQuery.parseNumeric("nan..2024") == nil)
        #expect(ParsedSearchQuery.parseNumeric("2020..inf") == nil)

        let nonFiniteQuery = ParsedSearchQuery.parse("iso:nan views:>=inf year:2020..inf f:<=nan")
        #expect(nonFiniteQuery.iso.isEmpty)
        #expect(nonFiniteQuery.views.isEmpty)
        #expect(nonFiniteQuery.year.isEmpty)
        #expect(nonFiniteQuery.aperture.isEmpty)

        // 2. NUL bytes are stripped from query terms and values.
        let nulQuery = ParsedSearchQuery.parse("sun\0set tag:str\0eet camera:\"Nik\0on Z\"")
        #expect(nulQuery.includeTerms == ["sunset"])
        #expect(nulQuery.includeTags == ["street"])
        #expect(nulQuery.includeCameras == ["Nikon Z"])

        // 3. Malformed / embedded quotes are normalized cleanly.
        let quoteQuery = ParsedSearchQuery.parse(#"camera:"Nikon "Z" 7" "" "unclosed"#)
        #expect(quoteQuery.includeCameras == ["Nikon Z 7"])
        #expect(!quoteQuery.includeTerms.contains { $0.contains("\"") })

        // 4. Token count is bounded to maxTokenCount (64).
        let manyTokens = (1...200).map { "word\($0)" }.joined(separator: " ")
        let cappedTokens = ParsedSearchQuery.parse(manyTokens)
        #expect(cappedTokens.includeTerms.count == ParsedSearchQuery.maxTokenCount)

        // 5. Input length is bounded to maxInputLength (4,096 chars).
        let hugeInput = String(repeating: "a", count: 10_000) + " tailtoken"
        let cappedInput = ParsedSearchQuery.parse(hugeInput)
        #expect(cappedInput.includeTerms.count == 1)
        #expect(cappedInput.includeTerms.first?.count == ParsedSearchQuery.maxInputLength)
    }

    @Test("PlaceCount.searchToken strips embedded quotes and NUL bytes")
    func placeCountSearchTokenSanitization() {
        let malicious = PlaceCount(
            city: "Paris\" is:private\0",
            country: "France",
            count: 3,
            sampleCoordinate: GeoCoordinate(latitude: 48.85, longitude: 2.35)
        )
        let token = malicious.searchToken
        #expect(token == #"city:" is:private" country:="France""#)
        let parsed = ParsedSearchQuery.parse(token)
        #expect(parsed.includeCities == [" is:private"] && parsed.includeCountries == ["=France"])
        #expect(parsed.isPublic == nil)
    }
}

@Suite("Search results")
struct SearchResultTests {
    private func search(_ index: LibraryIndex, _ text: String, _ configure: (inout PhotoFilter) -> Void = { _ in }) async throws -> Set<String> {
        var filter = PhotoFilter()
        filter.text = text
        configure(&filter)
        return Set(try await index.search(filter: filter).photos.map(\.id))
    }

    /// "a" has every value set, "b" has other values, and "none" has no dates, size, or camera data.
    private func makeIndex() async throws -> LibraryIndex {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "a", title: "A", views: 500, faves: 5, comments: 3, dateTaken: Photo.parseDateTaken("2024-05-01 12:00:00"), originalWidth: 3000, originalHeight: 4000),
            Photo(id: "b", title: "B", views: 10, dateTaken: Photo.parseDateTaken("2020-05-01 12:00:00"), originalWidth: 6000, originalHeight: 2000),
            Photo(id: "none", title: "None"),
        ])
        func exif(_ make: String, _ model: String, _ lens: String, _ focal: String, _ aperture: String, _ iso: String) -> [ExifEntry] {
            [
                ExifEntry(tag: "Make", raw: make), ExifEntry(tag: "Model", raw: model), ExifEntry(tag: "LensModel", raw: lens),
                ExifEntry(tag: "FocalLength", raw: focal), ExifEntry(tag: "FNumber", raw: aperture), ExifEntry(tag: "ISO", raw: iso),
            ]
        }
        try await index.updateExif([
            "a": exif("NIKON", "Z 8", "NIKKOR 50mm", "50 mm", "2.8", "100"),
            "b": exif("Canon", "R5", "RF 24mm", "24 mm", "8", "800"),
        ])
        return index
    }

    @Test("A leading minus returns everything the token doesn't match, including unknown values", arguments: [
        "year:2024", "camera:nikon", "lens:50mm", "iso:100", "iso:<=400", "focal:50", "f:<=2.8", "views:>100",
        "faves:>0", "comments:>0", "width:3000", "height:3000..5000", "is:portrait",
    ])
    func negatedTokens(token: String) async throws {
        let index = try await makeIndex()
        #expect(try await search(index, token) == ["a"])
        #expect(try await search(index, "-\(token)") == ["b", "none"])
    }

    @Test("Repeating a token narrows the search")
    func repeatedTokens() async throws {
        let index = try await makeIndex()
        #expect(try await search(index, "iso:>=50") == ["a", "b"])
        #expect(try await search(index, "iso:>=50 iso:<=400") == ["a"])
        #expect(try await search(index, "year:2024 year:2020").isEmpty)
        #expect(try await search(index, "camera:nikon camera:canon").isEmpty)
        #expect(try await search(index, "is:landscape is:panorama") == ["b"])
        #expect(try await search(index, "is:public is:private").isEmpty)
        #expect(try await search(index, "is:video") { $0.media = .photos }.isEmpty)
        #expect(try await search(index, "is:geotagged") { $0.geo = .untagged }.isEmpty)
    }

    @Test("Refining a Smart View never shows photos outside it")
    func refiningNarrows() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "1", tags: ["beach", "night"]),
            Photo(id: "2", tags: ["beach"]),
            Photo(id: "3", tags: ["night"]),
            Photo(id: "4", tags: ["lake", "dusk"]),
        ])
        var saved = PhotoFilter()
        saved.tags = ["beach", "lake"]
        var overlay = PhotoFilter()
        overlay.tags = ["night", "dusk"]
        let merged = saved.merged(with: overlay)
        #expect(Set(try await index.search(filter: merged).photos.map(\.id)) == ["1", "4"])

        // Saving the refined view keeps both groups.
        let reloaded = try JSONDecoder().decode(PhotoFilter.self, from: JSONEncoder().encode(merged))
        #expect(reloaded == merged)
        #expect(merged.searchParameters()["tag_mode"] == "all")

        var videos = PhotoFilter()
        videos.media = .videos
        var photosOnly = PhotoFilter()
        photosOnly.media = .photos
        #expect(try await index.search(filter: videos.merged(with: photosOnly)).total == 0)
        #expect(try await index.search(filter: photosOnly.merged(with: photosOnly)).total == 4)
    }

    @Test("Smart Views saved by 1.0.0 still decode")
    func decodesOldSmartViews() throws {
        let json = """
        [{"id":"7B1A4B36-3C1B-4A53-9A40-0C4F0F6C5B11","name":"Trips","icon":"map","createdAt":760000000,"filter":{
          "sort":"date-taken-desc","text":"year:2024","tags":["travel"],"tagMode":"any","media":"all","geo":"tagged",
          "privacy":"any","contentTypes":["0","1","2","3"]}}]
        """
        let views = try JSONDecoder().decode([SavedSmartView].self, from: Data(json.utf8))
        #expect(views.first?.filter.tags == ["travel"])
        #expect(views.first?.filter.geo == .tagged)
    }

    @Test("Multi-word tags match the form Flickr reports")
    func normalizedTags() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "synced", tags: ["newyork"]),
            Photo(id: "typed", tags: ["New York"]),
            Photo(id: "symbols", tags: ["+++"]),
        ])
        #expect(try await search(index, #"tag:"new york""#) == ["synced", "typed"])
        #expect(try await search(index, "tag:newyork") == ["synced", "typed"])
        #expect(try await search(index, #"-tag:"New York""#) == ["symbols"])
        #expect(try await search(index, "") { $0.tags = ["new-york", "absent"] } == ["synced", "typed"])
        #expect(try await search(index, "tag:+++") == ["symbols"])
        #expect(try await index.photos(withAnyTag: ["New York"]).count == 2)
    }

    @Test("Names with accented capitals are found whatever case is typed")
    func unicodeCase() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([Photo(id: "1", title: "One", latitude: 38.5, longitude: -7.9), Photo(id: "2", title: "Two")])
        try await index.updatePlaces(["1": PlaceInfo(name: "Praça", city: "Évora", country: "Österreich")])
        try await index.replaceAlbums([Album(id: "s", title: "École 2024", photoCount: 1)])
        try await index.replaceAlbumMembership(albumID: "s", photoIDs: ["1"])
        for token in ["album:école", "album:École", "city:évora", "city:ÉVORA", "country:österreich", "place:Évora",
                      "album:ecole", "city:evora", "country:osterreich", "place:praca"] {
            #expect(try await search(index, token) == ["1"], "\(token)")
            #expect(try await search(index, "-\(token)") == ["2"], "\(token)")
        }
    }

    @Test("An exact name leaves out longer names, and a place its namesakes in other countries")
    func exactNames() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(["1", "2", "3"].map { Photo(id: $0, latitude: 1, longitude: 1) })
        try await index.updatePlaces([
            "1": PlaceInfo(name: "", city: "York", country: "United Kingdom"),
            "2": PlaceInfo(name: "", city: "New York", country: "United States"),
            "3": PlaceInfo(name: "", city: "York", country: "United States"),
        ])
        let album = "100% É_a"
        try await index.replaceAlbums([Album(id: "a", title: album, photoCount: 1), Album(id: "b", title: "\(album) 2", photoCount: 1)])
        try await index.replaceAlbumMembership(albumID: "a", photoIDs: ["1"])
        try await index.replaceAlbumMembership(albumID: "b", photoIDs: ["2"])

        #expect(try await search(index, "city:york") == ["1", "2", "3"])
        #expect(try await search(index, "city:=york") == ["1", "3"])
        #expect(try await search(index, "-city:=York") == ["2"])
        for place in try await index.placeCounts() {
            #expect(try await search(index, place.searchToken).count == place.count, "\(place.displayLabel)")
        }
        #expect(try await search(index, "album:\"\(album)\"") == ["1", "2"])
        #expect(try await search(index, #require(ParsedSearchQuery.exactToken("album", album))) == ["1"])
        #expect(ParsedSearchQuery.exactToken("album", "\"\"") == nil)
    }

    @Test("Sorting by views ignores faves, and Flickr gets the closest sort it has")
    func viewsSort() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "faved", views: 3, faves: 1), Photo(id: "viewed", views: 50_000), Photo(id: "plain", views: 10),
        ])
        var filter = PhotoFilter()
        filter.sort = .viewsDesc
        let sorted = try await index.search(filter: filter).photos
        #expect(sorted.map(\.id) == ["viewed", "plain", "faved"])
        #expect(sorted.shuffled().sorted(by: .viewsDesc).map(\.id) == ["viewed", "plain", "faved"])
        #expect(filter.searchParameters()["sort"] == "interestingness-desc")
    }

    @Test("Dates known only to the month or year don't count as midnight or January")
    func approximateDates() {
        let taken = Photo.parseDateTaken("1974-01-01 00:00:00")
        let analysis = MetadataAnalyzer.analyze(photos: [
            Photo(id: "exact", dateTaken: Photo.parseDateTaken("2024-06-15 10:10:00")),
            Photo(id: "month", dateTaken: taken, dateTakenGranularity: 4),
            Photo(id: "year", dateTaken: taken, dateTakenGranularity: 6),
        ], exif: [:])
        #expect(analysis.byHour.filter { $0.count > 0 }.map(\.label) == ["10:00"])
        #expect(analysis.byMonth.filter { $0.count > 0 }.map(\.label) == ["Jan", "Jun"])
        #expect(analysis.byMonth.allSatisfy { $0.count <= 1 })
        #expect(analysis.byYear.map(\.count) == [2, 1])
    }

    @Test("An upload date range starts at midnight, not at the time it was picked")
    func uploadedFromCoversTheDay() async throws {
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_750_000_000))
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "early", dateUploaded: midnight.addingTimeInterval(3_600)),
            Photo(id: "before", dateUploaded: midnight.addingTimeInterval(-3_600)),
        ])
        var filter = PhotoFilter()
        filter.uploadedFrom = midnight.addingTimeInterval(15 * 3_600)
        filter.takenFrom = filter.uploadedFrom
        #expect(filter.searchParameters()["min_upload_date"] == String(Int(midnight.timeIntervalSince1970)))
        #expect(filter.searchParameters()["min_taken_date"]?.hasSuffix("00:00:00") == true)
        filter.takenFrom = nil
        #expect(try await index.search(filter: filter).photos.map(\.id) == ["early"])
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

        let album = Album(
            id: "alb1",
            title: "Paris Trip",
            photoCount: 1,
            videoCount: 0,
            primaryPhotoID: "p1",
            secret: "s1",
            server: "1"
        )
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

        // 1b. Combined include + multiple exclude terms (`-wedding -night`)
        f = PhotoFilter()
        f.text = "-wedding -harbour"
        let exclHits = try await index.search(scope: .all, filter: f)
        #expect(exclHits.photos.map(\.id) == ["p3"])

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

        // 7. Album membership lookup (single & batched) & persisted Vision reload
        let memberships = try await index.albumsContaining(photoID: "p1")
        #expect(memberships.map(\.id) == ["alb1"])
        let batchMemberships = try await index.albumsContaining(photoIDs: ["p1", "p2", "p3"])
        #expect(batchMemberships["p1"]?.map(\.id) == ["alb1"])
        #expect(batchMemberships["p2"] == nil)

        let loadedVision = try await index.loadVisionResults()
        #expect(loadedVision["p1"]?.analysis?.suggestedTitle == "Twilight Quay")
        #expect(loadedVision["p1"]?.model == "claude-opus-5")

        // 8. Popularity-sorted tag counts from photo_tags
        let tagCounts = try await index.tagCounts()
        #expect(tagCounts.count == 5)

        // 9. includeTotal: false skips count query and still returns accurate results
        let noCountResult = try await index.search(scope: .all, filter: PhotoFilter(), limit: 2, offset: 0, includeTotal: false)
        #expect(noCountResult.photos.count == 2)
        #expect(noCountResult.total == 2)
    }

    @Test("Query plans use rowid FTS5, composite sort indexes, photo_tags, and title_norm range index")
    func explainQueryPlans() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(samplePhotos())
        #expect(try await index.schemaVersionValue() == 7)

        // 1. FTS5 search joins on INTEGER PRIMARY KEY (rowid=?) instead of scanning photo_id
        var ftsFilter = PhotoFilter()
        ftsFilter.text = "harbour"
        let ftsPlan = try await index.explainSearchPlan(scope: .all, filter: ftsFilter)
        let ftsJoined = ftsPlan.joined(separator: "\n")
        #expect(ftsJoined.contains("VIRTUAL TABLE INDEX"))
        #expect(ftsJoined.contains("INTEGER PRIMARY KEY (rowid=?)"))

        // 2. FTS5 delete uses rowid lookup (`VIRTUAL TABLE INDEX 0:=`), never O(N) scan
        let delPlan = try await index.explainQueryPlan(
            "DELETE FROM photos_fts WHERE rowid = (SELECT rowid FROM photos WHERE id = ?);",
            textBindings: ["p1"]
        )
        #expect(delPlan.joined(separator: "\n").contains("VIRTUAL TABLE INDEX 0:="))

        // 3. Default upload-date sort uses idx_photos_uploaded_id with NO temp B-tree
        let defaultPlan = try await index.explainSearchPlan(scope: .all, filter: PhotoFilter())
        let defaultJoined = defaultPlan.joined(separator: "\n")
        #expect(defaultJoined.contains("idx_photos_uploaded_id"))
        #expect(!defaultJoined.contains("USE TEMP B-TREE FOR ORDER BY"))

        // 4. Capture-date DESC sort uses idx_photos_taken_id with NO temp B-tree
        var takenFilter = PhotoFilter()
        takenFilter.sort = .dateTakenDesc
        let takenPlan = try await index.explainSearchPlan(scope: .all, filter: takenFilter)
        let takenJoined = takenPlan.joined(separator: "\n")
        #expect(takenJoined.contains("idx_photos_taken_id"))
        #expect(!takenJoined.contains("USE TEMP B-TREE FOR ORDER BY"))

        // 5. Tag filter uses indexed photo_tags covering index
        var tagFilter = PhotoFilter()
        tagFilter.text = "tag:street"
        let tagPlan = try await index.explainSearchPlan(scope: .all, filter: tagFilter)
        #expect(tagPlan.joined(separator: "\n").contains("photo_tags"))

        // 6. title_norm range scan uses idx_photos_title_norm
        let dupPlan = try await index.explainQueryPlan(
            "SELECT id FROM photos WHERE title_norm >= ? AND title_norm < ? LIMIT 12;",
            textBindings: ["harbour", "harbous"]
        )
        #expect(dupPlan.joined(separator: "\n").contains("idx_photos_title_norm"))

        // 7. NULL date_taken sorts last in both DESC and ASC
        try await index.upsertPhotos([Photo(id: "p_nodate", title: "Undated", dateTaken: nil)])
        var ascFilter = PhotoFilter()
        ascFilter.sort = .dateTakenAsc
        let ascIDs = try await index.search(scope: .all, filter: ascFilter).photos.map(\.id)
        #expect(ascIDs.last == "p_nodate")
        let descIDs = try await index.search(scope: .all, filter: takenFilter).photos.map(\.id)
        #expect(descIDs.last == "p_nodate")
    }

    @Test("An emoji in a search doesn't hide what the words match")
    func searchesWithEmoji() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([Photo(id: "1", title: "Trip \u{2764}\u{FE0F}"), Photo(id: "2", title: "Home")])
        var filter = PhotoFilter()
        filter.text = "\u{2764}\u{FE0F} trip"
        #expect(try await index.search(scope: .all, filter: filter).photos.map(\.id) == ["1"])
    }

    @Test("Migrates an existing schema v3 database on disk to v4, backfilling FTS5 rowid, photo_tags, title_norm, and exif_checked")
    func migratesV3DatabaseToV4() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-v3-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("library.sqlite")

        // Build a real schema v3 database using raw SQLite3 APIs.
        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let db = try #require(rawDB)
        let v3SQL = """
            CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE photos (
                id TEXT PRIMARY KEY,
                owner_id TEXT NOT NULL DEFAULT '',
                secret TEXT NOT NULL DEFAULT '',
                server TEXT NOT NULL DEFAULT '',
                farm INTEGER NOT NULL DEFAULT 0,
                title TEXT NOT NULL DEFAULT '',
                description TEXT NOT NULL DEFAULT '',
                is_public INTEGER NOT NULL DEFAULT 1,
                is_friend INTEGER NOT NULL DEFAULT 0,
                is_family INTEGER NOT NULL DEFAULT 0,
                tags_json TEXT NOT NULL DEFAULT '[]',
                tags_text TEXT NOT NULL DEFAULT '',
                tag_count INTEGER NOT NULL DEFAULT 0,
                views INTEGER NOT NULL DEFAULT 0,
                faves INTEGER NOT NULL DEFAULT 0,
                comments INTEGER NOT NULL DEFAULT 0,
                license TEXT NOT NULL DEFAULT '',
                media TEXT NOT NULL DEFAULT 'photo',
                date_taken REAL,
                date_taken_year INTEGER,
                date_uploaded REAL,
                latitude REAL,
                longitude REAL,
                has_geo INTEGER NOT NULL DEFAULT 0,
                original_secret TEXT,
                original_format TEXT,
                original_width INTEGER,
                original_height INTEGER,
                urls_json TEXT NOT NULL DEFAULT '{}',
                exif_camera TEXT NOT NULL DEFAULT '',
                exif_lens TEXT NOT NULL DEFAULT '',
                exif_focal REAL,
                exif_aperture REAL,
                exif_iso INTEGER,
                exif_has INTEGER NOT NULL DEFAULT 0,
                vision_summary TEXT NOT NULL DEFAULT '',
                vision_title TEXT NOT NULL DEFAULT '',
                vision_tags_json TEXT NOT NULL DEFAULT '[]',
                vision_subjects_json TEXT NOT NULL DEFAULT '[]',
                vision_quality TEXT NOT NULL DEFAULT '',
                vision_notes TEXT NOT NULL DEFAULT '',
                vision_model TEXT NOT NULL DEFAULT '',
                vision_input_tokens INTEGER NOT NULL DEFAULT 0,
                vision_output_tokens INTEGER NOT NULL DEFAULT 0,
                vision_has INTEGER NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL DEFAULT 0,
                place_name TEXT NOT NULL DEFAULT '',
                place_city TEXT NOT NULL DEFAULT '',
                place_region TEXT NOT NULL DEFAULT '',
                place_country TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE albums (
                id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', description TEXT NOT NULL DEFAULT '',
                photo_count INTEGER NOT NULL DEFAULT 0, video_count INTEGER NOT NULL DEFAULT 0,
                primary_photo_id TEXT NOT NULL DEFAULT '', secret TEXT NOT NULL DEFAULT '',
                server TEXT NOT NULL DEFAULT '', sort_order INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE album_photos (
                album_id TEXT NOT NULL, photo_id TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (album_id, photo_id), FOREIGN KEY (album_id) REFERENCES albums(id) ON DELETE CASCADE
            );
            CREATE TABLE photo_embeddings (
                photo_id TEXT PRIMARY KEY, revision INTEGER NOT NULL DEFAULT 2, dims INTEGER NOT NULL,
                vector BLOB NOT NULL, updated_at REAL NOT NULL DEFAULT 0
            );
            CREATE VIRTUAL TABLE photos_fts USING fts5(
                photo_id UNINDEXED, title, description, tags, exif_camera, exif_lens, vision_text,
                tokenize='unicode61 remove_diacritics 2'
            );
            INSERT INTO photos (id, title, description, tags_json, tags_text, tag_count, exif_camera, exif_has)
            VALUES ('legacy-1', 'IMG_2048.JPG', 'Sunset on the canal', '["New York","Café"]', 'New York Café', 2, 'Nikon Z 7', 1);
            INSERT INTO photos (id, title, description, tags_json, tags_text, tag_count, exif_has)
            VALUES ('legacy-2', 'No Exif Shot', '', '["canal"]', 'canal', 1, 0);
            INSERT INTO photos_fts (photo_id, title, description, tags, exif_camera, exif_lens, vision_text)
            VALUES ('legacy-1', 'IMG_2048.JPG', 'Sunset on the canal', 'New York Café', 'Nikon Z 7', '', '');
            UPDATE photos SET vision_has = 1, vision_summary = 'Paid for' WHERE id = 'legacy-1';
            PRAGMA user_version = 3;
        """
        #expect(sqlite3_exec(db, v3SQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close_v2(db)

        // Open with LibraryIndex -> triggers transactional v3 -> v4 migration.
        let index = LibraryIndex(fileURL: dbURL)
        #expect(try await index.schemaVersionValue() == 7)

        #expect(try await index.loadVisionResults().mapValues { $0.analysis?.summary } == ["legacy-1": "Paid for"])

        // 1. Rebuilt rowid FTS5 finds both migrated photos with prefix & diacritic matching
        var f = PhotoFilter()
        f.text = "cana"
        #expect(Set(try await index.search(scope: .all, filter: f).photos.map(\.id)) == ["legacy-1", "legacy-2"])
        f.text = "suns"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["legacy-1"])

        // 2. Backfilled photo_tags supports exact multi-word, Unicode, and >500 chunked tag lookups
        let nyHits = try await index.photos(withAnyTag: ["new york"])
        #expect(nyHits.map(\.id) == ["legacy-1"])
        #expect(try await index.photos(withAnyTag: ["newyork"]).map(\.id) == ["legacy-1"])
        let cafeHits = try await index.photos(withAnyTag: ["café"])
        #expect(cafeHits.map(\.id) == ["legacy-1"])
        let largeTagQuery = (0..<600).map { "synthetic_\($0)" } + ["café"]
        let chunkedTagHits = try await index.photos(withAnyTag: largeTagQuery)
        #expect(chunkedTagHits.map(\.id) == ["legacy-1"])
        #expect(Set(try await index.tagCounts().map(\.tag)) == ["New York", "Café", "canal"])

        // 3. Backfilled exif_checked marks legacy-1 checked and legacy-2 unchecked
        #expect(try await index.exifCheckedPhotoIDs() == ["legacy-1"])
        #expect(try await index.uncheckedExifPhotoIDs() == ["legacy-2"])

        // 4. Backfilled title_norm finds duplicate for IMG_2048_copy.jpg via indexed range query
        let dupMatches = try await index.findPotentialUploadDuplicates(for: [
            LocalUploadFingerprint(url: tempDir.appendingPathComponent("IMG_2048_copy.jpg"), titleStem: "IMG_2048_copy"),
        ])
        #expect(dupMatches.values.first?.first?.photo.id == "legacy-1")

        // 5. File permissions hardened to 0o600 on sqlite, -wal, -shm and 0o700 on directory
        let fm = FileManager.default
        let dirPerms = (try fm.attributesOfItem(atPath: tempDir.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirPerms == 0o700)
        let dbPerms = (try fm.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(dbPerms == 0o600)
        for suffix in ["-wal", "-shm"] {
            let path = dbURL.path + suffix
            if fm.fileExists(atPath: path) {
                let perms = (try fm.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
                #expect(perms == 0o600)
            }
        }

        // 6. clear() wipes all tables including photo_tags & photo_exif and preserves 0o600 permissions
        try await index.saveExifEntries([ExifEntry(tag: "ISO", raw: "100")], for: "legacy-1")
        try await index.clear()
        #expect(try await index.stats().photoCount == 0)
        #expect(try await index.tagCounts().isEmpty)
        #expect(try await index.exifEntryCount() == 0)
        let postClearPerms = (try fm.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(postClearPerms == 0o600)
    }

    @Test("Field-level write-through updates preserve unrelated columns and keep FTS5, photo_tags, and places in sync")
    func fieldLevelUpdatesAndBatchOperations() async throws {
        let index = LibraryIndex(inMemory: true)
        let originalDateTaken = try #require(Photo.parseDateTaken("2024-05-01 10:00:00"))
        let originalUpload = Date(timeIntervalSince1970: 1_714_600_000)

        let p1 = Photo(
            id: "f1",
            title: "Original Title",
            description: "Original Description",
            isPublic: true,
            isFriend: false,
            isFamily: false,
            tags: ["oldtag"],
            license: "0",
            dateTaken: originalDateTaken,
            dateUploaded: originalUpload,
            latitude: 35.0116,
            longitude: 135.7681
        )
        try await index.upsertPhotos([p1])
        try await index.updateExif(["f1": [ExifEntry(tag: "Make", raw: "Leica"), ExifEntry(tag: "Model", raw: "M11")]])
        try await index.updatePlaces(["f1": PlaceInfo(city: "Kyoto", country: "Japan")])

        // 1. updatePhotoMeta updates title, title_norm, description, and FTS5 without wiping EXIF or tags
        try await index.updatePhotoMeta(photoID: "f1", title: "Harbour_Glow.jpg", description: "Golden hour reflections")
        let afterMeta = try #require(try await index.photo(id: "f1"))
        #expect(afterMeta.title == "Harbour_Glow.jpg")
        #expect(afterMeta.description == "Golden hour reflections")
        #expect(afterMeta.tags == ["oldtag"])
        var f = PhotoFilter()
        f.text = "reflections camera:leica"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["f1"])

        // 2. updatePhotoTags updates tags, photo_tags, and FTS5 cleanly
        try await index.updatePhotoTags(photoID: "f1", tags: ["new york", "twilight"])
        #expect(try await index.photos(withAnyTag: ["oldtag"]).isEmpty)
        #expect(try await index.photos(withAnyTag: ["new york"]).map(\.id) == ["f1"])
        #expect(try await index.tagCounts().map(\.tag) == ["new york", "twilight"])

        // 3. updatePhotoVisibility
        try await index.updatePhotoVisibility(photoID: "f1", isPublic: false, isFriend: true, isFamily: true)
        let afterVis = try #require(try await index.photo(id: "f1"))
        #expect(afterVis.isPublic == false)
        #expect(afterVis.isFriend == true)
        #expect(afterVis.isFamily == true)

        // 4. updatePhotoDates updates dateTaken while preserving dateUploaded when nil
        let shiftedTaken = try #require(Photo.parseDateTaken("2025-07-04 18:00:00"))
        try await index.updatePhotoDates(photoID: "f1", dateTaken: shiftedTaken, dateUploaded: nil)
        let afterDates = try #require(try await index.photo(id: "f1"))
        #expect(afterDates.dateTaken == shiftedTaken)
        #expect(afterDates.dateUploaded == originalUpload)
        f = PhotoFilter()
        f.text = "year:2025"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["f1"])

        // 5. updatePhotoLicense
        try await index.updatePhotoLicense(photoID: "f1", license: "4")
        #expect(try await index.photo(id: "f1")?.license == "4")

        // 6. updatePhotoLocation: moving far away invalidates cached place; removing clears has_geo
        try await index.updatePhotoLocation(photoID: "f1", latitude: 48.8566, longitude: 2.3522)
        #expect(try await index.placeInfo(for: "f1") == nil)
        let pins = try await index.geotaggedMapPins()
        #expect(pins.count == 1)
        #expect(pins[0].id == "f1")
        #expect(pins[0].coordinate == GeoCoordinate(latitude: 48.8566, longitude: 2.3522))

        try await index.updatePhotoLocation(photoID: "f1", latitude: nil, longitude: nil)
        #expect(try await index.photo(id: "f1")?.hasLocation == false)
        #expect(try await index.geotaggedMapPins().isEmpty)

        // 7. saveVisionResults batches multiple photos atomically
        let p2 = Photo(id: "f2", title: "Second")
        try await index.upsertPhotos([p2])
        try await index.saveVisionResults([
            VisionResult(
                photo: p1,
                analysis: VisionAnalysis(summary: "Blue sailboat on calm sea", suggestedTitle: "Calm Sea", suggestedTags: ["boat"], subjects: ["sailboat"], quality: "Crisp", notes: ""),
                model: "test-model", inputTokens: 100, outputTokens: 20
            ),
            VisionResult(
                photo: p2,
                analysis: VisionAnalysis(summary: "Snowy alpine peak", suggestedTitle: "Alpine Peak", suggestedTags: ["snow"], subjects: ["peak"], quality: "Sharp", notes: ""),
                model: "test-model", inputTokens: 100, outputTokens: 20
            ),
        ])
        #expect(try await index.stats().visionIndexedCount == 2)
        f = PhotoFilter()
        f.text = "sailboat"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["f1"])
    }

    @Test("Parameterized addPhoto resists SQL injection, NUL bytes round-trip safely, and non-finite embeddings are rejected")
    func sqliteSecurityAndIntegrityGuards() async throws {
        let index = LibraryIndex(inMemory: true)
        let trickyAlbumID = "alb'1\"); DELETE FROM photos; --"
        let album = Album(id: trickyAlbumID, title: "Tricky Album")
        let photo = Photo(id: "sec1", title: "Safe\0Title", description: "Line\0Two", tags: ["safe"])
        try await index.upsertPhotos([photo])
        try await index.replaceAlbums([album])

        try await index.addPhoto("sec1", toAlbum: trickyAlbumID)
        try await index.addPhoto("sec2", toAlbum: trickyAlbumID)

        // Photo table intact, both items added sequentially with positions 0 and 1.
        #expect(try await index.stats().photoCount == 1)
        #expect(try await index.photoIDs(inAlbum: trickyAlbumID) == ["sec1", "sec2"])

        // Embedded NUL byte preserved via explicit UTF-8 byte length binding & reading.
        let reloaded = try #require(try await index.photo(id: "sec1"))
        #expect(reloaded.title == "Safe\0Title")
        #expect(reloaded.description == "Line\0Two")

        // FTS5 search with NUL byte in term does not error.
        var f = PhotoFilter()
        f.text = "sa\0fe"
        _ = try await index.search(scope: .all, filter: f)

        // Non-finite embedding vectors (NaN / Inf) are never persisted or loaded.
        try await index.saveEmbeddings([
            "sec1": VisualFeatureExtractor.Embedding(revision: 2, vector: [0.5, .nan, 0.2]),
            "sec2": VisualFeatureExtractor.Embedding(revision: 2, vector: [0.6, 0.8]),
        ])
        let loadedEmb = try await index.loadEmbeddings(for: ["sec1", "sec2"])
        #expect(loadedEmb["sec1"] == nil)
        #expect(loadedEmb["sec2"] == [0.6, 0.8])
    }

    @Test("ExifCache migrates legacy exif-cache.json into SQLite photo_exif, deletes legacy file, and enforces 0o600 in standalone mode")
    func exifCacheSQLiteMigrationAndPermissions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-exif-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("library.sqlite")
        let legacyJSON = tempDir.appendingPathComponent("exif-cache.json")

        // Seed legacy exif-cache.json with one real EXIF entry and one empty (hidden EXIF) entry.
        let legacyPayload: [String: [ExifEntry]] = [
            "p1": [
                ExifEntry(tag: "Make", raw: "FUJIFILM"),
                ExifEntry(tag: "Model", raw: "X-T5"),
                ExifEntry(tag: "ISO", raw: "800"),
            ],
            "p2": [],
        ]
        try JSONEncoder().encode(legacyPayload).write(to: legacyJSON)
        #expect(FileManager.default.fileExists(atPath: legacyJSON.path))

        let index = LibraryIndex(fileURL: dbURL)
        try await index.upsertPhotos([
            Photo(id: "p1", title: "Fuji Shot"),
            Photo(id: "p2", title: "Hidden Exif Shot"),
            Photo(id: "p3", title: "Unfetched Shot"),
        ])

        let cache = ExifCache(libraryIndex: index, legacyFileURL: legacyJSON)

        // First access migrates legacy JSON into SQLite and removes the legacy JSON file.
        let p1Exif = await cache.cached("p1")
        #expect(p1Exif?.count == 3)
        #expect(await cache.cached("p2") == [])
        #expect(await cache.cached("p3") == nil)
        #expect(await cache.count == 2)
        #expect(!FileManager.default.fileExists(atPath: legacyJSON.path))

        // SQLite photos table + FTS5 + exif_checked were updated atomically during migration.
        #expect(try await index.exifCheckedPhotoIDs() == ["p1", "p2"])
        #expect(try await index.uncheckedExifPhotoIDs() == ["p3"])
        var f = PhotoFilter()
        f.text = "camera:fujifilm iso:800"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["p1"])

        // clear() wipes photo_exif and resets exif_checked + FTS5
        await cache.clear()
        #expect(await cache.count == 0)
        #expect(try await index.exifCheckedPhotoIDs().isEmpty)
        #expect(try await index.search(scope: .all, filter: f).photos.isEmpty)

        // Standalone JSON mode enforces 0o600 file permissions via SecureFileIO
        let standaloneURL = tempDir.appendingPathComponent("standalone/exif.json")
        let standalone = ExifCache(fileURL: standaloneURL)
        await standalone.store([ExifEntry(tag: "ISO", raw: "200")], for: "s1")
        await standalone.save()
        let perms = (try FileManager.default.attributesOfItem(atPath: standaloneURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }

    @Test("LibrarySyncer runs full sync, incremental recentlyUpdated sync, tracks lastSyncHadChanges, avoids PERF-2 EXIF rewrite loop, caps pages, and wipes on account switch")
    func fullAndIncrementalSync() async throws {
        let stage = Mutex(1)
        let myPhotosPageCalls = Mutex<[Int]>([])
        let session = SyncMockURLProtocol.makeSession { request in
            let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
            let method = query["method"] ?? ""
            let page = Int(query["page"] ?? "1") ?? 1
            let currentStage = stage.withLock { $0 }
            let body: String

            switch method {
            case "flickr.photosets.getList":
                body = #"{"stat":"ok","photosets":{"page":1,"pages":1,"photoset":[{"id":"a1","title":{"_content":"Trip"},"photos":1,"videos":0,"primary":"10","secret":"s","server":"1"}]}}"#
            case "flickr.people.getPhotos":
                myPhotosPageCalls.withLock { $0.append(page) }
                if currentStage == 4 {
                    // Simulate adversarial remote server claiming 1,000,000,000 pages with empty page 2!
                    if page == 1 {
                        body = #"{"stat":"ok","photos":{"page":1,"pages":1000000000,"total":1,"photo":[{"id":"99","owner":"99@N00","secret":"s","server":"1","title":"Other Account","tags":"other","views":"1"}]}}"#
                    } else {
                        body = #"{"stat":"ok","photos":{"page":2,"pages":1000000000,"total":1,"photo":[]}}"#
                    }
                } else {
                    body = #"{"stat":"ok","photos":{"page":1,"pages":1,"total":2,"photo":[{"id":"10","owner":"42@N00","secret":"s","server":"1","title":"Beach","tags":"ocean","views":"50"},{"id":"20","owner":"42@N00","secret":"s","server":"1","title":"Mountain","tags":"hike","views":"10"}]}}"#
                }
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
        let exifCache = ExifCache(libraryIndex: index)
        // Seed one real EXIF and one empty EXIF to verify PERF-2 does not trigger infinite re-indexing!
        await exifCache.store([ExifEntry(tag: "ISO", raw: "400")], for: "10")
        await exifCache.store([], for: "20")

        // Stage 1: full sync
        let stats1 = try await LibrarySyncer.sync(client: client, index: index, exifCache: exifCache) { _ in }
        #expect(stats1.photoCount == 2)
        #expect(stats1.albumCount == 1)
        #expect(stats1.lastFullSync != nil)
        #expect(stats1.lastSyncHadChanges == true)
        #expect(stats1.exifIndexedCount == 1)
        #expect(try await index.exifCheckedPhotoIDs() == ["10", "20"])

        // Stage 2: incremental sync via recentlyUpdated picks up photo 30 -> lastSyncHadChanges == true
        stage.withLock { $0 = 2 }
        let stats2 = try await LibrarySyncer.sync(client: client, index: index, exifCache: exifCache) { _ in }
        #expect(stats2.photoCount == 3)
        #expect(stats2.lastSyncHadChanges == true)

        var filter = PhotoFilter()
        filter.text = "fresh"
        let freshHit = try await index.search(scope: .all, filter: filter)
        #expect(freshHit.photos.map(\.id) == ["30"])

        // Stage 3: no-op incremental sync (0 updates, unchanged albums, photo 20 already marked exif_checked=1)
        stage.withLock { $0 = 3 }
        let stats3 = try await LibrarySyncer.sync(client: client, index: index, exifCache: exifCache) { _ in }
        #expect(stats3.photoCount == 3)
        #expect(stats3.lastSyncHadChanges == false)

        // Stage 4: account switch wipes both LibraryIndex and ExifCache, and stops early on empty page despite pages=1e9!
        stage.withLock { $0 = 4 }
        myPhotosPageCalls.withLock { $0.removeAll() }
        let otherClient = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t2", secret: "ts2", userID: "99@N00", username: "alex", fullName: "Alex"),
            permission: .read,
            session: session
        )
        let stats4 = try await LibrarySyncer.sync(client: otherClient, index: index, exifCache: exifCache) { _ in }
        #expect(stats4.userID == "99@N00")
        #expect(stats4.photoCount == 1)
        #expect(await exifCache.count == 0)
        // Stopped early upon hitting empty page (far fewer than maxRemotePages = 10,000!).
        let callsMade = myPhotosPageCalls.withLock { $0.count }
        #expect(callsMade <= 5)
    }

    @Test("Flag filters page through a composite index instead of sorting the library")
    func flagFiltersAvoidTempSort() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(samplePhotos())

        func plan(_ text: String, sort: PhotoFilter.Sort? = nil) async throws -> String {
            var filter = PhotoFilter()
            filter.text = text
            filter.sort = sort
            return try await index.explainSearchPlan(scope: .all, filter: filter).joined(separator: "\n")
        }
        for text in ["is:public", "is:geotagged", "is:ungeotagged", "is:photo"] {
            let result = try await plan(text)
            #expect(!result.contains("USE TEMP B-TREE"), "\(text): \(result)")
        }
        let geoByCapture = try await plan("is:geotagged", sort: .dateTakenDesc)
        #expect(!geoByCapture.contains("USE TEMP B-TREE"), "\(geoByCapture)")
    }

    @Test("Punctuation inside a search does not hide every result")
    func searchIgnoresBarePunctuation() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "1", title: "Black & White"),
            Photo(id: "2", title: "Color"),
        ])
        func ids(_ text: String) async throws -> [String] {
            var filter = PhotoFilter()
            filter.text = text
            return try await index.search(scope: .all, filter: filter).photos.map(\.id)
        }
        #expect(try await ids("Black & White") == ["1"])
        #expect(try await ids("black - white") == ["1"])
        #expect(try await ids("&").isEmpty)
    }

    @Test("A blank page mid-listing fails the full sync without pruning or completing it")
    func fullSyncRejectsTruncatedListing() async throws {
        let truncated = Mutex(false)
        let session = SyncMockURLProtocol.makeSession { request in
            let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
            let page = Int(query["page"] ?? "1") ?? 1
            let body: String
            switch query["method"] ?? "" {
            case "flickr.photosets.getList":
                body = #"{"stat":"ok","photosets":{"page":1,"pages":1,"photoset":[]}}"#
            case "flickr.people.getPhotos":
                let photo = truncated.withLock { $0 } && page == 2 ? "" : #"{"id":"\#(page)","owner":"42@N00","secret":"s","server":"1","title":"P"}"#
                body = #"{"stat":"ok","photos":{"page":\#(page),"pages":4,"total":4,"photo":[\#(photo)]}}"#
            default:
                body = #"{"stat":"ok"}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let client = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "42@N00", username: "u", fullName: "U"),
            session: session
        )
        let index = LibraryIndex(inMemory: true)
        let complete = try await LibrarySyncer.sync(client: client, index: index, forceFull: true) { _ in }
        #expect(complete.photoCount == 4)

        truncated.withLock { $0 = true }
        await #expect(throws: FlickrError.self) {
            _ = try await LibrarySyncer.sync(client: client, index: index, forceFull: true) { _ in }
        }
        let after = try await index.stats()
        #expect(after.photoCount == 4)
        #expect(after.lastFullSync == complete.lastFullSync)
    }

    @Test("Pruning keeps rows written after the sync began")
    func pruningKeepsRowsWrittenDuringSync() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([Photo(id: "1", title: "Old")])
        let started = Date()
        try await Task.sleep(for: .milliseconds(5))
        try await index.upsertPhotos([Photo(id: "2", title: "Uploaded mid-sync")])
        try await index.deletePhotosNotIn([], lastWrittenBefore: started)
        #expect(try await index.stats().photoCount == 1)
        #expect(try await index.photo(id: "2") != nil)
    }

    @Test("Tag edits are sent as deltas and never flatten the owner's raw spellings")
    func tagEditsPreserveRawTags() async throws {
        #expect(BulkMetadata.normalizedTag("New York, NY!") == "newyorkny")
        #expect(BulkMetadata.updatedRawTags(existing: ["New York", "Sunset"], adding: ["night"], removing: ["sunset"]) == ["New York", "night"])
        #expect(BulkMetadata.updatedRawTags(existing: ["New York"], adding: ["newyork"], removing: ["beach"]) == nil)

        let calls = Mutex<[(method: String, tags: String)]>([])
        let session = SyncMockURLProtocol.makeSession { request in
            var raw = request.url?.query ?? ""
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 { data.append(contentsOf: buffer[..<read]) }
                raw = String(decoding: data, as: UTF8.self)
            }
            let query = OAuth1.parseFormEncoded(raw)
            calls.withLock { $0.append((query["method"] ?? "", query["tags"] ?? "")) }
            let body = #"{"stat":"ok","photo":{"id":"1","tags":{"tag":[{"id":"a","raw":"New York","_content":"newyork"},{"id":"b","raw":"Beaches","_content":"beaches"}]}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let client = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "42@N00", username: "u", fullName: "U"),
            permission: .write,
            session: session
        )
        try await client.updateTags(photoID: "1", adding: ["golden hour"], removing: [])
        try await client.updateTags(photoID: "1", adding: ["beach"], removing: ["beaches"])
        let seen = calls.withLock { $0 }
        #expect(seen.map(\.method) == ["flickr.photos.addTags", "flickr.photos.getInfo", "flickr.photos.setTags"])
        #expect(seen.first?.tags == "\"golden hour\"")
        #expect(seen.last?.tags == "\"New York\" beach")
    }
}
