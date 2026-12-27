import FlickrKit
import Foundation
import Testing
@testable import Flickrino

@MainActor
@Suite("Bulk edits, drafts, and albums")
struct BulkEditTests {
    /// A synced model whose photos then change on flickr.com without the app knowing.
    private func makeModel(
        _ photos: [String: FakeFlickr.Remote],
        albums: [FakeFlickr.RemoteAlbum] = [],
        undeletable: Set<String> = [],
        bulkPacer: CallPacer? = nil,
        thenOnFlickr change: (inout FakeFlickr.State) -> Void = { _ in }
    ) async throws -> (AppModel, FakeFlickr) {
        let server = FakeFlickr(photos, albums: albums, undeletable: undeletable)
        let model = try await makeSyncedModel(server, bulkPacer: bulkPacer)
        await model.loadPhotos(reset: true)
        server.state.withLock { change(&$0) }
        return (model, server)
    }

    private func date(_ text: String) throws -> Date {
        try Date(text + "Z", strategy: .iso8601)
    }

    // MARK: Visibility

    @Test("Making photos private also reaches one that was made public on flickr.com")
    func privateMeansPrivate() async throws {
        let (model, server) = try await makeModel(["1": .init(isPublic: false), "2": .init()]) {
            $0.photos["1"]?.isPublic = true
        }

        await model.bulkSetVisibility(.privateOnly, for: model.photos)

        #expect(server["1"]?.isPublic == false && server["2"]?.isPublic == false)
        #expect(model.photos.allSatisfy { !$0.isPublic })
    }

    @Test("Widening is recognized for every pair of visibility levels")
    func widening() {
        #expect(PhotoVisibility.publicAll.reachesMorePeople(than: .friendsAndFamily))
        #expect(PhotoVisibility.friends.reachesMorePeople(than: .family))
        #expect(PhotoVisibility.friendsAndFamily.reachesMorePeople(than: .friends))
        #expect(!PhotoVisibility.friends.reachesMorePeople(than: .friendsAndFamily))
        #expect(!PhotoVisibility.friendsAndFamily.reachesMorePeople(than: .publicAll))
        for level in PhotoVisibility.allCases {
            #expect(!level.reachesMorePeople(than: level))
            #expect(!PhotoVisibility.privateOnly.reachesMorePeople(than: level))
        }
    }

    // MARK: Partial Results

    @Test("A photo saved while a bulk edit runs keeps the newer values on screen")
    func laterSaveWins() async throws {
        let (model, _) = try await makeModel(["1": .init(), "2": .init()])
        let gate = AsyncStream<Void>.makeStream()
        let work = Task {
            await model.runBulkEdit(
                ["1", "2"], id: { $0 }, label: "Editing…",
                edit: { id, _ -> [String]? in
                    if id == "2" { for await _ in gate.stream {} }
                    return ["bulk"]
                },
                apply: { model.applyInMemoryBatch($0) { $0.tags = $1 } },
                summary: { _ in "Edited" }
            )
        }
        func tags(_ id: String) -> [String]? { model.photos.first { $0.id == id }?.tags }
        try await eventually("the first photo is done") {
            model.heldUpdates.values.contains { $0.holds("1") } || tags("1") == ["bulk"]
        }
        model.applyInMemoryBatch(["1": ["newer"]]) { $0.tags = $1 }
        gate.continuation.finish()
        _ = await work.value
        #expect(tags("1") == ["newer"] && tags("2") == ["bulk"])
        #expect(model.heldUpdates.isEmpty)
    }

    @Test("A photo that is still being changed can't be changed a second time")
    func overlappingEdits() async throws {
        let (model, server) = try await makeModel(["1": .init(), "2": .init()])
        model.photosBeingEdited = ["1"]
        await model.bulkSetVisibility(.privateOnly, for: model.photos)
        #expect(server["1"]?.isPublic == true && server["2"]?.isPublic == true)

        model.photosBeingEdited = []
        await model.bulkSetVisibility(.privateOnly, for: model.photos)
        #expect(server["1"]?.isPublic == false && server["2"]?.isPublic == false)
    }

