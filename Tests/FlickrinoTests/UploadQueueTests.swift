import CoreGraphics
import FlickrKit
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import Flickrino

@MainActor
@Suite("Upload queue")
struct UploadQueueTests {
    private func stage(
        _ names: [String],
        in folder: URL,
        settleTime: TimeInterval = 0,
        model: AppModel
    ) async throws -> UploadQueue {
        let urls = names.map { folder.appendingPathComponent($0) }
        for url in urls { try Data("bytes of \(url.lastPathComponent)".utf8).write(to: url) }
        let queue = UploadQueue(settleTime: settleTime, reconnectPatience: .zero)
        queue.add(urls, model: model)
        try await finishStaging(queue)
        try #require(queue.items.count == names.count)
        return queue
    }

    private func finishStaging(_ queue: UploadQueue) async throws {
        try await eventually("files are scanned") { !queue.isScanning && !queue.isCheckingDuplicates }
    }

    @discardableResult
    private func upload(
        _ queue: UploadQueue,
        model: AppModel,
        options: UploadOptions = UploadOptions(),
        albumID: String? = nil,
        sendToAIQueue: Bool = false,
        autoApplyAI: Bool = false
    ) async -> Bool {
        await queue.upload(
            options: options, albumID: albumID,
            sendToAIQueue: sendToAIQueue, autoApplyAI: autoApplyAI, startAI: false,
            model: model
        )
    }

    private func isDone(_ item: UploadItem) -> Bool {
        if case .done = item.state { return true } else { return false }
    }

    // MARK: Uploading

    @Test("Each file arrives intact with its own title, tags, and privacy, joins the album, and appears in the grid")
    func uploadsWithMetadata() async throws {
        let server = FakeFlickr(["1": .init(title: "Old")], albums: [.init(id: "a1", title: "Trip", photoIDs: ["1"])])
        let model = try await makeSyncedModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["lake.jpg", "hill.jpg"], in: folder, model: model)
            queue.items[1].customTitle = "The Hill"
            queue.items[1].customTagText = "Golden Hour, summer"

            await upload(
                queue, model: model,
                options: UploadOptions(title: "Trip", description: "Day 1", tags: ["Summer"]),
                albumID: "a1"
            )

            #expect(queue.items.map(\.state) == [.done(photoID: "1001"), .done(photoID: "1002")])
            #expect(!queue.isUploading)
            let lake = try #require(server["1001"])
            #expect(lake.title == "Trip lake" && lake.description == "Day 1" && lake.tags == ["Summer"])
            #expect(lake.file == Data("bytes of lake.jpg".utf8))
            #expect(!lake.isPublic)
            #expect(server["1002"]?.title == "The Hill")
            #expect(server["1002"]?.tags == ["Summer", "Golden Hour"])
            #expect(server.state.withLock { $0.albums[0].photoIDs } == ["1", "1001", "1002"])
            #expect(model.banner?.message == "Uploaded 2 files.")

