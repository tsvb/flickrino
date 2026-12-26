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

extension Mutex where Value: Sendable {
    /// Lets a helper function share a mutex with the closures it makes.
    fileprivate final class Box: Sendable {
        let value: Mutex<Value>
        init(_ value: Value) { self.value = Mutex(value) }
    }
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

    // MARK: - Existing Backups

    private func options(
        _ size: PhotoSize = .original, sidecars: Bool = false, manifest: Bool = false, scope: String = ""
    ) -> BackupOptions {
        BackupOptions(size: size, writeJSONSidecars: sidecars, writeManifest: manifest, scopeName: scope)
    }

    /// A photo whose original lives at an address with `secret` in it.
    private func photo(_ id: String, secret: String) -> Photo {
        Photo(id: id, title: "Lake", urls: [
            "o": "https://live.staticflickr.com/1/\(id)_\(secret)_o.jpg",
            "l": "https://live.staticflickr.com/1/\(id)_\(secret)l_b.jpg",
        ])
    }

    /// Answers every download with the file name asked for, and counts them.
    private func echoClient(_ requests: Mutex<[String]>.Box) -> FlickrClient {
        let headers = jpegHeaders
        return TransferMockProtocol.makeClient { url in
            requests.value.withLock { $0.append(url.lastPathComponent) }
            return (url, 200, headers, Data(url.lastPathComponent.utf8))
        }
    }