    @Test("A date shift that fails for one photo leaves only that one selected, so repeating it is safe")
    func dateShiftCanBeRepeated() async throws {
        let (model, server) = try await makeModel(["1": .init(), "2": .init(), "3": .init()]) {
            $0.photos["3"]?.dateTaken = "2024-06-01 08:00:00"
            $0.photos["3"]?.dateGranularity = 4
            $0.failing = ["flickr.photos.setDates:2"]
        }
        model.selection = ["1", "2", "3"]
        let hour = BulkMetadata.DateShift(direction: .forward, days: 0, hours: 1, minutes: 0, seconds: 0)

        await model.bulkShiftCaptureDate(hour, for: model.selectedPhotos)
        #expect(model.selection == ["2"])
        #expect(model.banner?.kind == .failure)

        server.state.withLock { $0.failing = [] }
        await model.bulkShiftCaptureDate(hour, for: model.selectedPhotos)

        #expect(server["1"]?.dateTaken == "2024-05-01 11:00:00")
        #expect(server["2"]?.dateTaken == "2024-05-01 11:00:00")
        // Shifted from the date on Flickr, not from the older local copy.
        #expect(server["3"]?.dateTaken == "2024-06-01 09:00:00")
        #expect(server["3"]?.dateGranularity == 4)
        #expect(model.photos.first { $0.id == "3" }?.dateTaken == (try date("2024-06-01T09:00:00")))
    }

    @Test("A date shift or appended text that reached Flickr isn't repeated when the reply was lost")
    func lostReplies() async throws {
        let (model, server) = try await makeModel(["1": .init(description: "Old"), "2": .init(description: "Old")]) {
            $0.dropped = ["flickr.photos.setDates:2", "flickr.photos.setMeta:2"]
        }
        let hour = BulkMetadata.DateShift(hours: 1)

        #expect(await model.bulkShiftCaptureDate(hour, for: model.photos))
        #expect(await model.bulkEditDescription(mode: .append, text: "New", for: model.photos))

        for id in ["1", "2"] {
            #expect(server[id]?.dateTaken == "2024-05-01 11:00:00")
            #expect(server[id]?.description == "Old\nNew")
        }
        #expect(model.photos.allSatisfy { $0.description == "Old\nNew" })
        #expect(model.banner?.kind == .success)
    }

    @Test("An edit whose fate is unknown is recognized the next time, if it did arrive")
    func unconfirmedEdits() async throws {
        let edits = UnconfirmedEdits()
        let offline = URLError(.networkConnectionLost)
        await #expect(throws: URLError.self) {
            try await edits.send("a", target: "new", request: { throw offline }, readBack: { throw offline })
        }
        #expect(!edits.arrived("a", live: "old"))
        #expect(edits.arrived("a", live: "new"))
        #expect(!edits.arrived("a", live: "new"))

