import Foundation
import Synchronization
import Testing
@testable import FlickrKit

private final class QuickWinsMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuickWinsMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-QW-Mock": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-QW-Mock"),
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

private func readQWFormBody(of request: URLRequest) -> [String: String] {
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

@Suite("Batch License/Type/Safety APIs and Auto-Shoot Grouping")
struct QuickWinsBundleTests {
    private let creds = FlickrAppCredentials(key: "test-key", secret: "test-secret")
    private let token = FlickrAccessToken(
        token: "tok", secret: "sec", userID: "42@N00", username: "tim", fullName: "Tim"
    )

    @Test("setLicense, setContentType, and setSafetyLevel send exact Flickr POST parameters and enforce write permission")
    func licenseTypeSafetyAPIs() async throws {
        let captured = Mutex<[String: String]>([:])
        let session = QuickWinsMockURLProtocol.makeSession { request in
            captured.withLock { $0 = readQWFormBody(of: request) }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }

        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)

        try await client.setLicense(photoID: "101", license: .ccBySa)
        var params = captured.withLock { $0 }
        #expect(params["method"] == "flickr.photos.licenses.setLicense")
        #expect(params["photo_id"] == "101")
        #expect(params["license_id"] == "5")

        try await client.setContentType(photoID: "101", contentType: .screenshot)
        params = captured.withLock { $0 }
        #expect(params["method"] == "flickr.photos.setContentType")
        #expect(params["content_type"] == "2")

        try await client.setSafetyLevel(photoID: "101", safetyLevel: .moderate, hidden: nil)
        params = captured.withLock { $0 }
        #expect(params["method"] == "flickr.photos.setSafetyLevel")
        #expect(params["safety_level"] == "2")
        #expect(params["hidden"] == nil)

        try await client.setSafetyLevel(photoID: "101", safetyLevel: .restricted, hidden: true)
        params = captured.withLock { $0 }
        #expect(params["safety_level"] == "3")
        #expect(params["hidden"] == "1")

        try await client.setSafetyLevel(photoID: "101", safetyLevel: .safe, hidden: false)
        params = captured.withLock { $0 }
        #expect(params["hidden"] == "0")

        let readOnly = FlickrClient(app: creds, token: token, permission: .read, session: session)
        do {
            try await readOnly.setLicense(photoID: "101", license: .cc0)
            Issue.record("expected permissionRequired(.write)")
        } catch FlickrError.permissionRequired(.write) {
            // Expected
        }
    }

    @Test("ShootClusterer splits by time gaps and GPS jumps, labels places, and filters stray photos")
    func shootClusteringAndHaversine() async throws {
        // Known great-circle distance: Paris (48.8566, 2.3522) <-> London (51.5074, -0.1278) ≈ 344 km
        let parisLondonKm = ShootClusterer.haversineKm(lat1: 48.8566, lon1: 2.3522, lat2: 51.5074, lon2: -0.1278)
        #expect(parisLondonKm > 335 && parisLondonKm < 355)

        let photos = [
            // Shoot 1 (Kyoto morning: 3 shots within 20 min)
            Photo(id: "k1", dateTaken: Photo.parseDateTaken("2024-10-12 09:00:00"), latitude: 35.0116, longitude: 135.7681),
            Photo(id: "k2", dateTaken: Photo.parseDateTaken("2024-10-12 09:10:00"), latitude: 35.0120, longitude: 135.7690),
            Photo(id: "k3", dateTaken: Photo.parseDateTaken("2024-10-12 09:20:00"), latitude: 35.0130, longitude: 135.7700),

            // Shoot 2 (Tokyo afternoon only 3 hours later, but ~370 km away — GPS jump splits into a new shoot!)
            Photo(id: "t1", dateTaken: Photo.parseDateTaken("2024-10-12 12:30:00"), latitude: 35.6762, longitude: 139.6503),
            Photo(id: "t2", dateTaken: Photo.parseDateTaken("2024-10-12 13:00:00"), latitude: 35.6770, longitude: 139.6510),
            Photo(id: "t3", dateTaken: Photo.parseDateTaken("2024-10-12 13:45:00"), latitude: 35.6780, longitude: 139.6520),
            Photo(id: "t4", dateTaken: Photo.parseDateTaken("2024-10-12 14:15:00"), latitude: 35.6790, longitude: 139.6530),

            // Stray 2-shot day (below minPhotosPerShoot = 3)
            Photo(id: "s1", dateTaken: Photo.parseDateTaken("2024-10-15 10:00:00")),
            Photo(id: "s2", dateTaken: Photo.parseDateTaken("2024-10-15 10:05:00")),
        ]

        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(photos)
        try await index.updatePlaces([
            "k1": PlaceInfo(city: "Kyoto", country: "Japan"),
            "k2": PlaceInfo(city: "Kyoto", country: "Japan"),
            "t1": PlaceInfo(city: "Tokyo", country: "Japan"),
            "t2": PlaceInfo(city: "Tokyo", country: "Japan"),
        ])
        let labels = try await index.placeLabels(for: Set(photos.map(\.id)))
        #expect(labels["k1"] == "Kyoto, Japan")
        #expect(labels["t1"] == "Tokyo, Japan")

        let shoots = ShootClusterer.group(
            photos: photos,
            placeLabels: labels,
            options: ShootClusterer.Options(maxTimeGapHours: 6.0, maxLocationJumpKm: 40.0, minPhotosPerShoot: 3)
        )

        #expect(shoots.count == 2)
        // Newest shoot first (Tokyo afternoon before Kyoto morning)
        #expect(shoots[0].photos.map(\.id) == ["t1", "t2", "t3", "t4"])
        #expect(shoots[0].placeLabel == "Tokyo, Japan")
        #expect(shoots[0].suggestedTitle.contains("Tokyo, Japan"))

        #expect(shoots[1].photos.map(\.id) == ["k1", "k2", "k3"])
        #expect(shoots[1].placeLabel == "Kyoto, Japan")
        #expect(shoots[1].suggestedTitle.contains("Kyoto, Japan"))
    }

    @Test("ShootClusterer handles non-finite options/coordinates and formats GMT date ranges cleanly")
    func shootClustererGuardsAndDateRangeFormatting() throws {
        let opts = ShootClusterer.Options(maxTimeGapHours: .nan, maxLocationJumpKm: .infinity, minPhotosPerShoot: 1)
        #expect(opts.maxTimeGapHours == 6.0)
        #expect(opts.maxLocationJumpKm == 40.0)
        #expect(opts.minPhotosPerShoot == 2)

        let d1 = try #require(Photo.parseDateTaken("2024-10-12 09:00:00"))
        let d2 = try #require(Photo.parseDateTaken("2024-10-12 09:10:00"))
        let d3 = try #require(Photo.parseDateTaken("2024-10-12 09:20:00"))
        let dSameMonth = try #require(Photo.parseDateTaken("2024-10-15 10:00:00"))
        let dNextMonth = try #require(Photo.parseDateTaken("2024-11-02 10:00:00"))
        let dNextYear = try #require(Photo.parseDateTaken("2025-01-03 10:00:00"))

        // Invalid NaN/out-of-range coordinates must not split or corrupt clustering
        let photos = [
            Photo(id: "a", dateTaken: d1, latitude: 35.0, longitude: 135.0),
            Photo(id: "b", dateTaken: d2, latitude: .nan, longitude: 135.0),
            Photo(id: "c", dateTaken: d3, latitude: 35.001, longitude: 135.001),
        ]
        let shoots = ShootClusterer.group(photos: photos, options: ShootClusterer.Options(minPhotosPerShoot: 3))
        #expect(shoots.count == 1)
        #expect(shoots[0].photos.map(\.id) == ["a", "b", "c"])

        // Cached GMT formatters across all 4 date range shapes
        let sameDay = ShootClusterer.formatDateRange(start: d1, end: d3)
        let sameMonth = ShootClusterer.formatDateRange(start: d1, end: dSameMonth)
        let sameYear = ShootClusterer.formatDateRange(start: d1, end: dNextMonth)
        let crossYear = ShootClusterer.formatDateRange(start: d1, end: dNextYear)
        #expect(!sameDay.contains("–"))
        #expect(sameMonth.contains("–15, 2024"))
        #expect(sameYear.contains(" – ") && sameYear.contains("2024"))
        #expect(crossYear.contains(" – ") && crossYear.contains("2024") && crossYear.contains("2025"))
    }
}