    private func contents(_ folder: URL, _ path: String) -> String? {
        (try? Data(contentsOf: folder.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("A photo replaced on Flickr is fetched again into every folder that has it; others are not, and files from 1.0.0 count")
    func replacedPhotos() async throws {
        let requests = Mutex<[String]>.Box([])
        let exporter = BackupExporter(client: echoClient(requests))
        try await withFolder { folder in
            // What 1.0.0 leaves behind: files, but no record of them.
            for name in ["Trip", "Old Name"] {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
                try Data("from 1.0.0".utf8).write(to: folder.appendingPathComponent("\(name)/Lake_1.jpg"))
            }
            func backUp(_ photo: Photo) async -> BackupSummary {
                await exporter.export(
                    plan: [BackupPlanItem(photo: photo, folders: ["Trip"], albumNames: ["Trip"])], into: folder, options: options()
                ) { _ in }
            }

            #expect(await backUp(photo("1", secret: "a")).skipped == 1)
            #expect(requests.value.withLock { $0 }.isEmpty)

            #expect(await backUp(photo("1", secret: "b")).downloaded == 1)
            #expect(await backUp(photo("1", secret: "b")).skipped == 1)
            #expect(requests.value.withLock { $0 } == ["1_b_o.jpg"])
            #expect(contents(folder, "Trip/Lake_1.jpg") == "1_b_o.jpg")
            #expect(contents(folder, "Old Name/Lake_1.jpg") == "1_b_o.jpg")
        }
    }

    @Test("A cut-off file is fetched again, but a photo its owner edited is left alone")
    func truncatedAndEditedFiles() async throws {
        let original = try jpeg(width: 900, height: 600)
        let edited = try jpeg(width: 90, height: 60)
        let headers = jpegHeaders
        let requests = Mutex(0)
        let client = TransferMockProtocol.makeClient { url in
            requests.withLock { $0 += 1 }
            return (url, 200, headers, original)
        }
        try await withFolder { folder in
            let file = folder.appendingPathComponent("Lake_1.jpg")
            #expect(await backUp(photo("1"), client: client, into: folder).downloaded == 1)

            try original.prefix(original.count / 2).write(to: file)
            #expect(await backUp(photo("1"), client: client, into: folder).downloaded == 1)
            #expect(try Data(contentsOf: file) == original)

            try edited.write(to: file)
            #expect(await backUp(photo("1"), client: client, into: folder).skipped == 1)
            #expect(try Data(contentsOf: file) == edited)
            #expect(requests.withLock { $0 } == 2)
        }
    }

    @Test("A newer or larger version from Flickr doesn't replace a file its owner edited")
    func keepsEditedFile() async throws {
        let small = try jpeg(width: 300, height: 200), edited = try jpeg(width: 90, height: 60)
        let original = try jpeg(width: 900, height: 600), replaced = try jpeg(width: 901, height: 600)
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            let name = url.lastPathComponent
            return (url, 200, headers, name.contains("_b_") ? replaced : name.hasSuffix("_o.jpg") ? original : small)
        }
        try await withFolder { folder in
            func file(_ name: String) -> Data? {
                FileManager.default.contents(atPath: folder.appendingPathComponent(name).path)
            }
            func backUp(_ size: PhotoSize, secret: String = "a") async -> BackupSummary {
                await BackupExporter(client: client).export(
                    plan: [BackupPlanItem(photo: photo("1", secret: secret), folders: ["", "Trip"], albumNames: [])],
                    into: folder, options: options(size)
                ) { _ in }
            }
            #expect(await backUp(.large).downloaded == 1)
            try edited.write(to: folder.appendingPathComponent("Trip/Lake_1.jpg"))
            #expect(await backUp(.original).downloaded == 1)
            #expect(file("Lake_1.jpg") == original && file("Trip/Lake_1.jpg") == original)
            #expect(file("Trip/Lake (edited)_1.jpg") == edited && file("Lake (edited)_1.jpg") == nil)
            #expect(await backUp(.original).skipped == 1)

            let again = try jpeg(width: 120, height: 60)
            try again.write(to: folder.appendingPathComponent("Trip/Lake_1.jpg"))
            #expect(await backUp(.original, secret: "b").downloaded == 1)
            #expect(file("Lake_1.jpg") == replaced && file("Trip/Lake_1.jpg") == replaced)
            #expect(file("Trip/Lake (edited)_1.jpg") == edited && file("Trip/Lake (edited 2)_1.jpg") == again)
            #expect(await backUp(.original, secret: "b").skipped == 1)
        }
    }

    @Test("A photo edited in a backup from 1.0.0, which kept no record, isn't lost either")
    func keepsEditedFileFrom1_0() async throws {
        let original = try jpeg(width: 900, height: 600), replaced = try jpeg(width: 901, height: 600)
        let crop = try jpeg(width: 500, height: 500), retouched = try jpeg(width: 890, height: 600)
        let flickrCopy = try jpeg(width: 640, height: 427)
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            (url, 200, headers, url.lastPathComponent.contains("_b_") ? replaced : original)
        }
        func check(
            _ existing: Data, secrets: [String], skipExisting: Bool = true, thenEdited: Data? = nil, expected: [String: Data]
        ) async throws {
            try await withFolder { folder in
                try existing.write(to: folder.appendingPathComponent("Lake_1.jpg"))
                for (run, secret) in secrets.enumerated() {
                    if run == 1 { try thenEdited?.write(to: folder.appendingPathComponent("Lake_1.jpg")) }
                    var photo = photo("1", secret: secret)
                    photo.originalWidth = 900
                    photo.originalHeight = 600
                    var options = options()
                    options.skipExisting = skipExisting || run == 0 && secrets.count > 1
                    let summary = await BackupExporter(client: client).export(
                        plan: [BackupPlanItem(photo: photo, folders: [""], albumNames: [])], into: folder, options: options
                    ) { _ in }
                    #expect(summary.failures.isEmpty)
                }
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
                #expect(Set(names) == Set(expected.keys))
                for (name, data) in expected { #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == data) }
            }
        }
        // Small enough to look like a resized copy, but cropped.
        try await check(crop, secrets: ["a"], expected: ["Lake_1.jpg": original, "Lake (earlier)_1.jpg": crop])
        // Taken for the original at first, then replaced on Flickr.
        try await check(retouched, secrets: ["a"], expected: ["Lake_1.jpg": retouched])
        try await check(retouched, secrets: ["a", "b"], expected: ["Lake_1.jpg": replaced, "Lake (earlier)_1.jpg": retouched])
        // Flickr's own smaller copy, and a request to download everything again, leave nothing behind.
        try await check(flickrCopy, secrets: ["a"], expected: ["Lake_1.jpg": original])
        try await check(retouched, secrets: ["a"], skipExisting: false, expected: ["Lake_1.jpg": original])
        // Edited after this version first saw it, which is certain even at one of Flickr's sizes.
        let sized = try jpeg(width: 1024, height: 683), edited = sized + Data([0])
        for (secret, skips, newest) in [("b", true, replaced), ("a", false, original)] {
            try await check(
                retouched, secrets: ["a", secret], skipExisting: skips, thenEdited: edited,
                expected: ["Lake_1.jpg": newest, "Lake (edited)_1.jpg": edited]
            )
        }
    }

    @Test("A backup folder that is a link to another place works, with and without album folders")
    func linkedFolder() async throws {
        let client = echoClient(.init([]))
        try await withFolder { folder in
            let real = folder.appendingPathComponent("Drive"), link = folder.appendingPathComponent("Downloads")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            let plan = [BackupPlanItem(photo: photo("1", secret: "a"), folders: ["", "Trip"], albumNames: [])]
            #expect(await BackupExporter(client: client).export(plan: plan, into: link, options: options()) { _ in }.downloaded == 1)
            #expect(await BackupExporter(client: client).export(plan: plan, into: link, options: options()) { _ in }.skipped == 1)
            #expect(contents(real, "Lake_1.jpg") == "1_a_o.jpg" && contents(real, "Trip/Lake_1.jpg") == "1_a_o.jpg")
        }
    }

    @Test("Dates known only roughly are shown and backed up that way, and don't make a shoot")
    func approximateDates() async throws {
        let taken = Photo.parseDateTaken("1998-05-01 00:00:00")
        func scan(_ id: String, _ granularity: Int) -> Photo { Photo(id: id, dateTaken: taken, dateTakenGranularity: granularity) }
        for (granularity, shown, precision) in [(4, "May 1998", "month"), (6, "1998", "year"), (8, "about 1998", "approximate")] {
            #expect(scan("1", granularity).formattedDateTaken == shown)
            #expect(scan("1", granularity).dateTakenPrecision?.rawValue == precision)
        }
        #expect(scan("1", 0).dateTakenPrecision == nil && scan("1", 0).formattedDateTaken?.contains("1, 1998") == true)
        #expect(ShootClusterer.group(photos: (1...5).map { scan("\($0)", 6) }).isEmpty)

        let client = echoClient(.init([]))
        try await withFolder { folder in
            var month = photo("1", secret: "a")
            month.dateTaken = taken
            month.dateTakenGranularity = 4
            _ = await BackupExporter(client: client).export(
                plan: [BackupPlanItem(photo: month, folders: [""], albumNames: [])], into: folder, options: options(sidecars: true)
            ) { _ in }
            #expect(contents(folder, "Lake_1.jpg.json")?.contains(#""dateTakenPrecision" : "month""#) == true)
        }
    }

    @Test("A photo too small for the size asked for is shown and backed up at its best size")
    func smallPhotos() async throws {
        let base = "https://live.staticflickr.com/1"
        let listed = ["q": "\(base)/1_s_q.jpg", "z": "\(base)/1_s_z.jpg", "o": "\(base)/1_x_o.jpg"]
        var photo = Photo(
            id: "1", secret: "s", server: "1", title: "Lake", originalWidth: 800, originalHeight: 600, urls: listed
        )
        #expect(photo.url(size: .large)?.lastPathComponent == "1_x_o.jpg")
        #expect(photo.url(size: .medium)?.lastPathComponent == "1_s_z.jpg")
        photo.originalWidth = 1_100
        #expect(photo.url(size: .large)?.lastPathComponent == "1_s_z.jpg")
        #expect(Photo(id: "1", secret: "s", server: "1").url(size: .large)?.lastPathComponent == "1_s_b.jpg")

        let requests = Mutex<[String]>([])
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            guard !url.absoluteString.contains("getSizes") else {
                requests.withLock { $0.append("getSizes") }
                let sizes = ["Medium": "1_s.jpg", "Medium 640": "1_s_z.jpg", "Original": "1_x_o.jpg"].map {
                    #"{"label":"\#($0.key)","source":"\#(base)/\#($0.value)","width":10,"height":10}"#
                }
                return (url, 200, ["Content-Type": "application/json"], Data(#"{"stat":"ok","sizes":{"size":[\#(sizes.joined(separator: ","))]}}"#.utf8))
            }
            requests.withLock { $0.append(url.lastPathComponent) }
            return (url, 200, headers, Data(url.lastPathComponent.utf8))
        }
        for (width, expected) in [(1_100, ["getSizes", "1_x_o.jpg"]), (800, ["1_x_o.jpg"])] {
            photo.originalWidth = width
            requests.withLock { $0 = [] }
            try await withFolder { folder in
                let plan = [BackupPlanItem(photo: photo, folders: [""], albumNames: [])]
                #expect(await BackupExporter(client: client).export(plan: plan, into: folder, options: options(.large)) { _ in }.downloaded == 1)
                #expect(await BackupExporter(client: client).export(plan: plan, into: folder, options: options(.large)) { _ in }.skipped == 1)
            }
            #expect(requests.withLock { $0 } == expected)
        }
    }

    @Test("Only photos and videos count as backed up, not files other apps leave beside them")
    func companionFiles() async throws {
        let requests = Mutex<[String]>.Box([])
        try await withFolder { folder in
            for ext in ["xmp", "txt", "jpg.json"] {
                try Data("x".utf8).write(to: folder.appendingPathComponent("Lake_1.\(ext)"))
            }
            #expect(await backUp(photo("1"), client: echoClient(requests), into: folder).downloaded == 1)
        }
    }

    @Test("Asking for a larger size fetches it; asking for a smaller one never replaces an original")
    func changingSize() async throws {
        let requests = Mutex<[String]>.Box([])
        let exporter = BackupExporter(client: echoClient(requests))
        try await withFolder { folder in
            func backUp(_ size: PhotoSize, secret: String = "a") async {
                _ = await exporter.export(
                    plan: [BackupPlanItem(photo: photo("1", secret: secret), folders: [""], albumNames: [])],
                    into: folder, options: options(size)
                ) { _ in }
            }
            await backUp(.large)
            await backUp(.original)
            #expect(contents(folder, "Lake_1.jpg") == "1_a_o.jpg")
            await backUp(.large)
            #expect(contents(folder, "Lake_1.jpg") == "1_a_o.jpg")
            #expect(requests.value.withLock { $0 } == ["1_al_b.jpg", "1_a_o.jpg"])
            // Replaced on Flickr since: the new version is fetched as an original too.
            await backUp(.large, secret: "b")
            #expect(contents(folder, "Lake_1.jpg") == "1_b_o.jpg")
        }
    }

    @Test("Renamed and new albums are filled from the photos already in the backup, and half-made copies are repaired")
    func copiesLocally() async throws {
        let client = TransferMockProtocol.makeClient { _ in throw URLError(.badURL) }
        let whole = try jpeg(width: 300, height: 200)
        try await withFolder { folder in
            for name in ["Old Name", "Best"] {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            try whole.write(to: folder.appendingPathComponent("Old Name/Lake_1.jpg"))
            try whole.prefix(200).write(to: folder.appendingPathComponent("Best/Lake_1.jpg"))

            let summary = await BackupExporter(client: client).export(
                plan: [BackupPlanItem(photo: photo("1"), folders: ["Best", "New Name"], albumNames: [])],
                into: folder, options: options()
            ) { _ in }
            #expect(summary.skipped == 1)
            #expect(try Data(contentsOf: folder.appendingPathComponent("Best/Lake_1.jpg")) == whole)
            #expect(try Data(contentsOf: folder.appendingPathComponent("New Name/Lake_1.jpg")) == whole)
        }
    }

    @Test("A photo that can't be copied into one of its albums has failed, and the copy that was there survives")
    func failedCopies() async throws {
        let requests = Mutex<[String]>.Box([])
        let exporter = BackupExporter(client: echoClient(requests))
        try await withFolder { folder in
            func backUp(secret: String) async -> BackupSummary {
                await exporter.export(
                    plan: [BackupPlanItem(photo: photo("1", secret: secret), folders: ["Trip", "Best"], albumNames: [])],
                    into: folder, options: options()
                ) { _ in }
            }
            #expect(await backUp(secret: "aaa").downloaded == 1)
            let best = folder.appendingPathComponent("Best")
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: best.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: best.path) }

            let second = await backUp(secret: "bb")
            #expect(second.failures.first?.error.contains("\u{201C}Best\u{201D}") == true)
            #expect(second.downloaded == 0 && second.stopReason == nil)
            #expect(contents(folder, "Trip/Lake_1.jpg") == "1_bb_o.jpg")
            #expect(contents(folder, "Best/Lake_1.jpg") == "1_aaa_o.jpg")

            // The old version must not pass for a copy its owner edited.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: best.path)
            #expect(await backUp(secret: "bb").failures.isEmpty)
            #expect(contents(folder, "Best/Lake_1.jpg") == "1_bb_o.jpg")
        }
    }

    @Test("When Flickr doesn't offer the original, the smaller copy is reported, kept, and replaced once the original is there")
    func reducedCopies() async throws {
        let offersOriginal = Mutex(false)
        let downloads = Mutex<[String]>([])
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            guard !url.absoluteString.contains("getSizes") else {
                let label = offersOriginal.withLock { $0 } ? "Original" : "Large 2048"
                let name = offersOriginal.withLock { $0 } ? "9_x_o.jpg" : "9_y_k.jpg"
                let body = #"{"stat":"ok","sizes":{"size":[{"label":"\#(label)","source":"https://live.staticflickr.com/1/\#(name)","width":10,"height":10}]}}"#
                return (url, 200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            downloads.withLock { $0.append(url.lastPathComponent) }
            return (url, 200, headers, Data(url.lastPathComponent.utf8))
        }
        try await withFolder { folder in
            let photo = Photo(id: "9", secret: "s", server: "1", title: "Lake")
            func backUp() async -> BackupSummary {
                await BackupExporter(client: client).export(
                    plan: [BackupPlanItem(photo: photo, folders: [""], albumNames: [])],
                    into: folder, options: options(manifest: true)
                ) { _ in }
            }
            let first = await backUp()
            #expect(first.downloaded == 1 && first.savedReduced == 1)
            #expect(contents(folder, "backup-manifest.json")?.contains(#""savedAtReducedSize" : 1"#) == true)
            let second = await backUp()
            #expect(second.skipped == 1 && second.savedReduced == 1)
            #expect(downloads.withLock { $0 } == ["9_y_k.jpg"])

            offersOriginal.withLock { $0 = true }
            let third = await backUp()
            #expect(third.downloaded == 1 && third.savedReduced == 0)
            #expect(contents(folder, "Lake_9.jpg") == "9_x_o.jpg")
        }
    }

    // MARK: - Sidecars & Manifest

    @Test("A sidecar keeps EXIF, AI results, and albums that only the earlier backup knew, and is not rewritten when nothing changed")
    func sidecarsKeepWhatTheyKnow() async throws {
        let requests = Mutex<[String]>.Box([])
        let exporter = BackupExporter(client: echoClient(requests))
        var lake = photo("1")
        lake.dateTaken = Photo.parseDateTaken("2024-05-01 10:20:30")
        let vision = VisionResult(
            photo: lake,
            analysis: VisionAnalysis(summary: "A lake.", suggestedTitle: "", suggestedTags: [], subjects: [], quality: "", notes: ""),
            model: "m"
        )
        try await withFolder { folder in
            func backUp(_ item: BackupPlanItem, exif: Bool) async {
                let summary = await exporter.export(
                    plan: [item], into: folder, options: options(sidecars: true),
                    exifByPhotoID: exif ? ["1": [ExifEntry(tag: "Model", label: "Camera", raw: "Z 7", clean: "Z 7")]] : [:],
                    visionByPhotoID: exif ? ["1": vision] : [:]
                ) { _ in }
                #expect(summary.failures.isEmpty)
            }
            await backUp(BackupPlanItem(photo: lake, folders: [""], albumNames: ["Trip", "Best"]), exif: true)
            let sidecar = folder.appendingPathComponent("Lake_1.jpg.json")
            let text = try String(contentsOf: sidecar, encoding: .utf8)
            #expect(text.contains(#""dateTaken" : "2024-05-01 10:20:30""#))
            let written = Date(timeIntervalSince1970: 1_000_000)
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: sidecar.path)

            await backUp(BackupPlanItem(photo: lake, folders: [""], albumNames: ["Trip"], hasAllAlbums: false), exif: false)
            #expect(try FileManager.default.attributesOfItem(atPath: sidecar.path)[.modificationDate] as? Date == written)

            // A complete list of albums replaces the old one.
            await backUp(BackupPlanItem(photo: lake, folders: [""], albumNames: ["Trip"]), exif: false)
            #expect(try String(contentsOf: sidecar, encoding: .utf8) == text.replacingOccurrences(of: ",\n    \"Best\"", with: "")
                .replacingOccurrences(of: "\"Best\",\n    ", with: ""))
        }
    }

    @Test("Sidecars and manifests that can't be written are reported")
    func unwritableDetails() async throws {
        let requests = Mutex<[String]>.Box([])
        try await withFolder { folder in
            // A folder in the way of each file.
            for name in ["Lake_1.jpg.json", "backup-manifest.json"] {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("\(name)/x"), withIntermediateDirectories: true)
            }
            let summary = await BackupExporter(client: echoClient(requests)).export(
                plan: [BackupPlanItem(photo: photo("1"), folders: [""], albumNames: [])],
                into: folder, options: options(sidecars: true, manifest: true)
            ) { _ in }
            #expect(summary.failures.first?.error.contains("not its JSON details") == true)
            #expect(summary.manifestURL == nil)
            #expect(summary.recordError?.contains("backup-manifest.json") == true)
        }
    }

