import Foundation
import SQLite3
import Synchronization
import Testing
@testable import FlickrKit

/// A paged account that can change, go blank, or miscount while it is being read.
private final class PagedAccount: Sendable {
    struct AlbumState {
        var photoIDs: [String]
        var updated = 1
        /// The API error to answer with when the album's photos are requested.
        var failure: Int?
        /// Overrides the count in the album list.
        var listedCount: Int?
    }

    struct State {
        /// Newest first, as Flickr lists them.
        var photos: [String]
        var albums: [String: AlbumState] = [:]
        var recent: [String] = []
        var pageSize = 2
        /// Added to every total the photo list reports.
        var miscount = 0
        /// Requests answered with an empty page, as "method:page".
        var blank: Set<String> = []
        /// Requests answered with an API error, as "method" or "method:page".
        var failing: Set<String> = []
        /// Replaces the whole album list reply.
        var albumListReply: String?
        var serverDate: String?
        /// Runs after a request has been answered.
        var afterReply: (@Sendable (String, inout State) -> Void)?
        var requests: [String] = []
        var minDates: [Int] = []
    }

    let state: Mutex<State>

    init(_ photos: [String], albums: [String: AlbumState] = [:]) {
        state = Mutex(State(photos: photos, albums: albums))
    }

    func change(_ body: @Sendable (inout State) -> Void) { state.withLock { body(&$0) } }

    var client: FlickrClient {
        FlickrClient(
            app: FlickrAppCredentials(key: "k", secret: "s"),
            token: FlickrAccessToken(token: "t", secret: "ts", userID: "42@N00", username: "u", fullName: "U"),
            session: PagedAccountProtocol.makeSession(for: self)
        )
    }

    /// Syncs and returns the stats along with the requests it took. Full ID listings appear as "list".
    @discardableResult
    func sync(_ index: LibraryIndex, full: Bool = false) async throws -> (stats: IndexStats, requests: [String]) {
        state.withLock { $0.requests = [] }
        let stats = try await LibrarySyncer.sync(client: client, index: index, forceFull: full) { _ in }
        // Rows written in the same instant as the next sync count as new, so let the clock move.
        try await Task.sleep(for: .milliseconds(5))
        return (stats, state.withLock { $0.requests })
    }

    func respond(to query: [String: String]) -> (body: String, date: String?) {
        state.withLock { state in
            let method = (query["method"] ?? "").replacingOccurrences(of: "flickr.", with: "")
            let page = Int(query["page"] ?? "") ?? 1
            let key = query["photoset_id"] ?? query["photo_id"] ?? String(page)
            let isCount = query["per_page"] == "1"
            let isIDList = method == "people.getPhotos" && query["extras"] == nil && !isCount
            state.requests.append(isIDList ? "list" : isCount ? "count" : "\(method):\(key)")
            if let minDate = query["min_date"].flatMap(Int.init) { state.minDates.append(minDate) }
            let body = answer(method, query: query, page: page, size: isCount ? 1 : state.pageSize, state: state)
            state.afterReply?("\(method):\(key)", &state)
            return (body, state.serverDate)
        }
    }