            try await finishSync(model)
            #expect(Set(model.photos.map(\.id)) == ["1", "1001", "1002"])
        }
    }

    @Test("Before the library is indexed, the grid reloads straight from Flickr")
    func uploadWithoutIndex() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["lake.jpg"], in: folder, model: model)
            await upload(queue, model: model)
            #expect(model.photos.map(\.id) == ["1001"])
        }
    }

    @Test("One rejected file does not stop the rest, and uploading again sends only that file")
    func retriesOnlyFailures() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg", "c.jpg"], in: folder, model: model)
            server.state.withLock { $0.failing = ["upload:b"] }

            await upload(queue, model: model)
            #expect(queue.items.map(isDone) == [true, false, true])
            guard case let .failed(reason) = queue.items[1].state else { Issue.record("b should have failed"); return }
            #expect(reason.contains("File size was zero"))
            #expect(model.banner?.message == "Uploaded 2, 1 failed.")
            #expect(model.banner?.kind == .failure)

            server.state.withLock { $0.failing = []; $0.requests = [] }
            await upload(queue, model: model)
            #expect(queue.items.allSatisfy(isDone))
            #expect(server.requests.filter { $0.hasPrefix("upload") } == ["upload:b"])
            #expect(model.banner?.message == "Uploaded 1 file.")
        }
    }

    @Test("A photo that uploads but cannot be added to the album is reported")
    func reportsAlbumFailure() async throws {
        let server = FakeFlickr([:], albums: [.init(id: "a1", title: "Trip", photoIDs: [])])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg"], in: folder, model: model)
            server.state.withLock { $0.failing = ["flickr.photosets.addPhoto:1002"] }

            await upload(queue, model: model, albumID: "a1")

            #expect(queue.items.allSatisfy(isDone))
            #expect(model.banner?.kind == .failure)
            #expect(model.banner?.message == "Uploaded 2 files, but 1 couldn\u{2019}t be added to the album.")
        }
    }

    @Test("Adding to the album again repeats only that step, and a photo that is already in it counts as added")
    func retriesAlbumOnly() async throws {
        let server = FakeFlickr([:], albums: [.init(id: "a1", title: "Trip", photoIDs: [])])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg", "c.jpg"], in: folder, model: model)
            server.state.withLock {
                $0.failing = ["flickr.photosets.addPhoto:1001"]
                $0.dropped = ["flickr.photosets.addPhoto:1002"]
            }
            await upload(queue, model: model, albumID: "a1")
            #expect(queue.items.map { $0.missedAlbum?.id } == ["a1", "a1", nil])

            server.state.withLock { $0.dropped = [] }
            await queue.retryMissedAlbums(model: model)
            #expect(queue.items.map { $0.missedAlbum?.id } == ["a1", nil, nil])
            #expect(model.banner?.message == "1 photo still couldn\u{2019}t be added to the album.")

            server.state.withLock { $0.failing = []; $0.dropped = []; $0.requests = [] }
            await queue.retryMissedAlbums(model: model)
            #expect(queue.items.allSatisfy { $0.missedAlbum == nil })
            #expect(server.requestCount("flickr.photosets.addPhoto") == 1 && server.requestCount("upload") == 0)
            #expect(Set(server.state.withLock { $0.albums[0].photoIDs }) == ["1001", "1002", "1003"])
            #expect(model.banner?.message == "Added 1 photo to the album.")
        }
    }

    // MARK: Lost Answers

    private func isUnconfirmed(_ item: UploadItem) -> Bool {
        if case .unconfirmed = item.state { return true } else { return false }
    }

    @Test("If only Flickr's answer was lost, the photo is found there and still joins the album")
    func findsLostUpload() async throws {
        let server = FakeFlickr([:], albums: [.init(id: "a1", title: "Trip", photoIDs: [])])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg", "c.jpg"], in: folder, model: model)
            server.state.withLock { $0.dropped = ["upload:b"] }
            await upload(queue, model: model, albumID: "a1")

            #expect(queue.items.map(\.state) == ["1001", "1002", "1003"].map { .done(photoID: $0) })
            #expect(Set(server.state.withLock { $0.albums[0].photoIDs }) == ["1001", "1002", "1003"])
            #expect(server.requestCount("upload") == 3)
            #expect(model.banner?.message == "Uploaded 3 files.")
        }
    }

    @Test("A file Flickr didn't confirm is never sent again until Flickr says it isn't there", arguments: [true, false])
    func unconfirmedUpload(arrived: Bool) async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg"], in: folder, model: model)
            server.state.withLock { $0.dropped = ["upload:a"]; $0.failing = ["flickr.people.getPhotos"] }
            let canClose = await upload(queue, model: model, sendToAIQueue: true)
            #expect(!canClose)
            #expect(queue.items.map(isUnconfirmed) == [true, false])
            #expect(model.banner?.message.hasPrefix("Uploaded 1, 1 not confirmed. Upload again to look for it") == true)
            #expect(model.banner?.kind == .failure)

            // Flickr can't be asked yet.
            server.state.withLock { $0.dropped = [] }
            await upload(queue, model: model)
            #expect(isUnconfirmed(queue.items[0]))
            #expect(server.requestCount("upload:a") == 1)

            server.state.withLock {
                $0.failing = []
                if !arrived { $0.photos["1001"] = nil }
            }
            // Edits made since don't hide what was sent before.
            queue.items[0].customTitle = "New Title"
            await upload(queue, model: model)
            #expect(queue.items[0].state == .done(photoID: arrived ? "1001" : "1003"))
            #expect(server.requestCount("upload") == (arrived ? 2 : 3))
            #expect(server.state.withLock { $0.photos.count } == 2)
        }
    }

    @Test("Flickr gets time to finish with a file before it is sent again")
    func waitsForFlickrToFinish() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg"], in: folder, settleTime: 1.5, model: model)
            server.state.withLock { $0.dropped = ["upload"] }
            // Still being processed when the run ends.
            server.state.withLock { $0.failing = ["flickr.people.getPhotos"] }
            await upload(queue, model: model)
            #expect(isUnconfirmed(queue.items[0]))

            let photo = server.state.withLock { state in
                state.failing = []; state.dropped = []; state.requests = []
                return state.photos.removeValue(forKey: "1001")
            }
            let task = Task { await upload(queue, model: model) }
            try await eventually("the first look finds nothing") { server.requestCount("flickr.people.getPhotos") == 1 }
            server.state.withLock { $0.photos["1001"] = photo }
            _ = await task.value
            #expect(queue.items[0].state == .done(photoID: "1001"))
            #expect(server.requestCount("upload") == 0)
        }
    }

    @Test("When the connection is down, the upload stops after a few files and leaves the rest waiting")
    func stopsWithoutConnection() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"], in: folder, model: model)
            server.state.withLock { $0.dropped = ["upload", "flickr.test.login", "flickr.people.getPhotos"] }
            await upload(queue, model: model)
            #expect(server.requestCount("upload") == 3)
            #expect(queue.items.map(isUnconfirmed) == [true, true, true, false, false])
            #expect(queue.items[3].state == .waiting && queue.items[4].state == .waiting)
            #expect(queue.stopReason != nil)
            #expect(model.banner?.message.hasPrefix("Upload stopped. ") == true)

            server.state.withLock { $0.dropped = [] }
            await upload(queue, model: model)
            #expect(queue.items.allSatisfy(isDone) && queue.stopReason == nil)
            #expect(server.requestCount("upload") == 5)
        }
    }

    // MARK: Stopping

    @Test("Stopping while the last photo joins its album still says the upload was stopped")
    func stopDuringLastAlbumStep() async throws {
        let server = FakeFlickr([:], albums: [.init(id: "a1", title: "Trip", photoIDs: [])])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg"], in: folder, model: model)
            let running = Mutex<Task<Bool, Never>?>(nil)
            server.state.withLock {
                $0.onRequest = { if $0 == "flickr.photosets.addPhoto:1001" { running.withLock { $0?.cancel() } } }
            }
            let task = Task { await upload(queue, model: model, albumID: "a1", sendToAIQueue: true) }
            running.withLock { $0 = task }
            #expect(await task.value == false)
            #expect(model.visionQueue.items.isEmpty)
            #expect(model.banner?.message.hasPrefix("Upload stopped.") == true)
        }
    }

    @Test("Signing out stops an upload")
    func signingOutStops() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg", "c.jpg"], in: folder, model: model)
            server.state.withLock { $0.held = ["upload:b"] }
            // Not in a task the sheet could cancel.
            let task = Task { await upload(queue, model: model) }
            try await eventually("b is uploading") { server.requests.contains("upload:b") }
            #expect(model.unfinishedWork == "Uploading photos isn\u{2019}t finished.")
            model.token = nil
            model.transfers.stopAll()
            _ = await task.value
            #expect(model.unfinishedWork == nil)
            #expect(!queue.isUploading)
            #expect(!server.requests.contains("upload:c"))
            #expect(queue.items[2].state == .waiting)
        }
    }

    @Test("Stopping leaves the interrupted file and the rest waiting, not failed")
    func stopLeavesFilesWaiting() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg", "c.jpg"], in: folder, model: model)
            server.state.withLock { $0.held = ["upload:b"] }

            let task = Task { await upload(queue, model: model) }
            try await eventually("b is uploading") { server.requests.contains("upload:b") }
            #expect(queue.isUploading)
            #expect(queue.items[1].state == .uploading)
            task.cancel()
            _ = await task.value

            #expect(queue.items.map(\.state) == [.done(photoID: "1001"), .waiting, .waiting])
            #expect(!queue.isUploading)
            #expect(!server.requests.contains("upload:c"))
            #expect(model.banner?.message == "Upload stopped. 1 file uploaded.")
            #expect(model.photos.map(\.id) == ["1001"])
        }
    }

    @Test("Stopping while a photo is being added to its album still finishes that")
    func stopFinishesAlbum() async throws {
        let server = FakeFlickr([:], albums: [.init(id: "a1", title: "Trip", photoIDs: [])])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg"], in: folder, model: model)
            let running = Mutex<Task<Bool, Never>?>(nil)
            server.state.withLock {
                $0.onRequest = { key in
                    if key == "flickr.photosets.addPhoto:1001" { running.withLock { $0?.cancel() } }
                }
            }

            let task = Task { await upload(queue, model: model, albumID: "a1") }
            running.withLock { $0 = task }
            _ = await task.value

            #expect(queue.items.map(\.state) == [.done(photoID: "1001"), .waiting])
            #expect(server.state.withLock { $0.albums[0].photoIDs } == ["1001"])
            #expect(model.banner?.message == "Upload stopped. 1 file uploaded.")
        }
    }

    @Test("Stopping with the AI queue on keeps the sheet open and says the photos were not queued")
    func stopSkipsAIQueue() async throws {
        let server = FakeFlickr([:])
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg", "b.jpg"], in: folder, model: model)
            server.state.withLock { $0.held = ["upload:b"] }

            let task = Task { await upload(queue, model: model, sendToAIQueue: true) }
            try await eventually("b is uploading") { server.requests.contains("upload:b") }
            task.cancel()
            let canClose = await task.value

            #expect(!canClose)
            #expect(model.visionQueue.items.isEmpty)
            #expect(model.banner?.message == "Upload stopped. 1 file uploaded, but not sent to the AI queue.")
        }
    }

    // MARK: AI Queue

    @Test("New uploads go to the AI queue, applying results only when asked", arguments: [false, true])
    func sendsToAIQueue(autoApply: Bool) async throws {
        let server = FakeFlickr(["1": .init(title: "Old")])
        let model = try await makeSyncedModel(server)
        try await withTemporaryFolder { folder in
            let queue = try await stage(["a.jpg"], in: folder, model: model)
            let canClose = await upload(queue, model: model, sendToAIQueue: true, autoApplyAI: autoApply)
            try await finishSync(model)

            #expect(canClose)
            #expect(model.source == .aiQueue)
            #expect(model.visionQueue.items.map(\.id) == ["1001"])
            #expect(!model.visionQueue.isRunning)
            // The sheet's choice always wins over the queue's own switches, on or off.
            let override = try #require(model.visionQueue.items.first?.autoApplyOverride)
            #expect(override.mergeTags == autoApply)
            #expect(override.fillEmptyDescription == autoApply)
            #expect(!override.applyTitle)
        }
    }

    // MARK: Staging

    @Test("Folders are scanned, two drops in a row both count, and nothing is staged twice")
    func stagesDrops() async throws {
        let model = makeModel(FakeFlickr([:]))
        try await withTemporaryFolder { folder in
            let trip = folder.appendingPathComponent("Trip/Day 1", isDirectory: true)
            try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: trip.appendingPathComponent("a.jpg"))
            try Data("x".utf8).write(to: trip.appendingPathComponent("notes.txt"))
            try Data("y".utf8).write(to: folder.appendingPathComponent("b.mov"))
            let queue = UploadQueue()

            queue.add([folder.appendingPathComponent("Trip")], model: model)
            queue.add([folder.appendingPathComponent("b.mov"), trip.appendingPathComponent("a.jpg")], model: model)
            try await finishStaging(queue)

            #expect(queue.items.map(\.url.lastPathComponent) == ["a.jpg", "b.mov"])
            #expect(queue.items.map(\.relativeFolder) == ["Trip/Day 1", nil])
            #expect(queue.items.map(\.isVideo) == [false, true])

            queue.add([trip], model: model)
            try await finishStaging(queue)
            #expect(queue.items.count == 2)
            #expect(queue.scanNote == "No new supported photos or videos found. 1 skipped: 1 unsupported.")
        }
    }

    @Test("Clearing the list also discards a scan that is still running")
    func clearDiscardsScan() async throws {
        let model = makeModel(FakeFlickr([:]))
        try await withTemporaryFolder { folder in
            let file = folder.appendingPathComponent("a.jpg")
            try Data("x".utf8).write(to: file)
            let queue = UploadQueue()
            queue.add([file], model: model)
            queue.removeAll()
            #expect(!queue.isScanning)

            // Scans run in order, so once this one is done the discarded one is too.
            let other = folder.appendingPathComponent("b.jpg")
            try Data("y".utf8).write(to: other)
            queue.add([other], model: model)
            try await finishStaging(queue)
            #expect(queue.items.map(\.url.lastPathComponent) == ["b.jpg"])
        }
    }

    @Test("A file that is already on Flickr is flagged, and skipping duplicates removes only that one")
    func flagsDuplicates() async throws {
        let server = FakeFlickr(["1": .init(title: "Old")])
        let model = try await makeSyncedModel(server)
        let taken = try #require(UploadDuplicateChecker.parseExifDate("2024:06:01 10:20:30"))
        try await model.libraryIndex.upsertPhotos([
            Photo(id: "2", title: "lake", dateTaken: taken, originalWidth: 60, originalHeight: 40),
            Photo(id: "3", title: "boat", dateTaken: taken.addingTimeInterval(86_400), originalWidth: 60, originalHeight: 40),
        ])
        try await withTemporaryFolder { folder in
            let lake = folder.appendingPathComponent("lake.jpg")
            try writeJPEG(to: lake, width: 60, height: 40, taken: "2024:06:01 10:20:30")
            let hill = folder.appendingPathComponent("hill.jpg")
            try writeJPEG(to: hill, width: 60, height: 40, taken: "2023:01:01 08:00:00")
            // Another photo with a name that cameras use over and over.
            let boat = folder.appendingPathComponent("boat.jpg")
            try writeJPEG(to: boat, width: 60, height: 40, taken: "2022:01:01 08:00:00")
            let queue = UploadQueue()
            queue.add([lake, hill, boat], model: model)
            try await finishStaging(queue)

            @MainActor func item(_ name: String) throws -> UploadItem {
                try #require(queue.items.first { $0.url.lastPathComponent == name })
            }
            #expect(try item("lake.jpg").duplicateMatches.map(\.id) == ["2"] && item("lake.jpg").isLikelyDuplicate)
            #expect(try item("boat.jpg").hasPotentialDuplicate && !item("boat.jpg").isLikelyDuplicate)
            #expect(try !item("hill.jpg").hasPotentialDuplicate)
            queue.removeDuplicates()
            #expect(Set(queue.items.map(\.url.lastPathComponent)) == ["hill.jpg", "boat.jpg"])
        }
    }

    private func writeJPEG(to url: URL, width: Int, height: Int, taken: String) throws {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }

    @Test("Access is given up only for files and folders with nothing left in the list")
    func unusedScopes() {
        func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
        let scopes: Set<URL> = [url("/p/a.jpg"), url("/p/b.jpg"), url("/Trip"), url("/Tri"), url("/Empty")]
        let files = [url("/p/a.jpg"), url("/Trip/Day 1/c.jpg")]

        #expect(Set(UploadQueue.unusedScopes(scopes, files: files)) == [url("/p/b.jpg"), url("/Tri"), url("/Empty")])
        #expect(Set(UploadQueue.unusedScopes(scopes, files: [])) == scopes)
        #expect(UploadQueue.unusedScopes([url("/")], files: files).isEmpty)
    }
}