    @Test("The manifest says what was backed up, counts a retry with the run it belongs to, and keeps other backups' results")
    func manifestScope() async throws {
        let requests = Mutex<[String]>.Box([])
        let exporter = BackupExporter(client: echoClient(requests))
        func plan(_ ids: String...) -> [BackupPlanItem] {
            ids.map { BackupPlanItem(photo: photo($0), folders: [""], albumNames: []) }
        }
        try await withFolder { folder in
            func manifest() throws -> [String: Any] {
                let data = try Data(contentsOf: folder.appendingPathComponent("backup-manifest.json"))
                return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            let library = options(manifest: true, scope: "Entire Library")
            let failed = BackupSummary(
                total: 5, downloaded: 3, skipped: 0,
                failures: [BackupFailure(photo: photo("1"), error: "x"), BackupFailure(photo: photo("2"), error: "x")],
                bytesDownloaded: 10, manifestURL: nil
            )
            _ = await exporter.export(plan: plan("1", "2"), into: folder, options: library, continuing: failed) { _ in }
            #expect(try manifest()["totalPhotos"] as? Int == 5)
            #expect(try manifest()["downloaded"] as? Int == 5)
            #expect(try manifest()["failedCount"] as? Int == 0)

            _ = await exporter.export(plan: plan("1"), into: folder, options: options(manifest: true, scope: "Album: Trip")) { _ in }
            #expect(try manifest()["scope"] as? String == "Album: Trip")
            let earlier = try #require(try manifest()["earlierBackups"] as? [[String: Any]])
            #expect(earlier.map { $0["scope"] as? String } == ["Entire Library"])
            #expect(earlier.first?["totalPhotos"] as? Int == 5)

            _ = await exporter.export(plan: plan("1", "2"), into: folder, options: library) { _ in }
            #expect((try manifest()["earlierBackups"] as? [[String: Any]])?.map { $0["scope"] as? String } == ["Album: Trip"])
        }
    }

    @Test("Backing up one album uses the same folder as a library backup, and still names the photo's other albums")
    func oneAlbumPlan() {
        let albums = [album(id: "10", title: "Trip"), album(id: "11", title: "Trip"), album(id: "12", title: "Best")]
        let plan = BackupExporter.buildPlan(
            photos: [Photo(id: "1")], albums: albums, albumMemberships: ["10": ["1"], "12": ["1"]],
            organizeIntoAlbumFolders: true, onlyAlbumID: "10"
        )
        #expect(plan.map(\.folders) == [["Trip_10"]])
        #expect(plan.map(\.albumNames) == [["Trip", "Best"]])
    }

    // MARK: - Problems That Affect Every File

    @Test("When the connection goes down, the backup stops instead of failing every photo")
    func stopsWithoutConnection() async throws {
        let requests = Mutex(0)
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            guard requests.withLock({ $0 += 1; return $0 }) <= 10 else { throw URLError(.notConnectedToInternet) }
            return (url, 200, headers, Data("x".utf8))
        }
        try await withFolder { folder in
            let plan = (1...200).map { BackupPlanItem(photo: photo(String($0)), folders: [""], albumNames: []) }
            let summary = await BackupExporter(client: client, reconnectPatience: .zero)
                .export(plan: plan, into: folder, options: options(manifest: true)) { _ in }
            #expect(summary.stopReason == .unreachable)
            #expect(summary.downloaded == 10)
            #expect(summary.failures.isEmpty)
            #expect(summary.manifestURL == nil)
            #expect(requests.withLock { $0 } < 30)
        }
    }

