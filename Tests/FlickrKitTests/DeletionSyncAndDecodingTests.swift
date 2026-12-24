import Foundation
import Synchronization
import Testing
@testable import FlickrKit

/// A fake account whose listing, reported total, and surviving photos can each be set separately.
private final class FakeAccount: Sendable {
    struct State {
        var listed: [String]
        var total: Int
        var alive: Set<String>
        var probesFail = false
    }

    let state: Mutex<State>
    let calls = Mutex<[String]>([])

    init(ids: [String]) {
        state = Mutex(State(listed: ids, total: ids.count, alive: Set(ids)))
    }

    var client: FlickrClient {
        FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "42@N00", username: "u", fullName: "U"),
            session: FakeAccountProtocol.makeSession(for: self)
        )
    }

    /// Runs `work` and returns the calls it made; full ID listings are recorded as "list".
    func calls(during work: () async throws -> Void) async rethrows -> [String] {
        calls.withLock { $0.removeAll() }
        try await work()
        return calls.withLock { $0 }
    }

    func respond(to request: URLRequest) -> String {
        let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
        let state = state.withLock { $0 }
        let method = query["method"] ?? ""
        let isListing = method == "flickr.people.getPhotos" && query["per_page"] != "1"
        calls.withLock { $0.append(isListing ? "list" : method) }

        switch method {
        case "flickr.photosets.getList":
            return #"{"stat":"ok","photosets":{"page":1,"pages":1,"photoset":[]}}"#
        case "flickr.photos.recentlyUpdated":
            return #"{"stat":"ok","photos":{"page":1,"pages":1,"total":0,"photo":[]}}"#
        case "flickr.people.getPhotos":
            let photos = state.listed.map { #"{"id":"\#($0)","owner":"42@N00","secret":"s","server":"1","title":"P"}"# }
            return #"{"stat":"ok","photos":{"page":1,"pages":1,"total":\#(state.total),"photo":[\#(photos.joined(separator: ","))]}}"#
        case "flickr.photos.getInfo":
            let id = query["photo_id"] ?? ""
            if state.probesFail { return #"{"stat":"fail","code":105,"message":"Service currently unavailable"}"# }
            return state.alive.contains(id)
                ? #"{"stat":"ok","photo":{"id":"\#(id)"}}"#
                : #"{"stat":"fail","code":1,"message":"Photo not found"}"#
        default:
            return #"{"stat":"ok"}"#
        }
    }
}

private final class FakeAccountProtocol: URLProtocol, @unchecked Sendable {
    private static let accounts = Mutex<[String: FakeAccount]>([:])

    static func makeSession(for account: FakeAccount) -> URLSession {
        let token = UUID().uuidString
        accounts.withLock { $0[token] = account }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeAccountProtocol.self]
        config.httpAdditionalHeaders = ["X-Fake-Account": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Fake-Account"),
              let account = Self.accounts.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(account.respond(to: request).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Photos deleted on flickr.com")
struct DeletedPhotoSyncTests {
    private func indexed(_ account: FakeAccount) async throws -> LibraryIndex {
        let index = LibraryIndex(inMemory: true)
        _ = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        // Rows written in the same instant as the next sync count as new, so let the clock move.
        try await Task.sleep(for: .milliseconds(5))
        return index
    }

    private func ids(in index: LibraryIndex) async throws -> Set<String> {
        Set(try await index.search(limit: 1_000).photos.map(\.id))
    }

    @Test("An incremental sync removes a deleted photo and does no extra work when nothing was deleted")
    func removesDeletedPhoto() async throws {
        let account = FakeAccount(ids: ["1", "2", "3"])
        let index = try await indexed(account)

        let quiet = try await account.calls {
            let stats = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
            #expect(!stats.lastSyncHadChanges)
        }
        #expect(!quiet.contains("list"))

        account.state.withLock { $0 = .init(listed: ["1", "3"], total: 2, alive: ["1", "3"]) }
        let stats = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        #expect(stats.lastSyncHadChanges)
        #expect(try await ids(in: index) == ["1", "3"])
    }

    @Test("A photo missing from the listing but still on Flickr is kept, and the library is not relisted every time")
    func keepsPhotoTheListingSkipped() async throws {
        let account = FakeAccount(ids: ["1", "2", "3"])
        let index = try await indexed(account)
        account.state.withLock { $0.listed = ["1", "3"]; $0.total = 2 }

        let first = try await account.calls {
            _ = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        }
        #expect(first.contains("list"))
        #expect(try await ids(in: index) == ["1", "2", "3"])

        let second = try await account.calls {
            _ = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        }
        #expect(!second.contains("list"))
    }

    @Test("A response that looks like an empty library removes nothing", arguments: [false, true])
    func survivesEmptyListing(forceFull: Bool) async throws {
        let all = (1...120).map(String.init)
        let account = FakeAccount(ids: all)
        let index = try await indexed(account)
        account.state.withLock { $0.listed = []; $0.total = 0 }
        _ = try await LibrarySyncer.sync(client: account.client, index: index, forceFull: forceFull) { _ in }
        #expect(try await ids(in: index) == Set(all))
    }

    @Test("When Flickr cannot confirm a deletion, nothing is removed and the next sync checks again")
    func retriesUnconfirmedDeletion() async throws {
        let account = FakeAccount(ids: ["1", "2"])
        let index = try await indexed(account)
        account.state.withLock { $0 = .init(listed: ["1"], total: 1, alive: ["1"], probesFail: true) }
        _ = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        #expect(try await ids(in: index) == ["1", "2"])

        account.state.withLock { $0.probesFail = false }
        _ = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        #expect(try await ids(in: index) == ["1"])
    }

    @Test("A large cleanup is confirmed from a sample instead of one lookup per photo")
    func largeCleanupUsesSample() async throws {
        let account = FakeAccount(ids: (1...200).map(String.init))
        let index = try await indexed(account)
        account.state.withLock { $0 = .init(listed: ["1"], total: 1, alive: ["1"]) }
        let calls = try await account.calls {
            _ = try await LibrarySyncer.sync(client: account.client, index: index) { _ in }
        }
        #expect(try await ids(in: index) == ["1"])
        #expect(calls.filter { $0 == "flickr.photos.getInfo" }.count <= 50)
    }
}

@Suite("Fast JSON columns and narrow EXIF reads")
struct CompactJSONTests {
    private func with<T>(_ json: String, _ body: (UnsafeBufferPointer<UInt8>) -> T) -> T {
        Array(json.utf8).withUnsafeBufferPointer(body)
    }

    private let awkward = ["", "New York", "café 🌅", #"say "hi""#, #"back\slash\"#, "line\nbreak\ttab", "a/b", "[1,2]", "{}", "trailing\\"]

    @Test("Reads back exactly what JSONEncoder writes")
    func roundTrips() throws {
        let encoder = JSONEncoder()
        let array = String(decoding: try encoder.encode(awkward), as: UTF8.self)
        #expect(with(array, CompactJSON.stringArray) == awkward)
        #expect(with("[]", CompactJSON.stringArray) == [])

        let map = Dictionary(uniqueKeysWithValues: awkward.map { ("k" + $0, $0) })
        #expect(with(String(decoding: try encoder.encode(map), as: UTF8.self), CompactJSON.stringMap) == map)
        #expect(with("{}", CompactJSON.stringMap) == [:])

        let entries = awkward.enumerated().map {
            ExifEntry(tagspace: "IFD0", tag: $1, label: $1, raw: $1, clean: $0.isMultiple(of: 2) ? $1 : nil)
        }
        let exif = String(decoding: try encoder.encode(entries), as: UTF8.self)
        #expect(with(exif) { CompactJSON.exifEntries($0) } == entries)
    }

    @Test("Declines anything unexpected so the caller falls back to JSONDecoder", arguments: [
        "", "[", "[\"a\"", "[\"a\",]", "[1]", "[\"a\"] ", "[ \"a\"]", "[\"a\\u00e9\"]", "[\"a\\\"]", "null",
    ])
    func declinesUnknownShapes(json: String) {
        #expect(with(json, CompactJSON.stringArray) == nil)
        #expect(with(json, CompactJSON.stringMap) == nil)
        #expect(with(json) { CompactJSON.exifEntries($0) } == nil)
    }

    @Test("Text the fast reader declines is still loaded")
    func controlCharactersSurviveStorage() async throws {
        let index = LibraryIndex(inMemory: true)
        let entry = ExifEntry(tag: "Model", raw: "Z\u{01}7")
        try await index.upsertPhotos([Photo(id: "1", tags: ["a\u{01}b"])])
        try await index.saveExifEntries([entry], for: "1")
        #expect(try await index.photo(id: "1")?.tags == ["a\u{01}b"])
        #expect(try await index.allExifEntries(for: ["1"]) == ["1": [entry]])
    }

    @Test("Charts and CSV are identical whether EXIF is read in full or narrowed")
    func narrowReadMatchesFullRead() async throws {
        let index = LibraryIndex(inMemory: true)
        let cache = ExifCache(libraryIndex: index)
        // Spelled out rather than taken from `exifTags`, so a tag missing there changes the result.
        let tags = [
            "Make", "Model", "LensModel", "Lens", "LensType", "LensID", "LensSpec",
            "FocalLength", "FocalLengthIn35mmFormat", "FNumber", "ApertureValue", "MaxApertureValue",
            "ISO", "ISOSpeedRatings", "ISOSetting", "RecommendedExposureIndex",
            "ExposureTime", "ShutterSpeed", "ShutterSpeedValue", "Orientation",
        ]
        #expect(Set(tags) == MetadataAnalyzer.exifTags)
        var photos: [Photo] = []
        for (i, tag) in tags.enumerated() {
            photos.append(Photo(id: "\(i)", title: "P\(i)"))
            await cache.store([
                ExifEntry(tag: "Model", raw: "Z 7"),
                ExifEntry(tag: "MakerNote", raw: "noise"),
                ExifEntry(tag: tag, raw: "\(i + 1).5"),
            ], for: "\(i)")
        }
        photos.append(Photo(id: "maker-only"))
        await cache.store([ExifEntry(tag: "MakerNote", raw: "noise")], for: "maker-only")
        photos.append(Photo(id: "none"))
        await cache.store([], for: "none")

        let ids = Set(photos.map(\.id))
        let full = await cache.allEntries(for: ids)
        let narrow = await cache.allEntries(for: ids, onlyTags: MetadataAnalyzer.exifTags)
        #expect(narrow.keys.sorted() == full.keys.sorted())
        #expect(narrow["0"]?.contains { $0.tag == "MakerNote" } == false)

        let expected = MetadataAnalyzer.analyze(photos: photos, exif: full)
        let actual = MetadataAnalyzer.analyze(photos: photos, exif: narrow)
        #expect(expected.withExif == photos.count - 1)
        #expect(try MetadataAnalyzer.exportSummaryJSON(actual) == MetadataAnalyzer.exportSummaryJSON(expected))
        #expect(MetadataAnalyzer.exportCSV(photos: photos, exif: narrow) == MetadataAnalyzer.exportCSV(photos: photos, exif: full))
    }

    @Test("Reading cached EXIF still works in a canceled task, as Analytics needs after Stop")
    func readsAfterCancellation() async throws {
        let cache = ExifCache(libraryIndex: LibraryIndex(inMemory: true))
        await cache.store([ExifEntry(tag: "ISO", raw: "100")], for: "1")
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await cache.allEntries(for: ["1"], onlyTags: MetadataAnalyzer.exifTags)
        }
        task.cancel()
        #expect(await task.value["1"]?.count == 1)
    }
}