    private func answer(_ method: String, query: [String: String], page: Int, size: Int, state: State) -> String {
        if state.failing.contains(method) || state.failing.contains("\(method):\(page)") {
            return #"{"stat":"fail","code":0,"message":"Failed"}"#
        }
        func list(_ ids: [String], total: Int) -> String {
            let isBlank = state.blank.contains("\(method):\(page)")
            let shown = isBlank ? [] : Array(ids.dropFirst((page - 1) * size).prefix(size))
            let photos = shown.map { #"{"id":"\#($0)","owner":"42@N00","secret":"s","server":"1","title":"P\#($0)","ispublic":1}"# }
            let pages = max(1, (total + size - 1) / size)
            return #"{"page":\#(page),"pages":\#(pages),"total":\#(total),"photo":[\#(photos.joined(separator: ","))]}"#
        }

        switch method {
        case "people.getPhotos":
            return #"{"stat":"ok","photos":\#(list(state.photos, total: state.photos.count + state.miscount))}"#
        case "photos.recentlyUpdated":
            return #"{"stat":"ok","photos":\#(list(state.recent, total: state.recent.count))}"#
        case "photosets.getList":
            if let reply = state.albumListReply { return reply }
            let albums = state.albums.sorted { $0.key < $1.key }.map { id, album in
                #"{"id":"\#(id)","title":{"_content":"\#(id)"},"photos":\#(album.listedCount ?? album.photoIDs.count),"videos":0,"date_update":"\#(album.updated)"}"#
            }
            return #"{"stat":"ok","photosets":{"page":1,"pages":1,"total":\#(albums.count),"photoset":[\#(albums.joined(separator: ","))]}}"#
        case "photosets.getPhotos":
            guard let album = state.albums[query["photoset_id"] ?? ""] else {
                return #"{"stat":"fail","code":1,"message":"Photoset not found"}"#
            }
            if let code = album.failure { return #"{"stat":"fail","code":\#(code),"message":"Failed"}"# }
            return #"{"stat":"ok","photoset":\#(list(album.photoIDs, total: album.photoIDs.count))}"#
        case "photos.getInfo":
            let id = query["photo_id"] ?? ""
            return state.photos.contains(id)
                ? #"{"stat":"ok","photo":{"id":"\#(id)"}}"#
                : #"{"stat":"fail","code":1,"message":"Photo not found"}"#
        default:
            return #"{"stat":"ok"}"#
        }
    }
}

private final class PagedAccountProtocol: URLProtocol, @unchecked Sendable {
    private static let accounts = Mutex<[String: PagedAccount]>([:])

    static func makeSession(for account: PagedAccount) -> URLSession {
        let token = UUID().uuidString
        accounts.withLock { $0[token] = account }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PagedAccountProtocol.self]
        config.httpAdditionalHeaders = ["X-Paged-Account": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Paged-Account"),
              let account = Self.accounts.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (body, date) = account.respond(to: OAuth1.parseFormEncoded(request.url?.query ?? ""))
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: date.map { ["Date": $0] }
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func ids(in index: LibraryIndex) async throws -> Set<String> { try await index.allPhotoIDs() }

@Suite("Sync never claims photos it does not have")
struct SyncCompletenessTests {
    /// Makes the last comparison with Flickr's list look too old to rely on.
    private func expireChecks(_ index: LibraryIndex) async throws {
        try await index.setMetaValue("1", for: LibrarySyncer.libraryCheckKey)
    }

    @Test("A photo that slips between pages because another was deleted is still indexed")
    func deletionWhilePaging() async throws {
        let account = PagedAccount(["1", "2", "3", "4", "5", "6"])
        account.change {
            $0.afterReply = { key, state in
                if key == "people.getPhotos:1" { state.photos.removeAll { $0 == "1" } }
            }
        }
        let index = LibraryIndex(inMemory: true)
        let stats = try await account.sync(index).stats
        #expect(try await ids(in: index) == ["2", "3", "4", "5", "6"])
        #expect(stats.lastFullSync != nil)
    }

    @Test("A photo pushed past the last page by an upload is still indexed")
    func uploadWhilePaging() async throws {
        let account = PagedAccount(["4", "3", "2", "1"])
        account.change {
            $0.afterReply = { key, state in
                if key == "people.getPhotos:1", !state.photos.contains("9") { state.photos.insert("9", at: 0) }
            }
        }
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        #expect(try await ids(in: index) == ["1", "2", "3", "4", "9"])
    }

    @Test("A blank last page fails the sync instead of passing for the end of the library")
    func blankLastPage() async throws {
        let account = PagedAccount(["1", "2", "3"])
        account.change { $0.blank = ["people.getPhotos:2"] }
        let index = LibraryIndex(inMemory: true)
        await #expect(throws: FlickrError.self) { try await account.sync(index) }
        #expect(try await index.stats().lastFullSync == nil)

        account.change { $0.blank = [] }
        #expect(try await account.sync(index).stats.lastFullSync != nil)
        #expect(try await ids(in: index) == ["1", "2", "3"])
    }

    @Test("A total that is off for good is accepted once two reads agree, and not looked into again")
    func persistentMiscount() async throws {
        let account = PagedAccount(["1", "2", "3"])
        account.change { $0.miscount = 1 }
        let index = LibraryIndex(inMemory: true)
        #expect(try await account.sync(index).stats.lastFullSync != nil)
        #expect(try await !account.sync(index).requests.contains("list"))
    }

    @Test("A total that is off by a lot is never accepted")
    func largeMiscount() async throws {
        let account = PagedAccount(["1", "2", "3"])
        account.change { $0.pageSize = 500; $0.miscount = 100 }
        let index = LibraryIndex(inMemory: true)
        await #expect(throws: FlickrError.self) { try await account.sync(index) }
        #expect(try await index.stats().lastFullSync == nil)
    }

    @Test("A photo the index lacks is added when the counts differ")
    func incrementalAddsMissingPhoto() async throws {
        let account = PagedAccount(["1", "2", "3"])
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        account.change { $0.photos.append("4") }

        let (stats, requests) = try await account.sync(index)
        #expect(requests.contains("list"))
        #expect(stats.lastSyncHadChanges)
        #expect(try await index.photo(id: "4")?.title == "P4")
        #expect(try await !account.sync(index).requests.contains("list"))
    }

    @Test("When missing photos can't be fetched, the index stops claiming to be complete until they are")
    func unfetchableMissingPhoto() async throws {
        let account = PagedAccount(["1", "2", "3"])
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        account.change { $0.photos.append("4"); $0.failing = ["people.getPhotos:2"] }

        await #expect(throws: FlickrError.self) { try await account.sync(index) }
        #expect(try await index.stats().lastFullSync == nil)
        #expect(try await ids(in: index) == ["1", "2", "3"])

        account.change { $0.failing = [] }
        #expect(try await account.sync(index).stats.lastFullSync != nil)
        #expect(try await ids(in: index) == ["1", "2", "3", "4"])
    }

    @Test("One photo too many and one too few are found although the counts agree")
    func equalCounts() async throws {
        let account = PagedAccount(["1", "2", "3"])
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        account.change { $0.photos = ["2", "3", "4"] }
        #expect(try await !account.sync(index).requests.contains("list"))

        try await expireChecks(index)
        try await account.sync(index)
        #expect(try await ids(in: index) == ["2", "3", "4"])
        #expect(try await !account.sync(index).requests.contains("list"))
    }

    @Test("A sync that finds the index damaged starts over and fills a new one")
    func damagedIndex() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        let account = PagedAccount(["1", "2", "3"])
        try await account.sync(LibraryIndex(fileURL: url))

        try damagePhotosTable(at: url)

        let index = LibraryIndex(fileURL: url)
        #expect(try await account.sync(index).stats.lastFullSync != nil)
        #expect(try await ids(in: index) == ["1", "2", "3"])
        #expect(try await index.takeDamagedCopyURL() != nil)
    }

    @Test("A sync during which something else finds the index damaged starts over")
    func damagedDuringSync() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        let account = PagedAccount((1...8).map(String.init))
        let index = LibraryIndex(fileURL: url)
        let isFirst = Mutex(true)

        let stats = try await LibrarySyncer.sync(client: account.client, index: index, onPageIndexed: {
            guard isFirst.withLock({ value in defer { value = false }; return value }) else { return }
            try? damagePhotosTable(at: url)
            while await index.fileRevision == 0 { _ = try? await index.stats() }
        }) { _ in }

        #expect(await index.fileRevision == 1)
        #expect(stats.lastFullSync != nil)
        #expect(try await ids(in: index) == Set((1...8).map(String.init)))
    }

    @Test("Many missing photos are removed together only if the listing is whole", arguments: [0, 1])
    func removesManyPhotos(miscount: Int) async throws {
        let account = PagedAccount((1...80).map(String.init))
        account.change { $0.pageSize = 500 }
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        account.change { $0.photos = ["1", "2", "3"]; $0.miscount = miscount }

        let requests = try await account.sync(index).requests
        let lookups = requests.count { $0.hasPrefix("photos.getInfo") }
        #expect(lookups > 0 && lookups <= 50)
        #expect(try await index.photoCount() == (miscount == 0 ? 3 : 80 - lookups))
    }

    @Test("When one of many missing photos turns out to exist, only those checked are removed")
    func keepsUncheckedPhotos() async throws {
        let account = PagedAccount((1...80).map(String.init))
        account.change { $0.pageSize = 500 }
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        account.change {
            $0.photos = ["1", "2", "3"]
            // Comes back on flickr.com right after it was missing from the list.
            $0.afterReply = { key, state in
                if key.hasPrefix("photos.getInfo"), !state.photos.contains("80") { state.photos += (4...80).map(String.init) }
            }
        }
        try await account.sync(index)
        #expect(try await index.photoCount() >= 79)
    }

    @Test("A blank page of recent changes fails the sync, and the next one starts from the same point")
    func blankUpdatesPage() async throws {
        let account = PagedAccount(["1", "2", "3"])
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        account.change { $0.recent = ["1", "2", "3"]; $0.blank = ["photos.recentlyUpdated:2"]; $0.minDates = [] }
        await #expect(throws: FlickrError.self) { try await account.sync(index) }

        account.change { $0.blank = [] }
        try await account.sync(index)
        #expect(Set(account.state.withLock { $0.minDates }).count == 1)
    }

    @Test("Changes are asked for by Flickr's clock, not the Mac's")
    func usesServerClock() async throws {
        let account = PagedAccount(["1"])
        account.change { $0.serverDate = "Sat, 01 Jun 2024 12:00:00 GMT" }
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        try await account.sync(index)
        #expect(account.state.withLock { $0.minDates } == [1_717_243_200 - 300])

        // Without it, the overlap has to cover a clock that is off.
        account.change { $0.serverDate = nil; $0.minDates = [] }
        try await account.sync(index)
        let before = Date()
        try await account.sync(index)
        let since = try #require(account.state.withLock { $0.minDates.last })
        #expect(Double(since) < before.timeIntervalSince1970 - 3_500)
    }
}

@Suite("Album sync")
struct AlbumSyncTests {
    private func synced(_ account: PagedAccount) async throws -> LibraryIndex {
        let index = LibraryIndex(inMemory: true)
        try await account.sync(index)
        return index
    }

    @Test("Swapping or reordering photos on flickr.com is noticed although the count stays the same")
    func sameCountChange() async throws {
        let account = PagedAccount(["1", "2", "3"], albums: ["a": .init(photoIDs: ["1", "2"])])
        let index = try await synced(account)
        account.change { $0.albums["a"] = .init(photoIDs: ["3", "1"], updated: 2) }
        #expect(try await account.sync(index).stats.lastSyncHadChanges)
        #expect(try await index.photoIDs(inAlbum: "a") == ["3", "1"])

        let quiet = try await account.sync(index)
        #expect(!quiet.requests.contains("photosets.getPhotos:a"))
        #expect(!quiet.stats.lastSyncHadChanges)
    }

    @Test("Albums not checked for a week are re-read a few at a time")
    func periodicRecheck() async throws {
        let albums = (0..<50).map { (String(format: "a%02d", $0), PagedAccount.AlbumState(photoIDs: ["1"])) }
        let account = PagedAccount(["1", "2"], albums: Dictionary(uniqueKeysWithValues: albums))
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        let index = LibraryIndex(fileURL: url)
        try await account.sync(index)
        // A change that left no trace in the album list.
        account.change { state in for id in state.albums.keys { state.albums[id]?.photoIDs = ["2"] } }

        #expect(try await !account.sync(index).requests.contains { $0.hasPrefix("photosets.getPhotos") })

        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "UPDATE albums SET members_checked_at = 1;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        for remaining in [30, 10, 0] {
            try await account.sync(index)
            #expect(try await index.allAlbumMemberships().values.filter { $0 == ["1"] }.count == remaining)
        }
    }

    @Test("One album that can't be read keeps its photos, is reported, and is retried", arguments: [false, true])
    func failingAlbum(full: Bool) async throws {
        let account = PagedAccount(["1", "2", "3"], albums: [
            "a": .init(photoIDs: ["1"]), "b": .init(photoIDs: ["2"]),
        ])
        let index = try await synced(account)
        account.change {
            $0.albums["a"] = .init(photoIDs: ["1", "3"], updated: 2, failure: 0)
            $0.albums["b"] = .init(photoIDs: ["2", "3"], updated: 2)
        }
        let stats = try await account.sync(index, full: full).stats
        #expect(stats.staleAlbumCount == 1)
        #expect(try await index.photoIDs(inAlbum: "a") == ["1"])
        #expect(try await index.photoIDs(inAlbum: "b") == ["2", "3"])

        account.change { $0.albums["a"]?.failure = nil }
        #expect(try await account.sync(index).stats.staleAlbumCount == 0)
        #expect(try await index.photoIDs(inAlbum: "a") == ["1", "3"])
    }

    @Test("An album that can't be read during a rebuild is retried even if nothing about it changed")
    func failingUnchangedAlbum() async throws {
        let account = PagedAccount(["1"], albums: ["a": .init(photoIDs: ["1"])])
        let index = try await synced(account)
        account.change { $0.albums["a"]?.failure = 0 }
        #expect(try await account.sync(index, full: true).stats.staleAlbumCount == 1)

        account.change { $0.albums["a"]?.failure = nil }
        let (stats, requests) = try await account.sync(index)
        #expect(requests.contains("photosets.getPhotos:a"))
        #expect(stats.staleAlbumCount == 0)
    }

    @Test("An album deleted while the sync runs is skipped")
    func albumGone() async throws {
        let account = PagedAccount(["1"], albums: ["a": .init(photoIDs: ["1"], failure: 1), "b": .init(photoIDs: ["1"])])
        let index = LibraryIndex(inMemory: true)
        let stats = try await account.sync(index).stats
        #expect(stats.staleAlbumCount == 0)
        #expect(try await index.allAlbumMemberships() == ["b": ["1"]])
    }

    @Test("A reply without the whole album list removes no albums", arguments: [
        #"{"stat":"ok"}"#,
        #"{"stat":"ok","photosets":{"page":1,"pages":1,"total":1,"photoset":[]}}"#,
        #"{"stat":"ok","photosets":{"page":1,"pages":2,"photoset":[]}}"#,
    ])
    func brokenAlbumList(reply: String) async throws {
        let account = PagedAccount(["1"], albums: ["a": .init(photoIDs: ["1"])])
        let index = try await synced(account)
        account.change { $0.albumListReply = reply }
        for full in [false, true] {
            await #expect(throws: FlickrError.self) { try await account.sync(index, full: full) }
        }
        #expect(try await index.loadAlbums().map(\.id) == ["a"])
        #expect(try await index.photoIDs(inAlbum: "a") == ["1"])
    }

    @Test("Album data requested before a change in the app does not overwrite it")
    func staleAlbumReplies() async throws {
        let index = LibraryIndex(inMemory: true)
        let old = [Album(id: "a", title: "A")]
        try await index.replaceAlbums(old)

        let listRevision = await index.albumListRevision
        try await index.replaceAlbums(old + [Album(id: "new", title: "New")])
        #expect(try await index.replaceAlbums(old, ifRevisionIs: listRevision) == nil)
        #expect(try await index.loadAlbums().map(\.id) == ["a", "new"])

        let revision = await index.membershipRevision(of: "a")
        try await index.addPhoto("1", toAlbum: "a")
        #expect(try await index.replaceAlbumMembership(of: old[0], photoIDs: [], ifRevisionIs: revision) == nil)
        #expect(try await index.photoIDs(inAlbum: "a") == ["1"])

        // An album deleted in the app meanwhile is not an error.
        let current = await index.membershipRevision(of: "gone")
        #expect(try await index.replaceAlbumMembership(of: Album(id: "gone", title: ""), photoIDs: ["1"], ifRevisionIs: current) == false)
    }

    @Test("Part of an album is never returned as the whole")
    func blankAlbumPage() async throws {
        let account = PagedAccount(["1", "2", "3"], albums: ["a": .init(photoIDs: ["1", "2", "3"])])
        account.change { $0.blank = ["photosets.getPhotos:2"] }
        await #expect(throws: FlickrError.self) { try await account.client.albumPhotoIDs(inAlbum: "a") }
    }
}