    @Test("Photos that can't be fetched don't stop the backup while Flickr itself still answers")
    func keepsGoingWhenOnlyPhotosFail() async throws {
        let headers = jpegHeaders
        let client = TransferMockProtocol.makeClient { url in
            if url.absoluteString.contains("flickr.test.login") { return (url, 200, [:], Data(#"{"stat":"ok"}"#.utf8)) }
            if url.lastPathComponent == "20_x_o.jpg" { return (url, 200, headers, Data("x".utf8)) }
            throw URLError(.notConnectedToInternet)
        }
        try await withFolder { folder in
            let plan = (1...20).map { BackupPlanItem(photo: photo(String($0)), folders: [""], albumNames: []) }
            let summary = await BackupExporter(client: client, reconnectPatience: .zero)
                .export(plan: plan, into: folder, options: options()) { _ in }
            #expect(summary.stopReason == nil)
            #expect(summary.failures.count == 19 && summary.downloaded == 1)
        }
    }

    @Test("A backup folder that disappears or never existed ends the backup with one message")
    func stopsWithoutFolder() async throws {
        let headers = jpegHeaders
        try await withFolder { folder in
            let root = folder.appendingPathComponent("Backup")
            let client = TransferMockProtocol.makeClient { url in
                if url.lastPathComponent.hasPrefix("3_") { try? FileManager.default.removeItem(at: root) }
                return (url, 200, headers, Data("x".utf8))
            }
            var serial = options(manifest: true)
            serial.maxConcurrent = 1
            let plan = (1...50).map { BackupPlanItem(photo: photo(String($0)), folders: [""], albumNames: []) }
            let summary = await BackupExporter(client: client).export(plan: plan, into: root, options: serial) { _ in }
            #expect(summary.stopReason == .backupFolderUnavailable)
            #expect(summary.downloaded == 2 && summary.failures.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: root.path))

            let file = folder.appendingPathComponent("file")
            try Data().write(to: file)
            let nowhere = await BackupExporter(client: client).export(plan: plan, into: file, options: serial) { _ in }
            #expect(nowhere.stopReason == .backupFolderUnavailable && nowhere.attemptedCount == 0)
        }
    }

    @Test("Problems that affect every file are told apart from those of one file")
    func recognizesProblems() {
        let full = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)])
        #expect(TransferProblem.isOutOfSpace(full))
        #expect(TransferProblem(full) == .startupDiskFull)
        #expect(TransferProblem.isVolumeGone(CocoaError(.fileWriteVolumeReadOnly)))
        #expect(TransferProblem(FlickrError.api(code: 98, message: "Invalid auth token")) == .signedOut)
        #expect(TransferProblem(UploadError.unconfirmed(reason: URLError(.timedOut))) == .unreachable)
        #expect(TransferProblem(FlickrError.api(code: 5, message: "Filetype was not recognized")) == nil)
        #expect(TransferProblem(URLError(.badServerResponse)) == nil)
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
