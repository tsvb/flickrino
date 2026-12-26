import FlickrKit
import Foundation
import Testing
@testable import Flickrino

@MainActor
@Suite("AppModel library sync")
struct LibrarySyncTests {
    private func library(_ ids: ClosedRange<Int>) -> [String: FakeFlickr.Remote] {
        Dictionary(uniqueKeysWithValues: ids.map { (String($0), .init(title: "Photo \($0)", tags: ["Tag \($0)"])) })
    }

    private func shownIDs(_ model: AppModel) -> Set<String> { Set(model.photos.map(\.id)) }

    @Test("The first launch indexes every page, fills the grid, and says so")
    func firstLaunch() async throws {
        let server = FakeFlickr(library(1...5), albums: [.init(id: "a1", title: "Trip", photoIDs: ["2", "4"])])
        server.state.withLock { $0.pageSize = 2 }
        let model = makeModel(server)

        await model.refreshAll()
        try await finishSync(model)

        #expect(shownIDs(model) == ["1", "2", "3", "4", "5"])
        #expect(model.totalPhotos == 5)
        #expect(model.albums.map(\.title) == ["Trip"])
        #expect(model.isLocalIndexComplete)
        #expect(model.banner?.message == "Indexed 5 photos and 1 album.")
        #expect(try await model.libraryIndex.allAlbumMemberships() == ["a1": ["2", "4"]])
    }

    @Test("A later launch shows the saved library and only asks Flickr what changed")
    func laterLaunch() async throws {
        let server = FakeFlickr(library(1...3))
        let first = try await makeSyncedModel(server)
        let second = makeModel(server, index: first.libraryIndex)

        await second.refreshAll()
        #expect(shownIDs(second) == ["1", "2", "3"])
        try await finishSync(second)

        #expect(server.requestCount("flickr.photos.recentlyUpdated") == 1)
        #expect(second.banner == nil)
    }

    @Test("A background sync brings in changes without losing the place or keeping deleted photos selected")
    func backgroundSync() async throws {
        let server = FakeFlickr(library(1...4))
        let model = try await makeSyncedModel(server)
        model.selection = ["2", "3"]
        server.state.withLock {
            $0.photos["3"] = nil
            $0.photos["9"] = .init(title: "New")
            $0.photos["1"]?.title = "Renamed"
            $0.photos["4"] = nil
            $0.recent = ["9", "1"]
        }

        model.startIndexSync()
        try await finishSync(model)

        #expect(shownIDs(model) == ["1", "2", "9"])
        #expect(model.photos.first { $0.id == "1" }?.title == "Renamed")
        #expect(model.selection == ["2"])
        #expect(model.totalPhotos == 3)
    }

    @Test("A failed sync reports the problem, keeps the library, and the next one catches up")
    func failedSync() async throws {
        let server = FakeFlickr(library(1...3))
        let model = try await makeSyncedModel(server)
        server.state.withLock {
            $0.photos["9"] = .init(title: "New")
            $0.recent = ["9"]
            $0.failing = ["flickr.photos.recentlyUpdated"]
        }

        model.startIndexSync()
        try await finishSync(model)
        #expect(model.banner?.kind == .failure)
        #expect(shownIDs(model) == ["1", "2", "3"])

        server.state.withLock { $0.failing = [] }
        model.startIndexSync()
        try await finishSync(model)
        #expect(shownIDs(model) == ["1", "2", "3", "9"])
    }

    @Test("A first sync that breaks off is not treated as the whole library, and the next launch finishes it")
    func interruptedFirstSync() async throws {
        let server = FakeFlickr(library(1...6))
        server.state.withLock { $0.pageSize = 2; $0.failing = ["flickr.people.getPhotos:3"] }
        let model = makeModel(server)

        await model.refreshAll()
        try await finishSync(model)
        #expect(model.banner?.kind == .failure)
        #expect(model.isLocalIndexReady && !model.isLocalIndexComplete)

        server.state.withLock { $0.failing = [] }
        let relaunched = makeModel(server, index: model.libraryIndex)
        await relaunched.refreshAll()
        try await finishSync(relaunched)
        #expect(relaunched.isLocalIndexComplete)
        #expect(relaunched.indexStats.photoCount == 6)
        #expect(relaunched.photos.count == 6)
    }

    @Test("An album that can't be read is mentioned, and the rest of the library still updates")
    func unreadableAlbum() async throws {
        let server = FakeFlickr(library(1...3), albums: [.init(id: "a1", title: "Trip", photoIDs: ["1"])])
        let model = try await makeSyncedModel(server)
        server.state.withLock {
            $0.photos["9"] = .init(title: "New")
            $0.recent = ["9"]
            $0.albums[0].photoIDs = ["1", "9"]
            $0.failing = ["flickr.photosets.getPhotos:a1"]
        }

        model.startIndexSync()
        try await finishSync(model)
        #expect(shownIDs(model) == ["1", "2", "3", "9"])
        #expect(model.banner?.kind == .failure)
        #expect(model.banner?.message.contains("1 album couldn't be read") == true)
    }

