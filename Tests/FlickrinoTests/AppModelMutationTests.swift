import FlickrKit
import Foundation
import Testing
@testable import Flickrino

@MainActor
@Suite("AppModel tag, metadata, and delete operations")
struct AppModelMutationTests {
    private func makeModel(
        _ server: FakeFlickr,
        local: [Photo],
        permission: FlickrPermission = .delete
    ) async throws -> AppModel {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(local)
        try await index.setMetaValue("1", for: "last_full_sync")
        let model = FlickrinoTests.makeModel(server, index: index, permission: permission)
        model.photos = local
        await model.refreshIndexStats()
        return model
    }

    // MARK: Metadata

    @Test("Saving only a title keeps a description that was edited on flickr.com")
    func titleEditKeepsWebDescription() async throws {
        let server = FakeFlickr(["1": .init(title: "Old", description: "Edited on the web")])
        let model = try await makeModel(server, local: [Photo(id: "1", title: "Old", description: "Stale")])

        await model.saveMetadataAndTags(photoID: "1", title: "New", description: nil, tags: nil)

        #expect(server["1"]?.title == "New")
        #expect(server["1"]?.description == "Edited on the web")
        #expect(model.photos.first?.title == "New")
        #expect(try await model.libraryIndex.photo(id: "1")?.description == "Edited on the web")
    }

    @Test("A bulk description edit keeps titles that were edited on flickr.com")
    func descriptionEditKeepsWebTitle() async throws {
        let server = FakeFlickr(["1": .init(title: "Web title", description: "")])
        let model = try await makeModel(server, local: [Photo(id: "1", title: "Stale title")])

        await model.bulkEditDescription(mode: .replace, text: "Hello", for: model.photos)

        #expect(server["1"]?.title == "Web title")
        #expect(server["1"]?.description == "Hello")
    }

    // MARK: Tags

    @Test("Saving tags changes only the edited ones and keeps multi-word and web-added tags")
    func tagSaveIsADelta() async throws {
        let server = FakeFlickr(["1": .init(tags: ["New York", "Sunset", "Added On Web"])])
        let model = try await makeModel(server, local: [Photo(id: "1", tags: ["newyork", "sunset"])])

        await model.saveMetadataAndTags(photoID: "1", title: nil, description: nil, tags: ["newyork", "golden hour"])

        #expect(Set(server["1"]?.tags ?? []) == ["New York", "Added On Web", "golden hour"])
        #expect(model.photos.first?.tags == ["newyork", "golden hour"])
    }

    @Test("Renaming a tag library-wide leaves other tags alone")
    func globalRename() async throws {
        let server = FakeFlickr([
            "1": .init(tags: ["Beech", "New York"]),
            "2": .init(tags: ["forest"]),
        ])
        let model = try await makeModel(server, local: [
            Photo(id: "1", tags: ["beech", "newyork"]),
            Photo(id: "2", tags: ["forest"]),
        ])

        await model.globalMergeTags(sources: ["beech"], into: "beach")

        #expect(Set(server["1"]?.tags ?? []) == ["beach", "New York"])
        #expect(server["2"]?.tags == ["forest"])
    }

    @Test("Library-wide tag changes wait until every photo is indexed")
    func globalTagEditNeedsCompleteIndex() async throws {
        let server = FakeFlickr(["1": .init(tags: ["old"])])
        let model = try await makeModel(server, local: [Photo(id: "1", tags: ["old"])])
        // Enough to show the library from, and lost its completeness without the app hearing of it.
        try await model.libraryIndex.setMetaValue(FakeFlickr.userID, for: "user_id")
        try await model.libraryIndex.setMetaValue(nil, for: "last_full_sync")

        await model.globalDeleteTags(["old"])
        #expect(model.isLocalIndexReady && !model.isLocalIndexComplete)
        await model.globalMergeTags(sources: ["old"], into: "new")

        #expect(server["1"]?.tags == ["old"])
        #expect(server.requests.isEmpty)
    }

    // MARK: Deleting

    @Test("Deleting removes only the photos Flickr actually deleted")
    func deleteKeepsFailures() async throws {
        let server = FakeFlickr(["1": .init(), "2": .init(), "3": .init()], undeletable: ["2"])
        let model = try await makeModel(server, local: ["1", "2", "3"].map { Photo(id: $0) })

        await model.delete(photos: Array(model.photos.prefix(2)))

        #expect(server["1"] == nil && server["2"] != nil && server["3"] != nil)
        #expect(Set(model.photos.map(\.id)) == ["2", "3"])
        #expect(try await model.libraryIndex.photo(id: "1") == nil)
        #expect(try await model.libraryIndex.photo(id: "2") != nil)
    }

    @Test("Nothing is deleted without delete permission")
    func deleteNeedsPermission() async throws {
        let server = FakeFlickr(["1": .init()])
        let model = try await makeModel(server, local: [Photo(id: "1")], permission: .write)
        await model.delete(photos: model.photos)
        #expect(server["1"] != nil)
        #expect(server.requests.isEmpty)
    }

    private func resolve(_ model: AppModel, keep: String, others: [String], mergeTags: Bool = true) async {
        let byID = Dictionary(uniqueKeysWithValues: model.photos.map { ($0.id, $0) })
        await model.resolveDuplicateGroup(
            DuplicateGroup(id: "g", kind: .exactMetadata, photos: model.photos, recommendedKeeperID: keep, reason: ""),
            keeper: byID[keep]!,
            others: others.map { byID[$0]! },
            mergeTags: mergeTags,
            mergeAlbums: false,
            deleteOthers: true
        )
    }

    @Test("Merging duplicates moves tags to the kept photo, then deletes the copies")
    func duplicateMerge() async throws {
        let server = FakeFlickr(["1": .init(tags: ["New York"]), "2": .init(tags: ["Golden Hour"])])
        let model = try await makeModel(server, local: [Photo(id: "1", tags: ["newyork"]), Photo(id: "2", tags: ["goldenhour"])])

        await resolve(model, keep: "1", others: ["2"])

        #expect(server["1"]?.tags == ["New York", "Golden Hour"])
        #expect(server["2"] == nil)
        #expect(model.photos.map(\.id) == ["1"])
    }

    @Test("Duplicates are kept when the photo to keep is already gone from Flickr")
    func duplicateMergeChecksKeeper() async throws {
        let server = FakeFlickr(["2": .init()])
        let model = try await makeModel(server, local: [Photo(id: "1"), Photo(id: "2")])

        await resolve(model, keep: "1", others: ["2"], mergeTags: false)

        #expect(server["2"] != nil)
        #expect(model.photos.count == 2)
    }
}
