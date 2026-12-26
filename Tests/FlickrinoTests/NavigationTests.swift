import FlickrKit
import Foundation
import Testing
@testable import Flickrino

/// Moving between workspaces and the grid.
@MainActor
@Suite("Navigation", .serialized)
struct NavigationTests {
    /// Photos 1 and 2 are in the album "Japan"; 2 and 3 have no tags.
    private func makeLibrary() async throws -> AppModel {
        let model = try await makeSyncedModel(FakeFlickr(
            ["1": .init(tags: ["temple"]), "2": .init(), "3": .init()],
            albums: [.init(id: "9", title: "The \"Big\" Japan Trip", photoIDs: ["1", "2"])]
        ))
        await model.loadAlbums()
        return model
    }

    private func expectGrid(_ ids: Set<String>, in model: AppModel, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("the grid shows \(ids.sorted())", sourceLocation: sourceLocation) {
            Set(model.photos.map(\.id)) == ids
        }
    }

    @Test("Clicking a number in Analytics shows exactly the photos it counted")
    func analyticsLinks() async throws {
        let model = try await makeLibrary()
        model.select(source: .album("9"))
        model.filter.media = .videos
        for (scope, untagged) in [(PhotoSource.photostream, Set(["2", "3"])), (.album("9"), ["2"])] {
            model.select(source: .analytics)
            #expect(Set(await model.photosInScope(scope, extraToken: "is:untagged").map(\.id)) == untagged)
            model.focusSearchToken("is:untagged", in: scope)
            #expect(model.source == scope)
            try await expectGrid(untagged, in: model)
        }
        model.select(source: .analytics)
        model.openTagInGrid("temple", in: .album("9"))
        #expect(model.source == .album("9"))
        try await expectGrid(["1"], in: model)
    }

    @Test("Searching from a workspace shows the results")
    func searchFromWorkspace() async throws {
        let model = try await makeLibrary()
        model.select(source: .analytics)
        model.searchText = ""
        model.runSearch()
        #expect(model.source == .analytics)
        model.searchText = "is:untagged"
        model.runSearch()
        #expect(model.source == .photostream)
        try await expectGrid(["2", "3"], in: model)
    }

    @Test("Nothing keeps pointing at an album or Smart View after it is deleted", arguments: [true, false])
    func deletedSources(fromWorkspace: Bool) async throws {
        defer { UserDefaults.standard.removeObject(forKey: SavedSmartView.defaultsKey(forUserID: FakeFlickr.userID)) }
        let model = try await makeLibrary()
        let album = try #require(model.albums.first)
        let expected: PhotoSource = fromWorkspace ? .aiQueue : .photostream

        var untagged = PhotoFilter()
        untagged.text = "is:untagged"
        let view = model.saveSmartView(name: "Untagged", icon: "tag", filter: untagged)
        #expect(model.lastLibrarySource == .customSmart(view.id))
        if fromWorkspace { model.select(source: .aiQueue) }
        model.deleteSavedSmartView(id: view.id)
        #expect(model.source == expected && model.lastLibrarySource == .photostream)

        model.select(source: .album(album.id))
        if fromWorkspace { model.select(source: .aiQueue) }
        await model.deleteAlbum(album)
        #expect(model.albums.isEmpty)
        #expect(model.source == expected && model.lastLibrarySource == .photostream)
    }

    @Test("A search saved inside an album or \"Not in an album\" keeps to those photos")
    func savedSearchKeepsItsScope() async throws {
        defer { UserDefaults.standard.removeObject(forKey: SavedSmartView.defaultsKey(forUserID: FakeFlickr.userID)) }
        let model = try await makeLibrary()
        for (source, ids) in [(PhotoSource.album("9"), Set(["2"])), (.notInAlbum, ["3"]), (.photostream, ["2", "3"])] {
            model.select(source: source)
            model.filter.text = "is:untagged"
            let view = model.saveSmartView(name: "Untagged", icon: "tag", filter: model.filterForSmartView)
            #expect(model.source == .customSmart(view.id))
            try await expectGrid(ids, in: model)
        }
    }
}