    @Test("A sync that knows of photos it could not fetch stops the library from counting as complete")
    func knownGap() async throws {
        let server = FakeFlickr(library(1...3))
        let model = try await makeSyncedModel(server)
        server.state.withLock {
            $0.photos["4"] = .init(title: "Never listed as recent")
            $0.pageSize = 2
            $0.failing = ["flickr.people.getPhotos:2"]
        }

        model.startIndexSync()
        try await finishSync(model)
        #expect(model.banner?.kind == .failure)
        #expect(model.isLocalIndexReady && !model.isLocalIndexComplete)
    }

    @Test("A damaged index is rebuilt from Flickr, and the user is told")
    func damagedIndex() async throws {
        try await withTemporaryFolder { folder in
            let url = folder.appendingPathComponent("library.sqlite")
            try Data(repeating: 0x5A, count: 8_192).write(to: url)
            let model = makeModel(FakeFlickr(library(1...3)), index: LibraryIndex(fileURL: url))

            await model.refreshAll()
            try await finishSync(model)
            #expect(shownIDs(model) == ["1", "2", "3"])
            #expect(model.banner?.message.contains("was damaged") == true)
        }
    }

    @Test("Damage found outside a sync refills the index by itself")
    func damagedWhileInUse() async throws {
        try await withTemporaryFolder { folder in
            let url = folder.appendingPathComponent("library.sqlite")
            let model = makeModel(FakeFlickr(library(1...3)), index: LibraryIndex(fileURL: url))
            await model.refreshAll()
            try await finishSync(model)

            try damageIndex(at: url)
            _ = try? await model.libraryIndex.stats()
            try await eventually("the library is read again") {
                model.banner?.message.contains("was damaged") == true && model.isLocalIndexComplete
            }
            #expect(shownIDs(model) == ["1", "2", "3"])
        }
    }

    @Test("Until albums have been read, photos outside albums are asked for, not guessed")
    func unfiledBeforeAlbumsAreRead() async throws {
        let server = FakeFlickr(library(1...3), albums: [.init(id: "a1", title: "Trip", photoIDs: ["1", "2"])])
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos((1...3).map { Photo(id: String($0)) })
        try await index.setMetaValue(FakeFlickr.userID, for: "user_id")
        let model = makeModel(server, index: index)
        await model.refreshIndexStats()
        #expect(model.isLocalIndexReady)

        model.source = .notInAlbum
        await model.loadPhotos(reset: true)
        #expect(shownIDs(model) == ["3"])
        #expect(await model.photosInScope(.notInAlbum).map(\.id) == ["3"])
        #expect(await model.suggestedUnfiledShoots().flatMap(\.photos).allSatisfy { $0.id == "3" })
    }

    @Test("When nothing could be indexed, the grid still loads straight from Flickr")
    func fallsBackToLiveLoading() async throws {
        let server = FakeFlickr(library(1...3))
        server.state.withLock { $0.failing = ["flickr.photosets.getList"] }
        let model = makeModel(server)

        await model.refreshAll()
        try await finishSync(model)

        #expect(!model.isLocalIndexReady)
        #expect(shownIDs(model) == ["1", "2", "3"])
        #expect(model.banner?.kind == .failure)
    }

    @Test("Another account's saved library is wiped, not shown")
    func accountChange() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([Photo(id: "777", title: "Someone else's")])
        try await index.setMetaValue("other@N00", for: "user_id")
        try await index.setMetaValue("1", for: "last_full_sync")
        let server = FakeFlickr(library(1...2))
        let model = makeModel(server, index: index)

        await model.refreshAll()
        #expect(model.photos.isEmpty)
        try await finishSync(model)

        #expect(shownIDs(model) == ["1", "2"])
        #expect(try await index.photo(id: "777") == nil)
    }

    @Test("Refreshing during a rebuild does not turn the rebuild into a quick check")
    func refreshDuringRebuild() async throws {
        let server = FakeFlickr(library(1...3))
        let model = try await makeSyncedModel(server)
        // Edited in a way `recentlyUpdated` does not mention, so only a rebuild finds it.
        server.state.withLock { $0.photos["2"]?.title = "Corrected"; $0.held = ["flickr.people.getPhotos"] }

        model.rebuildIndex()
        try await eventually("the rebuild is listing photos") { server.requestCount("flickr.people.getPhotos") == 1 }
        server.state.withLock { $0.held = [] }
        model.startIndexSync()
        try await finishSync(model)

        #expect(model.photos.first { $0.id == "2" }?.title == "Corrected")
        #expect(model.banner?.message.hasPrefix("Indexed 3 photos") == true)

        // The next ordinary refresh is quick again.
        server.state.withLock { $0.requests = [] }
        model.startIndexSync()
        try await finishSync(model)
        #expect(server.requestCount("flickr.photos.recentlyUpdated") == 1)
    }
}