        // Flickr's refusal settles it.
        await #expect(throws: FlickrError.self) {
            try await edits.send(
                "b", target: "new", request: { throw FlickrError.api(code: 1, message: "Photo not found") },
                readBack: { "new" }
            )
        }
        #expect(!edits.arrived("b", live: "new"))
    }

    @Test("The batch editor stays until a partly failed edit is done, or something else is selected")
    func batchEditorStays() async throws {
        let (model, server) = try await makeModel(["1": .init(), "2": .init()]) {
            $0.failing = ["flickr.photos.setMeta:2"]
        }
        model.selection = ["1", "2"]

        #expect(await model.bulkEditDescription(mode: .append, text: "New", for: model.selectedPhotos) == false)
        #expect(model.leftoverSelection == ["2"] && model.selection == ["2"])
        #expect(await model.bulkEditDescription(mode: .append, text: "New", for: model.selectedPhotos) == false)
        #expect(model.leftoverSelection == ["2"])

        server.state.withLock { $0.failing = [] }
        #expect(await model.bulkEditDescription(mode: .append, text: "New", for: model.selectedPhotos))
        #expect(model.leftoverSelection.isEmpty)

        model.leftoverSelection = ["2"]
        model.selection = ["1"]
        #expect(model.leftoverSelection.isEmpty)
    }

    @Test("Stopping a delete keeps every photo that wasn't reached")
    func stopDeleting() async throws {
        let ids = (1...6).map(String.init)
        let (model, server) = try await makeModel(Dictionary(uniqueKeysWithValues: ids.map { ($0, .init()) }))
        model.selection = Set(ids)
        server.state.withLock {
            $0.onRequest = { key in
                guard key == "flickr.photos.delete:3" else { return }
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        #expect(model.activity.canStop)
                        model.activity.stopRuns()
                        #expect(model.activity.isStopping)
                    }
                }
            }
        }

        await model.delete(photos: ids.compactMap { id in model.photos.first { $0.id == id } })

        // The one in progress finishes; nothing after it starts.
        #expect(server.requestCount("flickr.photos.delete") == 3)
        #expect(["1", "2", "3"].allSatisfy { server[$0] == nil })
        #expect(["4", "5", "6"].allSatisfy { server[$0] != nil })
        #expect(Set(model.photos.map(\.id)) == ["4", "5", "6"])
        #expect(model.selection == ["4", "5", "6"])
        #expect(!model.activity.canStop)
    }

    @Test("A large edit with the shared key waits after the burst, says so, and can be stopped while it waits")
    func pacedEdit() async throws {
        let ids = (1...5).map(String.init)
        let (model, server) = try await makeModel(
            Dictionary(uniqueKeysWithValues: ids.map { ($0, .init()) }),
            bulkPacer: CallPacer(interval: .seconds(1_800), burst: 2)
        )
        model.selection = Set(ids)
        let work = Task { await model.bulkSetVisibility(.privateOnly, for: model.photos) }
        try await eventually("the burst is done") { server.requestCount("flickr.photos.setPerms") == 2 }
        #expect(model.activity.busyMessage?.contains("1 hour, 30 minutes") == true)

        model.activity.stopRuns()
        await work.value
        let reached = Set(ids.filter { server[$0]?.isPublic == false })
        #expect(server.requestCount("flickr.photos.setPerms") == 2 && reached.count == 2)
        #expect(model.selection == Set(ids).subtracting(reached))
        #expect(!model.activity.canStop)
    }

    @Test("The time shown counts every call, and what earlier edits used up")
    func pacedLabel() async throws {
        let pacer = CallPacer(interval: .seconds(1_800), burst: 4)
        let (model, server) = try await makeModel(["1": .init(), "2": .init(), "3": .init()], bulkPacer: pacer)
        // Two calls each: six, of which four go ahead at once.
        let work = Task { await model.bulkEditDescription(mode: .replace, text: "New", for: model.photos) }
        try await eventually("the edit starts") { server.requestCount("flickr.photos.getInfo") > 0 }
        #expect(model.activity.busyMessage?.contains("1 hour") == true)
        model.activity.stopRuns()
        _ = await work.value

        // A smaller edit than the burst waits too, now that it is used up.
        try await model.client?.inTurn(waits: false) { client in
            for _ in 1...4 { _ = try await client.photo(for: "1") }
        }
        let label = await AppModel.label("Editing…", forCalls: 1, client: model.client)
        #expect(label.contains("Takes about"))
    }

    @Test("Editing one photo goes ahead even when the shared key's burst is used up")
    func singleEditDoesNotWait() async throws {
        let pacer = CallPacer(interval: .seconds(1_800), burst: 1)
        let (model, server) = try await makeModel(["1": .init(), "2": .init()], bulkPacer: pacer)
        for id in ["1", "2"] { await model.setVisibility(photoID: id, visibility: .privateOnly) }
        #expect(server["1"]?.isPublic == false && server["2"]?.isPublic == false)
    }

    @Test("A photo that is already gone from Flickr counts as deleted")
    func deleteAlreadyGone() async throws {
        let (model, _) = try await makeModel(["1": .init(), "2": .init()]) { $0.photos["1"] = nil }
        await model.delete(photos: model.photos)
        #expect(model.photos.isEmpty)
        #expect(model.banner?.kind == .success)
        #expect(try await model.libraryIndex.photo(id: "1") == nil)
    }

    @Test("When the connection is refused for everyone, a bulk edit stops instead of trying each photo")
    func stopsOnSharedFailure() {
        #expect(AppModel.affectsEveryPhoto(FlickrError.api(code: 98, message: "Invalid auth token")))
        #expect(AppModel.affectsEveryPhoto(URLError(.notConnectedToInternet)))
        #expect(!AppModel.affectsEveryPhoto(FlickrError.api(code: 1, message: "Photo not found")))
        #expect(!AppModel.affectsEveryPhoto(URLError(.timedOut)))
    }

    @Test("Reports say what was done, what wasn't, and why")
    func reports() {
        var tally = BulkEditTally()
        tally.changed = ["1", "2"]
        #expect(AppModel.report(for: tally, summary: "Set 2 photos to Private") == "Set 2 photos to Private.")
        tally.failed = ["3"]
        tally.reason = "Service unavailable"
        #expect(
            AppModel.report(for: tally, summary: "Set 2 photos to Private", leftSelected: true)
                == "Set 2 photos to Private. 1 photo wasn\u{2019}t changed and is still selected. Service unavailable"
        )
        var stopped = BulkEditTally()
        stopped.untried = ["1", "2"]
        #expect(AppModel.report(for: stopped, summary: "", remainder: "deleted") == "Stopped. Nothing was deleted.")
    }

    // MARK: Tags & Drafts

    @Test("Saving typed tags keeps one that was added to the photo after editing began")
    func tagsAddedWhileEditing() async throws {
        let (model, server) = try await makeModel(["1": .init(tags: ["Sunset", "beach"])])
        let started = try #require(model.photos.first).tags
        await model.bulkEditTags(adding: ["trip"], removing: [], for: model.photos)

        await model.saveMetadataAndTags(
            photoID: "1", title: nil, description: nil, tags: ["sunset", "dusk"], originalTags: started
        )

        #expect(Set(server["1"]?.tags ?? []) == ["Sunset", "trip", "dusk"])
        #expect(Set(model.photos.first?.tags ?? []) == ["sunset", "dusk", "trip"])
    }

    @Test("Correcting a tag's spelling reaches Flickr", arguments: [false, true])
    func respellTag(inBatch: Bool) async throws {
        let (model, server) = try await makeModel(["1": .init(tags: ["newyork", "beach"])])
        if inBatch {
            await model.bulkEditTags(adding: ["New York"], removing: ["newyork"], for: model.photos)
        } else {
            await model.saveMetadataAndTags(
                photoID: "1", title: nil, description: nil, tags: ["New York", "beach"], originalTags: ["newyork", "beach"]
            )
        }
        #expect(Set(server["1"]?.tags ?? []) == ["New York", "beach"])
        #expect(Set(model.photos.first?.tags ?? []) == ["New York", "beach"])
    }

    @Test("Tags typed during a save are compared with what that save sent")
    func draftFollowsSave() async throws {
        let (model, server) = try await makeModel(["1": .init(tags: ["a"])])
        let first = UnsavedPhotoDraft(photoID: "1", displayTitle: "", tags: ["a", "b"], originalTags: ["a"])
        model.photoDrafts["1"] = UnsavedPhotoDraft(photoID: "1", displayTitle: "", tags: ["a"], originalTags: ["a"])

        #expect(await model.save(first))
        #expect(server["1"]?.tags == ["a", "b"])
        let second = try #require(model.photoDrafts["1"])
        #expect(await model.save(second))
        #expect(server["1"]?.tags == ["a"])
    }

    @Test("A draft survives a failed save, and is forgotten once it's on Flickr")
    func draftsSurviveFailures() async throws {
        let (model, server) = try await makeModel(["1": .init(title: "Old")]) {
            $0.failing = ["flickr.photos.setMeta"]
        }
        let draft = UnsavedPhotoDraft(photoID: "1", displayTitle: "Old", title: "New")
        model.photoDrafts["1"] = draft
        #expect(model.unfinishedWork != nil)

        #expect(await model.save(draft) == false)
        #expect(model.photoDrafts["1"] == draft)

        server.state.withLock { $0.failing = [] }
        #expect(await model.save(draft))
        #expect(model.photoDrafts.isEmpty)
        #expect(model.unfinishedWork == nil)
        #expect(server["1"]?.title == "New")
    }

    @Test("Deleting a photo discards its draft")
    func deleteDropsDraft() async throws {
        let (model, _) = try await makeModel(["1": .init()])
        model.photoDrafts["1"] = UnsavedPhotoDraft(photoID: "1", displayTitle: "", title: "New")
        await model.delete(photos: model.photos)
        #expect(model.photoDrafts.isEmpty)
        #expect(model.deletedPhotoIDs == ["1"])
    }

    // MARK: Banners

    @Test("A failure comes back after a later success message, until it is dismissed")
    func failuresAreNotCoveredUp() {
        let model = FlickrinoTests.makeModel(FakeFlickr([:]))
        model.report("Two photos weren't changed.", kind: .failure)
        model.report("Saved.", kind: .success)
        #expect(model.banner?.message == "Saved.")
        model.dismissBanner()
        #expect(model.banner?.message == "Two photos weren't changed.")
        model.dismissBanner()
        #expect(model.banner == nil)
    }

    // MARK: Albums

    @Test("Dragging in an album keeps an order that was changed on flickr.com")
    func reorderUsesLiveOrder() async throws {
        let photos = Dictionary(uniqueKeysWithValues: (1...5).map { ("\($0)", FakeFlickr.Remote()) })
        let (model, server) = try await makeModel(
            photos, albums: [.init(id: "a", title: "Trip", photoIDs: ["1", "2", "3", "4"])]
        ) {
            $0.albums[0].photoIDs = ["4", "5", "3", "2", "1"]
        }
        model.source = .album("a")
        await model.loadPhotos(reset: true)
        #expect(model.photos.map(\.id) == ["1", "2", "3", "4"])

        await model.reorderCurrentAlbum(moving: ["1"], before: "3")

        #expect(server.state.withLock { $0.albums[0].photoIDs } == ["4", "5", "1", "3", "2"])
        #expect(model.photos.map(\.id) == ["4", "1", "3", "2"])
    }

    @Test("Renaming an album keeps a description that was edited on flickr.com")
    func renameKeepsDescription() async throws {
        let (model, server) = try await makeModel(
            ["1": .init()], albums: [.init(id: "a", title: "Trip", photoIDs: ["1"], description: "Old")]
        ) {
            $0.albums[0].description = "Written on the web"
        }
        let album = try #require(model.albums.first)
        await model.renameAlbum(album, title: "Journey", description: nil)

        let live = server.state.withLock { $0.albums[0] }
        #expect(live.title == "Journey" && live.description == "Written on the web")
    }

    @Test("Merging duplicates uses the albums Flickr lists now, and deletes nothing if that fails", arguments: [false, true])
    func mergeAlbums(failing: Bool) async throws {
        let (model, server) = try await makeModel(
            ["1": .init(), "2": .init()], albums: [.init(id: "a", title: "Trip", photoIDs: ["1"])]
        ) {
            $0.albums.append(.init(id: "b", title: "Added on the web", photoIDs: ["2"]))
            if failing { $0.failing = ["flickr.photosets.addPhoto"] }
        }
        let keeper = try #require(model.photos.first { $0.id == "1" })
        let copy = try #require(model.photos.first { $0.id == "2" })

        await model.resolveDuplicateGroup(
            DuplicateGroup(id: "g", kind: .exactMetadata, photos: [keeper, copy], recommendedKeeperID: "1", reason: ""),
            keeper: keeper, others: [copy], mergeTags: false, mergeAlbums: true, deleteOthers: true
        )

        #expect((server["2"] == nil) == !failing)
        let kept = server.state.withLock { $0.albums[1].photoIDs.contains("1") }
        #expect(kept == !failing)
        #expect(model.banner?.kind == (failing ? .failure : .success))
    }

    @Test("A new album holds every photo, in order, in the app as well")
    func newAlbum() async throws {
        let (model, server) = try await makeModel(["1": .init(), "2": .init(), "3": .init()])
        await model.createAlbum(title: "New", description: "", from: ["2", "1", "3"])

        let album = try #require(server.state.withLock { $0.albums.first })
        #expect(album.photoIDs == ["2", "1", "3"])
        model.source = .album(album.id)
        await model.loadPhotos(reset: true)
        #expect(Set(model.photos.map(\.id)) == ["1", "2", "3"])
    }

    // MARK: Paging & Selection

    @Test("Loading more after edits skips no photos in a filtered view")
    func loadMoreAfterEdits() async throws {
        let count = AppModel.localPageSize + 60
        let photos = Dictionary(uniqueKeysWithValues: (1...count).map { ("\($0)", FakeFlickr.Remote()) })
        let (model, _) = try await makeModel(photos)
        model.filter.privacy = .publicOnly
        await model.loadPhotos(reset: true)
        #expect(model.photos.count == AppModel.localPageSize)

        await model.bulkSetVisibility(.privateOnly, for: Array(model.photos.prefix(40)))
        await model.loadPhotos(reset: false)

        #expect(Set(model.photos.map(\.id)).count == count)
        #expect(model.photos.count == count && model.totalPhotos == count)
    }

    @Test("Selecting a suggested shoot includes photos the grid hadn't loaded yet")
    func selectBeyondLoadedPage() async throws {
        let count = AppModel.localPageSize + 5
        let photos = Dictionary(uniqueKeysWithValues: (1...count).map { ("\($0)", FakeFlickr.Remote()) })
        let (model, _) = try await makeModel(photos)
        let loaded = Set(model.photos.map(\.id))
        let ids = Set(photos.keys.filter { !loaded.contains($0) }.prefix(3) + loaded.prefix(2))

        await model.select(photoIDs: ids)

        #expect(model.selection == ids)
        #expect(Set(model.selectedPhotos.map(\.id)) == ids)
    }
}
