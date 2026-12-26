import Foundation
import Synchronization
import Testing
@testable import FlickrKit

private final class BackupMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackupMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Backup-Mock": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Backup-Mock"),
              let handler = Self.handlers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            var (resp, data) = try handler(request)
            var headers = resp.allHeaderFields as? [String: String] ?? [:]
            headers["Content-Length"] = String(data.count)
            resp = HTTPURLResponse(url: resp.url!, statusCode: resp.statusCode, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Album Ordering & Incremental Backup Exporter")
struct BackupAndOrderingTests {
    private func makeAlbum(id: String, title: String, primaryPhotoID: String = "1", photoCount: Int = 1) -> Album {
        Album(json: .object([
            "id": .string(id),
            "title": .object(["_content": .string(title)]),
            "description": .object(["_content": .string("")]),
            "photos": .int(photoCount),
            "videos": .int(0),
            "primary": .string(primaryPhotoID),
            "secret": .string("s"),
            "server": .string("1"),
        ]))
    }

    @Test("AlbumOrdering moves single and multi-selected items while preserving relative order")
    func albumOrderingMoves() {
        let ids = ["a", "b", "c", "d", "e"]

        // Single move backward
        #expect(AlbumOrdering.reordered(allIDs: ids, moving: ["d"], before: "b") == ["a", "d", "b", "c", "e"])

        // Single move forward
        #expect(AlbumOrdering.reordered(allIDs: ids, moving: ["a"], before: "d") == ["b", "c", "a", "d", "e"])

        // Multi-item move preserves relative order from `allIDs` even if `moving` is unsorted
        #expect(AlbumOrdering.reordered(allIDs: ids, moving: ["e", "b"], before: "d") == ["a", "c", "b", "e", "d"])

        // No-op when already immediately before target
        #expect(AlbumOrdering.reordered(allIDs: ids, moving: ["b"], before: "c") == nil)

        // No-op when dropping onto a moving item or unknown target
        #expect(AlbumOrdering.reordered(allIDs: ids, moving: ["b", "c"], before: "c") == nil)
        #expect(AlbumOrdering.reordered(allIDs: ids, moving: ["b"], before: "missing") == nil)
    }

    @Test("BackupExporter.buildPlan disambiguates duplicate album titles and assigns unfiled photos")
    func backupPlanLayout() {
        let p1 = Photo(id: "1", ownerID: "u1", secret: "s", server: "1", title: "Harbour / Dawn")
        let p2 = Photo(id: "2", ownerID: "u1", secret: "s", server: "1", title: "Loose Shot")

        let a1 = makeAlbum(id: "alb1", title: "Trips", primaryPhotoID: "1")
        let a2 = makeAlbum(id: "alb2", title: "Trips", primaryPhotoID: "1")

        let flat = BackupExporter.buildPlan(photos: [p1, p2], albums: [a1, a2], albumMemberships: ["alb1": ["1"]], organizeIntoAlbumFolders: false)
        #expect(flat.map(\.folders) == [[""], [""]])

        let organized = BackupExporter.buildPlan(
            photos: [p1, p2],
            albums: [a1, a2],
            albumMemberships: ["alb1": ["1"], "alb2": ["1"]],
            organizeIntoAlbumFolders: true
        )
        #expect(organized.count == 2)
        #expect(organized[0].folders == ["Trips_alb1", "Trips_alb2"])
        #expect(organized[0].albumNames == ["Trips", "Trips"])
        #expect(organized[1].folders == ["Not in an Album"])
        #expect(organized[1].albumNames.isEmpty)
    }

    @Test("BackupExporter downloads, clones multi-album photos, writes sidecars, and skips on incremental rerun")
    func backupExportAndIncrementalSkip() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-backup-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let p1 = Photo(
            id: "101",
            ownerID: "u1",
            secret: "sec1",
            server: "1",
            title: "Golden:Bridge",
            description: "Fog rolling in",
            isPublic: true,
            tags: ["sf", "bridge"],
            urls: ["o": "https://live.staticflickr.com/1/101_o.jpg"]
        )
        let p2 = Photo(
            id: "102",
            ownerID: "u1",
            secret: "sec2",
            server: "1",
            title: "Broken Photo",
            urls: ["o": "https://live.staticflickr.com/1/102_o.jpg"]
        )

        let a1 = makeAlbum(id: "a1", title: "California", primaryPhotoID: "101")
        let a2 = makeAlbum(id: "a2", title: "Favorites", primaryPhotoID: "101")

        let downloadHits = Mutex(0)
        let fail102 = Mutex(true)
        let session = BackupMockURLProtocol.makeSession { request in
            downloadHits.withLock { $0 += 1 }
            let url = request.url!
            if url.lastPathComponent.contains("102"), fail102.withLock({ $0 }) {
                let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Retry-After": "0.01"])!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]))
        }

        let client = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "u1", username: "tim", fullName: "Tim"),
            permission: .read,
            session: session
        )
        let exporter = BackupExporter(client: client)

        let plan = BackupExporter.buildPlan(
            photos: [p1, p2],
            albums: [a1, a2],
            albumMemberships: ["a1": ["101"], "a2": ["101"]],
            organizeIntoAlbumFolders: true
        )

        let exif = ["101": [ExifEntry(tag: "Model", label: "Camera", raw: "Nikon Z 7", clean: "Nikon Z 7")]]
        let vision = [
            "101": VisionResult(
                photo: p1,
                analysis: VisionAnalysis(
                    summary: "Suspension bridge emerging from coastal fog.",
                    suggestedTitle: "Bridge in Fog",
                    suggestedTags: ["bridge", "fog"],
                    subjects: ["bridge"],
                    quality: "Sharp",
                    notes: ""
                ),
                model: "gemma3:12b"
            )
        ]

        // Run 1: p1 succeeds (cloned into California + Favorites), p2 fails with HTTP 500
        let first = await exporter.export(
            plan: plan,
            into: tempRoot,
            options: BackupOptions(size: .original, skipExisting: true, writeJSONSidecars: true, writeManifest: true, organizeIntoAlbumFolders: true, maxConcurrent: 2),
            exifByPhotoID: exif,
            visionByPhotoID: vision
        ) { _ in }

        #expect(first.downloaded == 1)
        #expect(first.skipped == 0)
        #expect(first.failures.count == 1)
        #expect(first.failures.first?.photo.id == "102")
        #expect(first.bytesDownloaded == 6)

        let expectedFilename = "Golden-Bridge_101.jpg"
        let calFile = tempRoot.appendingPathComponent("California/\(expectedFilename)")
        let favFile = tempRoot.appendingPathComponent("Favorites/\(expectedFilename)")
        let calSidecar = calFile.appendingPathExtension("json")
        let manifest = tempRoot.appendingPathComponent("backup-manifest.json")

        #expect(FileManager.default.fileExists(atPath: calFile.path))
        #expect(FileManager.default.fileExists(atPath: favFile.path))
        #expect(FileManager.default.fileExists(atPath: calSidecar.path))
        #expect(FileManager.default.fileExists(atPath: manifest.path))

        let sidecarText = try String(contentsOf: calSidecar, encoding: .utf8)
        #expect(sidecarText.contains("Nikon Z 7"))
        #expect(sidecarText.contains("Bridge in Fog"))
        #expect(sidecarText.contains("California"))
        #expect(sidecarText.contains("Favorites"))

        // Run 2: p2 now succeeds, p1 MUST be skipped with zero network request for p1
        fail102.withLock { $0 = false }
        downloadHits.withLock { $0 = 0 }

        let second = await exporter.export(
            plan: plan,
            into: tempRoot,
            options: BackupOptions(size: .original, skipExisting: true, writeJSONSidecars: true, writeManifest: true, organizeIntoAlbumFolders: true, maxConcurrent: 2),
            exifByPhotoID: exif,
            visionByPhotoID: vision
        ) { _ in }

        #expect(second.skipped == 1)
        #expect(second.downloaded == 1)
        #expect(second.failures.isEmpty)
        #expect(downloadHits.withLock { $0 } == 1)
        #expect(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent("Not in an Album/Broken Photo_102.jpg").path))
    }

    @Test("LibraryIndex returns ordered album photoIDs and full membership map")
    func libraryIndexAlbumMemberships() async throws {
        let index = LibraryIndex(inMemory: true)
        let photos = ["p1", "p2", "p3"].map {
            Photo(id: $0, ownerID: "u1", secret: "s", server: "1", title: "Photo \($0)")
        }
        let albums = [
            makeAlbum(id: "alb1", title: "First", primaryPhotoID: "p3", photoCount: 2),
            makeAlbum(id: "alb2", title: "Second", primaryPhotoID: "p2", photoCount: 1),
        ]

        try await index.upsertPhotos(photos)
        try await index.replaceAlbums(albums)
        try await index.replaceAlbumMembership(albumID: "alb1", photoIDs: ["p3", "p1"])
        try await index.replaceAlbumMembership(albumID: "alb2", photoIDs: ["p2"])

        let ordered = try await index.photoIDs(inAlbum: "alb1")
        #expect(ordered == ["p3", "p1"])

        let all = try await index.allAlbumMemberships()
        #expect(all["alb1"] == ["p3", "p1"])
        #expect(all["alb2"] == ["p2"])
    }

    @Test("Downloader and BackupExporter block SSRF URLs, sanitize filenames, and refuse symlink/traversal escapes")
    func downloaderAndBackupSecurityGuards() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("flickrino-sec-backup-\(UUID().uuidString)", isDirectory: true)
        let outsideTarget = fm.temporaryDirectory
            .appendingPathComponent("flickrino-outside-\(UUID().uuidString).txt")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: outsideTarget)
        defer {
            try? fm.removeItem(at: tempRoot)
            try? fm.removeItem(at: outsideTarget)
        }

        let networkHits = Mutex(0)
        let session = BackupMockURLProtocol.makeSession { request in
            networkHits.withLock { $0 += 1 }
            let url = request.url!
            if url.absoluteString.contains("flickr.photos.getSizes") {
                // Return an untrusted host from getSizes to verify SSRF blocking
                let body = #"{"stat":"ok","sizes":{"size":[{"label":"Original","source":"https://evil.example/ssrf.jpg","width":100,"height":100}]}}"#
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(body.utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data([0xFF, 0xD8, 0xFF, 0xE0]))
        }

        let client = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "u1", username: "tim", fullName: "Tim"),
            permission: .read,
            session: session
        )

        // 1. Untrusted URL in `urls` AND untrusted `getSizes` fallback must both be rejected by Downloader & BackupExporter
        let ssrfPhoto = Photo(
            id: "999",
            title: "Evil",
            urls: ["o": "https://evil.example/steal.jpg"]
        )
        let downloader = Downloader(client: client)
        let dlResults = await downloader.download(photos: [ssrfPhoto], size: .original, into: tempRoot) { _, _, _ in }
        #expect(dlResults.count == 1)
        #expect(dlResults[0].succeeded == false)

        // 2. Downloader sanitizes malicious photo ID/title and never follows an existing destination symlink
        let symlinkDest = tempRoot.appendingPathComponent("Safe_escape.jpg")
        try fm.createSymbolicLink(at: symlinkDest, withDestinationURL: outsideTarget)

        let traversalPhoto = Photo(
            id: "../../escape",
            title: "Safe",
            urls: ["o": "https://live.staticflickr.com/1/101_o.jpg"]
        )
        let safeDl = await downloader.download(photos: [traversalPhoto], size: .original, into: tempRoot) { _, _, _ in }
        #expect(safeDl[0].succeeded == true)
        if let savedURL = safeDl[0].fileURL {
            #expect(SecureFileIO.isContained(savedURL, inside: tempRoot))
            #expect(savedURL.lastPathComponent == "Safe_escape-2.jpg")
        }
        // Outside file pointed to by symlink must remain completely untouched
        #expect(try String(contentsOf: outsideTarget, encoding: .utf8) == "precious")

        // 3. BackupExporter rejects path traversal folder names & symlink destinations
        let exporter = BackupExporter(client: client)
        let validPhoto = Photo(
            id: "500",
            title: "Bridge",
            urls: ["o": "https://live.staticflickr.com/1/500_o.jpg"]
        )
        let traversalPlan = [BackupPlanItem(photo: validPhoto, folders: ["../../escape"], albumNames: ["Escape"])]
        let traversalSummary = await exporter.export(
            plan: traversalPlan,
            into: tempRoot,
            options: BackupOptions(size: .original, skipExisting: true, writeJSONSidecars: false, writeManifest: false)
        ) { _ in }
        #expect(traversalSummary.downloaded == 0)
        #expect(traversalSummary.failures.count == 1)

        // Pre-plant a symlink at BackupExporter's exact destination path: must refuse to overwrite!
        let albumDir = tempRoot.appendingPathComponent("AlbumA", isDirectory: true)
        try fm.createDirectory(at: albumDir, withIntermediateDirectories: true)
        let poisonedDest = albumDir.appendingPathComponent("Bridge_500.jpg")
        try fm.createSymbolicLink(at: poisonedDest, withDestinationURL: outsideTarget)

        // existingPhotoFile must ignore symlinks
        #expect(BackupExporter.existingPhotoFile(photoID: "500", in: albumDir) == nil)

        let symlinkPlan = [BackupPlanItem(photo: validPhoto, folders: ["AlbumA"], albumNames: ["AlbumA"])]
        let symlinkSummary = await exporter.export(
            plan: symlinkPlan,
            into: tempRoot,
            options: BackupOptions(size: .original, skipExisting: true, writeJSONSidecars: false, writeManifest: false)
        ) { _ in }
        #expect(symlinkSummary.downloaded == 0)
        #expect(symlinkSummary.skipped == 0)
        #expect(symlinkSummary.failures.count == 1)
        #expect(try String(contentsOf: outsideTarget, encoding: .utf8) == "precious")

        // 4. canonicalFilename sanitizes hostile IDs & extensions
        let cleanName = BackupExporter.canonicalFilename(
            for: Photo(id: "../../123?x=1", title: "../My:Photo"),
            extension: "jpg/../../sh"
        )
        #expect(!cleanName.contains("/"))
        #expect(!cleanName.contains(".."))
        #expect(!cleanName.contains("?"))
    }

    @Test("File transfers get a long deadline while REST calls keep a short one")
    func transferSessionsAllowLongRunningFiles() {
        let client = FlickrClient(app: FlickrAppCredentials(key: "k", secret: "s"))
        #expect(client.session.configuration.timeoutIntervalForResource == 300)
        #expect(client.downloadSession.configuration.timeoutIntervalForResource >= 6 * 60 * 60)
        #expect(client.uploadSession.configuration.timeoutIntervalForResource >= 6 * 60 * 60)
    }

    @Test("BackupExporter saves the video stream, replaces a poster-only backup, and then skips it")
    func backupExportsVideoStreamInsteadOfPoster() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("flickrino-video-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let video = Photo(
            id: "700",
            ownerID: "u1",
            secret: "s",
            server: "1",
            title: "Clip",
            media: "video",
            urls: ["o": "https://live.staticflickr.com/1/700_o.jpg", "l": "https://live.staticflickr.com/1/700_b.jpg"]
        )
        // What an earlier version left behind.
        let poster = root.appendingPathComponent("Clip_700.jpg")
        try Data([0xFF, 0xD8]).write(to: poster)

        let downloads = Mutex<[String]>([])
        let session = BackupMockURLProtocol.makeSession { request in
            let url = request.url!
            if url.absoluteString.contains("flickr.photos.getSizes") {
                let body = #"{"stat":"ok","sizes":{"size":[{"label":"Original","source":"https://live.staticflickr.com/1/700_o.jpg","width":1920,"height":1080,"media":"photo"},{"label":"1080p","source":"https://www.flickr.com/photos/u1/700/play/1080p/s/","width":1920,"height":1080,"media":"video"},{"label":"Video Original","source":"https://www.flickr.com/photos/u1/700/play/orig/s/","width":1920,"height":1080,"media":"video"}]}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            downloads.withLock { $0.append(url.path) }
            let headers = ["Content-Type": "video/quicktime"]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data([1, 2, 3, 4]))
        }
        let client = FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "u1", username: "u", fullName: "U"),
            session: session
        )
        let plan = [BackupPlanItem(photo: video, folders: [""], albumNames: [])]
        let options = BackupOptions(size: .original, skipExisting: true, writeJSONSidecars: false, writeManifest: false)

        let first = await BackupExporter(client: client).export(plan: plan, into: root, options: options) { _ in }
        #expect(first.downloaded == 1)
        #expect(first.skipped == 0)
        #expect(downloads.withLock { $0 }.count == 1)
        #expect(downloads.withLock { $0 }.first?.contains("/play/orig/") == true)
        #expect(try Data(contentsOf: root.appendingPathComponent("Clip_700.mov")) == Data([1, 2, 3, 4]))
        #expect(fm.fileExists(atPath: poster.path))

        let second = await BackupExporter(client: client).export(plan: plan, into: root, options: options) { _ in }
        #expect(second.skipped == 1)
        #expect(second.downloaded == 0)
        #expect(downloads.withLock { $0 }.count == 1)
    }

    @Test("A video with no downloadable stream fails instead of saving its poster")
    func backupFailsWhenVideoStreamIsMissing() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-video-missing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = BackupMockURLProtocol.makeSession { request in
            let body = #"{"stat":"ok","sizes":{"size":[{"label":"Original","source":"https://live.staticflickr.com/1/701_o.jpg","width":10,"height":10,"media":"photo"}]}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let client = FlickrClient(app: FlickrAppCredentials(key: "k", secret: "s"), session: session)
        let video = Photo(id: "701", title: "Clip", media: "video", urls: ["o": "https://live.staticflickr.com/1/701_o.jpg"])
        let summary = await BackupExporter(client: client).export(
            plan: [BackupPlanItem(photo: video, folders: [""], albumNames: [])],
            into: root,
            options: BackupOptions(writeJSONSidecars: false, writeManifest: false)
        ) { _ in }
        #expect(summary.downloaded == 0)
        #expect(summary.failures.count == 1)
    }
}
