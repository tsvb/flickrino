import Foundation
import Synchronization
import Testing
@testable import FlickrKit

private final class GeoMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeoMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Geo-Mock": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Geo-Mock"),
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

private func readGeoFormBody(of request: URLRequest) -> [String: String] {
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

@Suite("Batch Geotagging, GPX Matching, and Reverse-Geocoded Place Search")
struct GeoAndGPXTests {
    private let creds = FlickrAppCredentials(key: "test-key", secret: "test-secret")
    private let token = FlickrAccessToken(
        token: "tok", secret: "sec", userID: "42@N00", username: "tim", fullName: "Tim"
    )

    @Test("FlickrClient.setLocation and removeLocation send expected POST parameters and enforce write scope")
    func geoWriteAPIs() async throws {
        let captured = Mutex<[String: String]>([:])
        let session = GeoMockURLProtocol.makeSession { request in
            captured.withLock { $0 = readGeoFormBody(of: request) }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }

        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)
        try await client.setLocation(photoID: "777", latitude: 35.011636, longitude: 135.768029, accuracy: 20)
        let setParams = captured.withLock { $0 }
        #expect(setParams["method"] == "flickr.photos.geo.setLocation")
        #expect(setParams["photo_id"] == "777")
        #expect(setParams["lat"] == "35.011636")
        #expect(setParams["lon"] == "135.768029")
        #expect(setParams["accuracy"] == "16") // clamped to Flickr max 16

        try await client.removeLocation(photoID: "777")
        let rmParams = captured.withLock { $0 }
        #expect(rmParams["method"] == "flickr.photos.geo.removeLocation")
        #expect(rmParams["photo_id"] == "777")

        let readOnly = FlickrClient(app: creds, token: token, permission: .read, session: session)
        do {
            try await readOnly.setLocation(photoID: "777", latitude: 10, longitude: 20)
            Issue.record("expected permissionRequired(.write)")
        } catch FlickrError.permissionRequired(.write) {
            // Expected
        }
    }

    @Test("GPXParser parses GPX 1.1 tracks, sorts chronologically, and rejects empty or invalid XML")
    func gpxParsing() throws {
        let gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Test">
          <trk>
            <name>Kyoto Walk</name>
            <trkseg>
              <trkpt lat="35.0200" lon="135.7800">
                <ele>55.2</ele>
                <time>2024-06-15T01:20:00.500Z</time>
              </trkpt>
              <trkpt lat="35.0000" lon="135.7600">
                <ele>42.0</ele>
                <time>2024-06-15T01:00:00Z</time>
              </trkpt>
              <trkpt lat="35.0100" lon="135.7700">
                <!-- Missing timestamp should be ignored -->
              </trkpt>
            </trkseg>
          </trk>
        </gpx>
        """
        let track = try GPXParser.parse(data: Data(gpx.utf8))
        #expect(track.name == "Kyoto Walk")
        #expect(track.points.count == 2)
        #expect(track.points[0].latitude == 35.0000)
        #expect(track.points[1].latitude == 35.0200)
        #expect(track.points[0].elevation == 42.0)

        let noTimes = """
        <?xml version="1.0"?><gpx><trk><trkseg><trkpt lat="1" lon="2"/></trkseg></trk></gpx>
        """
        #expect(throws: GPXError.noTimestampedPoints) {
            _ = try GPXParser.parse(data: Data(noTimes.utf8))
        }

        #expect(throws: GPXError.invalidXML) {
            _ = try GPXParser.parse(data: Data("<gpx><broken".utf8))
        }
    }

    @Test("GPXMatcher interpolates coordinates with camera UTC offset, skips existing/undated, and auto-detects timezone")
    func gpxMatchingAndOffsetSuggestion() throws {
        // Track recorded in UTC between 01:00:00Z and 01:20:00Z (10:00 - 10:20 JST / UTC+9)
        let t0 = try #require(GPXParser.parseISO8601("2024-06-15T01:00:00Z"))
        let t1 = try #require(GPXParser.parseISO8601("2024-06-15T01:20:00Z"))
        let track = GPXTrack(name: "Kyoto", points: [
            GPXTrackPoint(latitude: 35.0000, longitude: 135.7600, timestamp: t0),
            GPXTrackPoint(latitude: 35.0200, longitude: 135.7800, timestamp: t1),
        ])

        // Camera clock was set to JST (UTC+9): midpoint 10:10:00 local == 01:10:00 UTC
        let photos = [
            Photo(id: "mid", dateTaken: Photo.parseDateTaken("2024-06-15 10:10:00")),
            Photo(id: "already-geo", dateTaken: Photo.parseDateTaken("2024-06-15 10:05:00"), latitude: 1.0, longitude: 2.0),
            Photo(id: "undated", dateTaken: nil),
            Photo(id: "sometime in June", dateTaken: Photo.parseDateTaken("2024-06-15 10:10:00"), dateTakenGranularity: 4),
            Photo(id: "late", dateTaken: Photo.parseDateTaken("2024-06-15 16:00:00")),
        ]

        // Auto-detect camera offset even if preferred local TZ is UTC-5 (-18000s)
        let suggested = GPXMatcher.suggestCameraUTCOffset(
            for: photos,
            track: track,
            preferredOffsetSeconds: -5 * 3600
        )
        // The photo also fits UTC+9:30 and UTC+8:45, 30 and 15 minutes away, so someone has to check.
        #expect(suggested == .init(offsetSeconds: 9 * 3600, isAmbiguous: true))

        let summary = GPXMatcher.match(
            photos: photos,
            track: track,
            cameraUTCOffsetSeconds: 9 * 3600,
            maxGapSeconds: 1800,
            overwriteExisting: false
        )
        #expect(summary.matches.count == 1)
        #expect(summary.skippedAlreadyGeotagged == 1)
        #expect(summary.skippedNoDate == 2)
        #expect(summary.unmatchedOutOfRange == 1)

        let match = try #require(summary.matches.first)
        #expect(match.photo.id == "mid")
        #expect(match.interpolated == true)
        #expect(abs(match.coordinate.latitude - 35.0100) < 0.00001)
        #expect(abs(match.coordinate.longitude - 135.7700) < 0.00001)

        // Overwrite enabled includes already-geotagged photo
        let overwriteSummary = GPXMatcher.match(
            photos: photos,
            track: track,
            cameraUTCOffsetSeconds: 9 * 3600,
            maxGapSeconds: 1800,
            overwriteExisting: true
        )
        #expect(overwriteSummary.matches.count == 2)
        #expect(overwriteSummary.skippedAlreadyGeotagged == 0)
    }

    @Test("LibraryIndex stores reverse-geocoded places, supports place/city/country search, and clears stale places on move")
    func placeIndexingSearchAndInvalidation() async throws {
        let index = LibraryIndex(inMemory: true)
        let kyoto = Photo(id: "k1", title: "Torii", latitude: 34.9671, longitude: 135.7727)
        let paris = Photo(id: "p1", title: "Seine", latitude: 48.8566, longitude: 2.3522)
        let studio = Photo(id: "s1", title: "Studio")
        try await index.upsertPhotos([kyoto, paris, studio])

        // Initially both geotagged photos need reverse geocoding
        let pending = try await index.photosNeedingReverseGeocode()
        #expect(Set(pending.map(\.id)) == ["k1", "p1"])

        let ungeo = try await index.ungeotaggedPhotos()
        #expect(ungeo.map(\.id) == ["s1"])

        try await index.updatePlaces([
            "k1": PlaceInfo(name: "Fushimi Inari", city: "Kyoto", region: "Kyoto", country: "Japan"),
            "p1": PlaceInfo(name: "Île de la Cité", city: "Paris", region: "Île-de-France", country: "France"),
        ])

        let stats = try await index.stats()
        #expect(stats.geotaggedCount == 2)
        #expect(stats.placeIndexedCount == 2)
        #expect(try await index.photosNeedingReverseGeocode().isEmpty)

        let counts = try await index.placeCounts()
        #expect(counts.count == 2)
        #expect(Set(counts.map(\.displayLabel)) == ["Kyoto, Japan", "Paris, France"])

        // Structured place:, city:, country:, and negation queries
        var f = PhotoFilter()
        f.text = "place:kyoto"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["k1"])

        f.text = "country:japan"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["k1"])

        f.text = "has:geo -country:france"
        #expect(try await index.search(scope: .all, filter: f).photos.map(\.id) == ["k1"])

        // Moving k1 to a distant coordinate invalidates its cached Kyoto place info automatically
        var moved = kyoto
        moved.latitude = 40.7128
        moved.longitude = -74.0060
        try await index.upsertPhotos([moved])
        #expect(try await index.placeInfo(for: "k1") == nil)

        // Removing location from p1 also clears its cached place info
        var stripped = paris
        stripped.latitude = nil
        stripped.longitude = nil
        try await index.upsertPhotos([stripped])
        #expect(try await index.placeInfo(for: "p1") == nil)
        #expect(try await index.stats().geotaggedCount == 1)
    }

    @Test("GPXParser blocks XXE/DTD entity declarations, rejects symlinks, and bounds element buffers")
    func gpxSecurityHardening() throws {
        let xxeExternal = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE gpx [
          <!ENTITY xxe SYSTEM "file:///etc/passwd">
        ]>
        <gpx version="1.1"><trk><name>&xxe;</name><trkseg>
          <trkpt lat="35.0" lon="135.0"><time>2024-06-15T01:00:00Z</time></trkpt>
        </trkseg></trk></gpx>
        """
        #expect(throws: GPXError.invalidXML) {
            _ = try GPXParser.parse(data: Data(xxeExternal.utf8))
        }

        let billionLaughs = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE gpx [
          <!ENTITY lol "lol">
          <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;">
        ]>
        <gpx version="1.1"><trk><name>&lol2;</name><trkseg>
          <trkpt lat="35.0" lon="135.0"><time>2024-06-15T01:00:00Z</time></trkpt>
        </trkseg></trk></gpx>
        """
        #expect(throws: GPXError.invalidXML) {
            _ = try GPXParser.parse(data: Data(billionLaughs.utf8))
        }

        // Regular file succeeds; symlink to the same file is rejected
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("flickrino-gpx-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let hugeName = String(repeating: "A", count: 10_000)
        let validGPX = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1">
          <trk>
            <name>\(hugeName)</name>
            <trkseg>
              <trkpt lat="NaN" lon="135.0"><time>2024-06-15T01:00:00Z</time></trkpt>
              <trkpt lat="95.0" lon="135.0"><time>2024-06-15T01:01:00Z</time></trkpt>
              <trkpt lat="35.0" lon="135.0"><ele>12.5</ele><time>2024-06-15T01:02:00+02:00</time></trkpt>
            </trkseg>
          </trk>
        </gpx>
        """
        let realFile = tempDir.appendingPathComponent("track.gpx")
        try Data(validGPX.utf8).write(to: realFile)

        let parsed = try GPXParser.parse(url: realFile)
        #expect(parsed.points.count == 1)
        #expect((parsed.name?.utf8.count ?? 0) <= 4_096)

        let symlink = tempDir.appendingPathComponent("link.gpx")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: realFile)
        #expect(throws: GPXError.unsupportedFile) {
            _ = try GPXParser.parse(url: symlink)
        }
    }

    @Test("GPXParser.parseISO8601 matches RFC 3339 offsets/fractional seconds and suggestCameraUTCOffset handles UTC+14")
    func rfc3339ParserAndOffsetEdgeCases() throws {
        let fracFmt = ISO8601DateFormatter()
        fracFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stdFmt = ISO8601DateFormatter()
        stdFmt.formatOptions = [.withInternetDateTime]

        let samples = [
            "2024-06-15T01:00:00Z",
            "2024-06-15T01:20:00.500Z",
            "2024-06-15T10:00:00+09:00",
            "2024-06-15T01:00:00-04:30",
            "2024-02-29T23:59:59.250Z",
            "  2024-06-15t01:00:00z  ",
        ]
        for sample in samples {
            let fast = try #require(GPXParser.parseISO8601(sample), "Failed to parse \(sample)")
            let canonical = sample.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let ref = try #require(fracFmt.date(from: canonical) ?? stdFmt.date(from: canonical))
            #expect(abs(fast.timeIntervalSince1970 - ref.timeIntervalSince1970) < 0.0001)
        }

        // Invalid calendar dates & malformed RFC 3339 strings return nil
        #expect(GPXParser.parseISO8601("2023-02-29T12:00:00Z") == nil)
        #expect(GPXParser.parseISO8601("2024-13-01T00:00:00Z") == nil)
        #expect(GPXParser.parseISO8601("2024-06-15T24:00:00Z") == nil)
        #expect(GPXParser.parseISO8601("2024-06-15T01:00:00.Z") == nil)
        #expect(GPXParser.parseISO8601("2024-06-15T01:00:00") == nil)
        #expect(GPXParser.parseISO8601("not-a-date") == nil)

        // UTC+14 offset detection alongside many out-of-window photos
        let t0 = try #require(GPXParser.parseISO8601("2024-06-15T01:00:00Z"))
        let t1 = try #require(GPXParser.parseISO8601("2024-06-15T01:30:00Z"))
        let track = GPXTrack(name: "Kiribati", points: [
            GPXTrackPoint(latitude: 1.87, longitude: -157.36, timestamp: t0),
            GPXTrackPoint(latitude: 1.88, longitude: -157.35, timestamp: t1),
        ])
        var photos: [Photo] = (0..<500).map { i in
            Photo(id: "old-\(i)", dateTaken: Photo.parseDateTaken("2020-01-01 12:00:00"))
        }
        // Camera set to UTC+14: 01:15 UTC == 15:15 local
        photos.append(Photo(id: "k1", dateTaken: Photo.parseDateTaken("2024-06-15 15:10:00")))
        photos.append(Photo(id: "k2", dateTaken: Photo.parseDateTaken("2024-06-15 15:20:00")))
        let suggested = GPXMatcher.suggestCameraUTCOffset(
            for: photos,
            track: track,
            preferredOffsetSeconds: 0
        )
        // It fits UTC+13:45 as well.
        #expect(suggested == .init(offsetSeconds: 14 * 3600, isAmbiguous: true))
    }

    @Test("Time zones that aren't whole hours are suggested, or at least never missed with confidence")
    func partHourCameraOffsets() throws {
        let start = try #require(GPXParser.parseISO8601("2024-03-10T03:00:00Z"))
        let track = GPXTrack(name: "Trek", points: (0...240).map {
            GPXTrackPoint(latitude: 28, longitude: 84 + Double($0) / 1000, timestamp: start.addingTimeInterval(Double($0) * 60))
        })
        func suggestion(hours: Double, minutes: StrideThrough<Int>, gap: TimeInterval) -> GPXMatcher.CameraOffsetSuggestion? {
            let photos = minutes.map {
                Photo(id: "\($0)", dateTaken: start.addingTimeInterval(Double($0) * 60 + hours * 3600))
            }
            return GPXMatcher.suggestCameraUTCOffset(
                for: photos, track: track, preferredOffsetSeconds: -4 * 3600, maxGapSeconds: gap
            )
        }
        for hours in [5.5, 5.75, 9.5, -3.5] {
            for (first, gap) in [(0, 300.0), (0, 1800), (-10, 1800)] {
                let found = try #require(suggestion(hours: hours, minutes: stride(from: first, through: 240, by: 4), gap: gap))
                #expect(found.isAmbiguous && abs(found.offsetSeconds - hours * 3600) <= 1800, "\(hours) \(first) \(gap)")
            }
        }
        // In a short burst of photos, only the real offset fits.
        #expect(suggestion(hours: 5.5, minutes: stride(from: 0, through: 20, by: 1), gap: 60)?.isAmbiguous == true)

        // Photos taken before or after the track don't make a neighboring part-hour offset win:
        // Newfoundland is 30 minutes from New York in summer, and Eucla 15 minutes from Tokyo.
        #expect(suggestion(hours: -4, minutes: stride(from: 0, through: 280, by: 10), gap: 1800)?.offsetSeconds == -14_400.0)
        #expect(suggestion(hours: 9, minutes: stride(from: -45, through: 240, by: 10), gap: 1800)
            == .init(offsetSeconds: 9 * 3600, isAmbiguous: true))
        // Nor is a neighboring whole hour certain when this Mac's zone fits nearly as well.
        #expect(suggestion(hours: -4, minutes: stride(from: 0, through: 320, by: 10), gap: 1800)?.isAmbiguous == true)
    }

    @Test("When several time zones match equally well, this Mac's zone is suggested and marked as uncertain")
    func ambiguousCameraOffset() throws {
        // One point every 10 minutes for 12 hours, and a photo that fits hours of offsets.
        let start = try #require(GPXParser.parseISO8601("2024-07-15T06:00:00Z"))
        let track = GPXTrack(name: "Day out", points: (0...72).map {
            GPXTrackPoint(latitude: 47, longitude: 8 + Double($0) / 1000, timestamp: start.addingTimeInterval(Double($0) * 600))
        })
        let photos = [Photo(id: "1", dateTaken: Photo.parseDateTaken("2024-07-15 14:04:00"))]
        let suggested = GPXMatcher.suggestCameraUTCOffset(for: photos, track: track, preferredOffsetSeconds: 2 * 3600)
        #expect(suggested == .init(offsetSeconds: 2 * 3600, isAmbiguous: true))

        // Zurich is UTC+2 in July whatever the season is now.
        let zurich = try #require(TimeZone(identifier: "Europe/Zurich"))
        #expect(GPXMatcher.localUTCOffset(on: track, timeZone: zurich) == 2 * 3600)
        #expect(GPXMatcher.suggestCameraUTCOffset(for: [Photo(id: "2")], track: track) == nil)
    }

    @Test("Ungeotagged photos around a track are found however many newer ones there are")
    func ungeotaggedPhotosInRange() async throws {
        let index = LibraryIndex(inMemory: true)
        var photos = (0..<500).map {
            Photo(id: "new-\($0)", dateTaken: Photo.parseDateTaken("2024-06-15 12:00:00"))
        }
        photos.append(Photo(id: "trip", dateTaken: Photo.parseDateTaken("2015-06-15 12:00:00")))
        photos.append(Photo(id: "placed", dateTaken: Photo.parseDateTaken("2015-06-15 13:00:00"), latitude: 1, longitude: 2))
        photos.append(Photo(id: "undated"))
        try await index.upsertPhotos(photos)

        let start = try #require(Photo.parseDateTaken("2015-06-14 00:00:00"))
        let found = try await index.ungeotaggedPhotos(takenIn: start...start.addingTimeInterval(3 * 86_400))
        #expect(found.map(\.id) == ["trip"])
    }
}
