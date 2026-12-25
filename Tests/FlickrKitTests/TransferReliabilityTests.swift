import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import FlickrKit

private final class TransferMockProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URL) throws -> (URL, Int, [String: String], Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeClient(handler: @escaping Handler) -> FlickrClient {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TransferMockProtocol.self]
        config.httpAdditionalHeaders = ["X-Transfer-Mock": token]
        return FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "u1", username: "n", fullName: "N"),
            session: URLSession(configuration: config)
        )
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Transfer-Mock"),
              let handler = Self.handlers.withLock({ $0[token] }),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (finalURL, status, headers, data) = try handler(url)
            let response = HTTPURLResponse(url: finalURL, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Download, Backup & Text Safety")
struct TransferReliabilityTests {
    private let jpegHeaders = ["Content-Type": "image/jpeg"]

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    private func jpeg(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func photo(_ id: String, title: String = "Lake", width: Int? = nil, height: Int? = nil) -> Photo {
        Photo(
            id: id, secret: "sec", server: "1", title: title,
            originalWidth: width, originalHeight: height,
            urls: ["o": "https://live.staticflickr.com/1/\(id)_x_o.jpg"]
        )
    }

    private func backUp(_ photo: Photo, client: FlickrClient, into folder: URL) async -> BackupSummary {
        await BackupExporter(client: client).export(
            plan: [BackupPlanItem(photo: photo, folders: [""], albumNames: [])],
            into: folder,
            options: BackupOptions(size: .original, writeJSONSidecars: false, writeManifest: false)
        ) { _ in }
    }

    private func album(id: String, title: String) -> Album {
        Album(json: .object(["id": .string(id), "title": .object(["_content": .string(title)])]))
    }

    // MARK: - Backups

    @Test("A resized copy from an earlier export is replaced by the original, once")
    func resizedCopyDoesNotCountAsOriginal() async throws {
        let small = try jpeg(width: 1024, height: 683)
        let original = try jpeg(width: 3000, height: 2000)
        let requests = Mutex(0)
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            requests.withLock { $0 += 1 }
            return (url, 200, headers, original)
        }
        try await withFolder { folder in
            // The old copy has another name, so it stays beside the original.
            try small.write(to: folder.appendingPathComponent("Old title_777.jpg"))
            let photo = photo("777", width: 2000, height: 3000)

            let first = await backUp(photo, client: client, into: folder)
            #expect(first.downloaded == 1)
            let second = await backUp(photo, client: client, into: folder)
            #expect(second.skipped == 1)
            #expect(requests.withLock { $0 } == 1)
            let saved = try Data(contentsOf: folder.appendingPathComponent("Lake_777.jpg"))
            #expect(saved == original)
        }
    }

    @Test("A resized copy still counts when Flickr has not given us the original")
    func resizedCopyKeptWithoutOriginalAddress() async throws {
        let small = try jpeg(width: 1024, height: 683)
        let client = TransferMockProtocol.makeClient { _ in throw URLError(.badURL) }
        try await withFolder { folder in
            try small.write(to: folder.appendingPathComponent("Lake_778.jpg"))
            let photo = Photo(id: "778", secret: "s", server: "1", title: "Lake", originalWidth: 6000, originalHeight: 4000)
            #expect(await backUp(photo, client: client, into: folder).skipped == 1)
        }
    }

    @Test("Long emoji titles still fit in a file name, sidecar included")
    func longEmojiTitles() async throws {
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { ($0, 200, headers, Data([0xFF, 0xD8])) }
        try await withFolder { folder in
            let photo = photo("53912345678", title: String(repeating: "👨‍👩‍👧‍👦", count: 80))
            let summary = await BackupExporter(client: client).export(
                plan: [BackupPlanItem(photo: photo, folders: [""], albumNames: [])],
                into: folder,
                options: BackupOptions(writeJSONSidecars: true, writeManifest: false)
            ) { _ in }
            #expect(summary.failures.isEmpty)
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(names.count == 2)

            let results = await Downloader(client: client).download(photos: [photo], size: .original, into: folder) { _, _, _ in }
            #expect(results.first?.error == nil)
        }
        // Ordinary titles keep the names that earlier versions gave them.
        #expect(BackupExporter.sanitizedFolderName(String(repeating: "写", count: 90), fallback: "x") == String(repeating: "写", count: 80))
    }

    @Test("Albums whose names differ only in case get separate folders")
    func albumFoldersIgnoreCase() {
        let photos = ["1", "2", "3", "4"].map { Photo(id: $0) }
        let plan = BackupExporter.buildPlan(
            photos: photos,
            albums: [album(id: "10", title: "Trip"), album(id: "11", title: "trip"), album(id: "12", title: "Not in an album"), album(id: "13", title: "Solo")],
            albumMemberships: ["10": ["1"], "11": ["2"], "12": ["3"], "13": ["4"]],
            organizeIntoAlbumFolders: true
        )
        #expect(plan.map(\.folders) == [["Trip_10"], ["trip_11"], ["Not in an album_12"], ["Solo"]])
    }

    @Test("Only old staging files that the exporter made are cleaned up")
    func abandonedPartialFiles() async throws {
        try await withFolder { folder in
            let old = ".flickrino-\(UUID().uuidString).partial"
            let recent = ".flickrino-\(UUID().uuidString).partial"
            let unrelated = ".flickrino-notes.partial"
            for name in [old, recent, unrelated] {
                try Data([1]).write(to: folder.appendingPathComponent(name))
            }
            for name in [old, unrelated] {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-3 * 24 * 3600)],
                    ofItemAtPath: folder.appendingPathComponent(name).path
                )
            }
            BackupExporter.removeAbandonedPartialFiles(in: folder)
            let left = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
            #expect(left == [recent, unrelated])
        }
    }

    // MARK: - Downloads

    @Test("Busy answers and dropped connections are retried; a missing photo is not")
    func downloadRetries() async throws {
        let requests = Mutex<[String: Int]>([:])
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            let id = String(url.lastPathComponent.prefix(1))
            let count = requests.withLock { $0[id, default: 0] += 1; return $0[id]! }
            switch (id, count) {
            case ("1", 1), ("1", 2): return (url, 503, ["Retry-After": "0.01"], Data())
            case ("2", 1): throw URLError(.networkConnectionLost)
            case ("3", _): return (url, 404, [:], Data())
            case ("4", _): return (url, 429, ["Retry-After": "0.01"], Data())
            default: return (url, 200, headers, Data([0xFF, 0xD8]))
            }
        }
        try await withFolder { folder in
            let results = await Downloader(client: client).download(
                photos: ["1", "2", "3", "4"].map { photo($0) }, size: .original, into: folder
            ) { _, _, _ in }
            let errors = Dictionary(uniqueKeysWithValues: results.map { ($0.photo.id, $0.error) })
            #expect(errors["1"] == .some(nil))
            #expect(errors["2"] == .some(nil))
            #expect(errors["3"] == "HTTP 404")
            #expect(errors["4"] == "HTTP 429")
            #expect(requests.withLock { $0 } == ["1": 3, "2": 2, "3": 1, "4": 3])
        }
    }

    @Test("A web page or a stock placeholder is never saved as a photo")
    func errorPagesAreNotSaved() async throws {
        let client = TransferMockProtocol.makeClient { url in
            url.lastPathComponent.hasPrefix("1")
                ? (url, 200, ["Content-Type": "text/html; charset=utf-8"], Data("<html>".utf8))
                : (URL(string: "https://live.staticflickr.com/images/photo_unavailable.png")!, 200, ["Content-Type": "image/png"], Data([1]))
        }
        try await withFolder { folder in
            for id in ["1", "2"] {
                #expect(await backUp(photo(id), client: client, into: folder).failures.count == 1)
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(names.isEmpty)
        }
    }

    // MARK: - Text

    @Test("Secrets are redacted in JSON, percent-encoded, and header forms")
    func redactionForms() {
        let samples = [
            #"{"access_token": "ya29.SECRET1", "refresh_token":"1//0gSECRET2", "client_secret" : "GOCSPX-SECRET3"}"#,
            "oauth_problem=signature_invalid&debug_sbs=GET&https%3A%2F%2Fwww.flickr.com&oauth_consumer_key%3DSECRET4%26oauth_token%3D72157-SECRET5%26page%3D2",
            #"OAuth oauth_consumer_key="SECRET6", oauth_signature="SECRET7%3D", oauth_version="1.0""#,
            "Incorrect key sk-proj-SECRET8abcdefghijkl; token ya29.SECRET9 rejected",
        ]
        for sample in samples {
            #expect(!HardenedSession.redactSensitiveText(sample).contains("SECRET"), "\(sample)")
        }
        let flickr = HardenedSession.redactSensitiveText(samples[1])
        #expect(flickr.contains("signature_invalid"))
        #expect(flickr.contains("page%3D2"))
        let plain = "api_key: Invalid API Key (Key has invalid format), risk-assessment-of-everything"
        #expect(HardenedSession.redactSensitiveText(plain) == plain)
    }

    @Test("Separators followed by a combining mark are still handled")
    func combiningMarks() {
        #expect(FlickrTags.encodeForAPI(["a\"\u{301}b c", "new\tyork", "x\u{A0}y", "plain"]).unicodeScalars.filter { $0 == "\"" }.count == 6)
        #expect(!BackupExporter.sanitizedFolderName("..\u{2F}\u{301}x", fallback: "f").unicodeScalars.contains("/"))
        #expect(!FlickrClient.multipartFilename("a\"\u{301}\r\nX: 1.jpg").unicodeScalars.contains { $0 == "\"" || $0 == "\r" || $0 == "\n" })
        #expect(Array(MetadataAnalyzer.csvTextField("a\"\u{301}b").utf8) == Array("\"a\"\"\u{301}b\"".utf8))
    }
}
