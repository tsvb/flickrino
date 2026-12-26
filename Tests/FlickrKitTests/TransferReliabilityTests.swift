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
            var (finalURL, status, headers, data) = try handler(url)
            // An empty value stands for a server that doesn't say how much it will send.
            if headers["Content-Length"] == nil { headers["Content-Length"] = String(data.count) }
            if headers["Content-Length"] == "" { headers["Content-Length"] = nil }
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
            #expect(names.filter { !$0.hasPrefix(".") }.count == 2)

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

    // MARK: - Incomplete Downloads

    @Test("Empty and cut-off downloads are refused, even if the server never said how long they would be")
    func incompleteDownloads() async throws {
        let whole = try jpeg(width: 300, height: 200)
        let client = TransferMockProtocol.makeClient { url in
            let unknownLength = ["Content-Type": "image/jpeg", "Content-Length": ""]
            return switch url.lastPathComponent.prefix(1) {
            case "1": (url, 200, unknownLength, whole)
            case "2": (url, 200, unknownLength, whole.dropLast(100))
            case "3": (url, 200, unknownLength, Data("Service unavailable".utf8))
            default: (url, 200, unknownLength, Data())
            }
        }
        try await withFolder { folder in
            #expect(await backUp(photo("1"), client: client, into: folder).downloaded == 1)
            for id in ["2", "3", "4"] {
                #expect(await backUp(photo(id), client: client, into: folder).failures.count == 1)
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
            #expect(names == ["Lake_1.jpg"])
        }
    }

    @Test("Whole files are told apart from cut-off ones by their structure")
    func mediaFileCondition() async throws {
        func box(_ name: String, _ size: Int) -> Data {
            Data([UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]) + Data(name.utf8) + Data(count: size - 8)
        }
        let source = try #require(CGImageSourceCreateWithData(try jpeg(width: 400, height: 300) as CFData, nil))
        var samples = ["mov": box("ftyp", 20) + box("mdat", 5_000) + box("moov", 300)]
        for type in [UTType.jpeg, .png, .gif, .tiff, .heic, .bmp] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            guard CGImageDestinationFinalize(destination) else { continue }
            samples[type.identifier] = data as Data
        }
        #expect(samples.count >= 6)
        try await withFolder { folder in
            let file = folder.appendingPathComponent("file")
            for (name, data) in samples {
                try data.write(to: file)
                #expect(MediaFile.condition(of: file) == .whole, "\(name)")
                try data.prefix(data.count * 9 / 10).write(to: file)
                #expect(MediaFile.condition(of: file) == .truncated, "\(name)")
            }
            try Data("<html>".utf8).write(to: file)
            #expect(MediaFile.condition(of: file) == .unrecognized)
        }
        #expect(Downloader.isUnavailablePlaceholder(URL(string: "https://s.yimg.com/pw/images/en-us/photo_unavailable_l.png")!))
        #expect(!Downloader.isUnavailablePlaceholder(URL(string: "https://live.staticflickr.com/1/2_3_o.jpg")!))
    }

    // MARK: - Uploads

    @Test("Only a clear answer from Flickr settles an upload; anything else may have arrived")
    func uploadOutcomes() async throws {
        let answers: [String: (Int, String)] = [
            "rejected": (200, #"<rsp stat="fail"><err code="5" msg="Filetype was not recognized"/></rsp>"#),
            "limit": (200, #"<rsp stat="fail"><err code="6" msg="User exceeded upload limit"/></rsp>"#),
            "refused": (401, "no"), "busy": (502, "bad gateway"), "garbled": (200, "<html>"), "empty": (200, #"<rsp stat="ok"/>"#),
        ]
        try await withFolder { folder in
            let file = folder.appendingPathComponent("a.jpg")
            try Data("x".utf8).write(to: file)
            for (name, answer) in answers {
                var client = TransferMockProtocol.makeClient { ($0, answer.0, [:], Data(answer.1.utf8)) }
                client.permission = .write
                let error = await #expect(throws: (any Error).self) { try await client.upload(fileURL: file, options: UploadOptions()) }
                switch error {
                case UploadError.unconfirmed?: #expect(["busy", "garbled", "empty"].contains(name), "\(name)")
                case TransferProblem.uploadLimitReached?: #expect(name == "limit")
                default: #expect(["rejected", "refused"].contains(name), "\(name)")
                }
            }
        }
    }

    @Test("An upload that broke off arrived only if all of it was sent")
    func interruptedUploads() {
        func arrived(_ error: any Error, _ sent: Int64, _ expected: Int64) -> Bool {
            FlickrClient.mayHaveArrived(after: error, sent: sent, expected: expected)
        }
        #expect(arrived(URLError(.cancelled), 100, 100))
        #expect(arrived(URLError(.timedOut), 100, 100))
        #expect(!arrived(URLError(.cancelled), 99, 100))
        #expect(!arrived(URLError(.networkConnectionLost), 99, 100))
        // The system doesn't always say how much it sent.
        #expect(arrived(URLError(.networkConnectionLost), 0, 0))
        #expect(!arrived(URLError(.notConnectedToInternet), 0, 0))
        #expect(!arrived(URLError(.cancelled), 0, 0))
    }

    @Test("A file that changes while it is being read is not uploaded")
    func fileChangesDuringUpload() async throws {
        try await withFolder { folder in
            let file = folder.appendingPathComponent("a.jpg")
            try Data(count: 600_000).write(to: file)
            func write(_ onChunk: @escaping () -> Void) throws {
                let body = folder.appendingPathComponent(UUID().uuidString)
                try FlickrClient.writeMultipartBody(to: body, boundary: "b", fields: [:], fileURL: file) { onChunk(); return false }
                #expect(try Data(contentsOf: body).count > 600_000)
            }
            try write {}
            #expect(throws: UploadError.self) {
                try write {
                    let handle = try? FileHandle(forWritingTo: file)
                    _ = try? handle?.seekToEnd()
                    try? handle?.write(contentsOf: Data([1]))
                    try? handle?.close()
                }
            }
        }
    }

    @Test("An unconfirmed upload is matched only by a photo that agrees on everything known about it")
    func findsUnconfirmedUploads() async throws {
        let now = Date()
        func entry(_ id: String, title: String = "Lake", media: String = "photo", width: Int = 300, height: Int = 200, age: TimeInterval = 0) -> String {
            #"{"id":"\#(id)","title":"\#(title)","media":"\#(media)","o_width":\#(width),"o_height":\#(height),"dateupload":"\#(Int(now.timeIntervalSince1970 - age))"}"#
        }
        let list = Mutex((entries: [String](), total: 0))
        let client = TransferMockProtocol.makeClient { url in
            let (entries, total) = list.withLock { ($0.entries, $0.total) }
            let body = #"{"stat":"ok","photos":{"page":1,"pages":1,"total":\#(total),"photo":[\#(entries.joined(separator: ","))]}}"#
            return (url, 200, [:], Data(body.utf8))
        }
        try await withFolder { folder in
            let file = folder.appendingPathComponent("Lake.jpg")
            try jpeg(width: 200, height: 300).write(to: file)
            func find(_ entries: String..., total: Int? = nil, excluding: Set<String> = []) async throws -> String? {
                list.withLock { $0 = (entries, total ?? entries.count) }
                return try await client.findUpload(
                    of: file, title: " Lake ", isVideo: false, startedAt: now, endedAt: now, excluding: excluding
                )
            }
            #expect(try await find(
                entry("1", title: "Hill"), entry("2", media: "video"), entry("3", width: 640), entry("4", age: 3_600), entry("5")
            ) == "5")
            #expect(try await find(entry("5"), excluding: ["5"]) == nil)
            #expect(try await find() == nil)
            // A list with gaps can't show that the photo is missing.
            await #expect(throws: FlickrError.self) { try await find(entry("1", title: "Hill"), total: 3) }
        }
    }

    @Test("A scan says what it left out and why")
    func scanCountsSkippedFiles() async throws {
        try await withFolder { folder in
            func write(_ path: String, bytes: Int = 10) throws {
                let url = folder.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(count: bytes).write(to: url)
            }
            for name in ["a.jpg", "b.jpg", ".hidden.txt", "notes.txt", "Album.app/c.jpg", "x/y/deep.jpg", "locked/d.jpg"] { try write(name) }
            try write("empty.jpg", bytes: 0)
            try write("big.jpg", bytes: 1_000)
            try FileManager.default.createSymbolicLink(
                at: folder.appendingPathComponent("link.jpg"), withDestinationURL: folder.appendingPathComponent("a.jpg")
            )
            let locked = folder.appendingPathComponent("locked").path
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }

            let scan = UploadScanner.scanCountingSkips(urls: [folder], maxDepth: 2, maxPhotoBytes: 500)
            #expect(scan.files.map(\.url.lastPathComponent) == ["a.jpg", "b.jpg"])
            #expect(scan.skipped == [.tooLarge: 1, .unsupported: 2, .empty: 1, .unreadable: 1, .link: 1, .tooDeep: 1])
            #expect(UploadScan.summary(of: [.unsupported: 9, .tooLarge: 3]) == "12 skipped: 3 too large, 9 unsupported.")

            let capped = UploadScanner.scanCountingSkips(urls: [folder], maxFiles: 1, maxPhotoBytes: 500)
            #expect(capped.files.count == 1 && capped.skipped[.overLimit] == 2)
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
