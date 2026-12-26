import FlickrKit
import Foundation
import Synchronization
import Testing
@testable import Flickrino

@MainActor
@Suite("AI queue")
struct VisionQueueTests {
    private let analysis = VisionAnalysis(summary: "A beach", suggestedTitle: "Beach", suggestedTags: ["sea"])

    /// Records what the queue asks for, and answers without any AI service.
    private final class Analyzer: Sendable {
        let calls = Mutex<[(photoID: String, provider: VisionProvider)]>([])
        var photoIDs: [String] { calls.withLock { $0.map(\.photoID) } }
    }

    private func makeModel(_ count: Int = 3) async throws -> (AppModel, FakeFlickr, Analyzer) {
        let photos = Dictionary(uniqueKeysWithValues: (1...count).map { ("\($0)", FakeFlickr.Remote()) })
        let server = FakeFlickr(photos)
        let model = try await makeSyncedModel(server)
        await model.loadPhotos(reset: true)
        model.visionSettings.provider = .appleOnDevice

        let analyzer = Analyzer()
        let analysis = analysis
        model.visionQueue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            return VisionResult(photo: photo, analysis: analysis, model: "test-model")
        }
        return (model, server, analyzer)
    }

    private func finish(_ queue: VisionQueue) async throws {
        try await eventually("the queue finishes") { !queue.isRunning }
    }

    @Test("Changing the provider in Settings doesn't affect a run that already started")
    func keepsProvider() async throws {
        let (model, _, analyzer) = try await makeModel()
        let queue = model.visionQueue
        let analysis = analysis
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            await MainActor.run { model.visionSettings.provider = .claude }
            return VisionResult(photo: photo, analysis: analysis, model: "test-model")
        }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)

        #expect(analyzer.calls.withLock { $0.map(\.provider) } == [.appleOnDevice, .appleOnDevice, .appleOnDevice])
        #expect(queue.readyCount == 3)
        model.visionSettings.provider = .appleOnDevice
    }

    @Test("An error that would repeat for every photo pauses the run instead of failing the rest")
    func pausesOnSharedError() async throws {
        let (model, _, analyzer) = try await makeModel(5)
        let queue = model.visionQueue
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            return VisionResult(photo: photo, error: "Your credit balance is too low", stopsRun: true)
        }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await eventually("the queue pauses") { queue.isPaused || !queue.isRunning }

        #expect(analyzer.photoIDs.count == 1)
        #expect(queue.queuedCount >= 4)
        queue.stop()
    }

    @Test("Retrying a failed save sends it again without paying for another analysis")
    func retriesSaves() async throws {
        let (model, server, analyzer) = try await makeModel(1)
        let queue = model.visionQueue
        queue.autoApply.mergeTags = true
        server.state.withLock { $0.failing = ["flickr.photos.addTags", "flickr.photos.setTags"] }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(queue.saveFailedCount == 1)

        server.state.withLock { $0.failing = [] }
        await queue.retryFailedSaves(model: model)

        #expect(queue.saveFailedCount == 0)
        #expect(server["1"]?.tags == ["sea"])
        #expect(analyzer.photoIDs == ["1"])
    }

    @Test("Analyzing again with another model leaves the skip setting on and redoes only those photos")
    func redoesOtherModels() async throws {
        let (model, _, analyzer) = try await makeModel(2)
        let queue = model.visionQueue
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        analyzer.calls.withLock { $0 = [] }

        let count = queue.requeueDifferentModel(currentModelID: "newer-model", existingResults: model.visionResults)
        #expect(count == 2)
        #expect(queue.skipAlreadyAnalyzed)
        queue.start(using: model)
        try await finish(queue)

        #expect(Set(analyzer.photoIDs) == ["1", "2"])
        #expect(queue.items.allSatisfy { !$0.ignoresCachedResult })
    }

    @Test("Results are kept across a restart of the queue and saved to the index before quitting")
    func savesBeforeQuitting() async throws {
        let (model, _, _) = try await makeModel(2)
        let queue = model.visionQueue
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        await model.finishSaving()

        let saved = try await model.libraryIndex.loadVisionResults()
        #expect(saved.count == 2)
    }

    @Test("Stopping keeps the answer to a request that was already sent, so it isn't paid for twice")
    func keepsAnswerAfterStop() async throws {
        let (model, server, analyzer) = try await makeModel(2)
        let queue = model.visionQueue
        queue.autoApply.applyTitle = true
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let analysis = analysis
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            // Like a request in flight, this doesn't end when the run is canceled.
            await Task { for await _ in answers { break } }.value
            return VisionResult(photo: photo, analysis: analysis, model: "test-model")
        }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await eventually("a request is sent") { analyzer.photoIDs.count == 1 }
        let first = try #require(analyzer.photoIDs.first)

        queue.stop()
        #expect(queue.queuedCount == 1)
        answer.yield()
        try await eventually("the answer is kept") { queue.readyCount == 1 }
        #expect(model.visionResults[first]?.analysis != nil)
        #expect(server[first]?.title != "Beach")

        queue.start(using: model)
        try await eventually("the other photo is sent") { analyzer.photoIDs.count == 2 }
        answer.finish()
        try await finish(queue)
        #expect(Set(analyzer.photoIDs).count == 2)
    }

    @Test("Photos added to a run that sends them off this Mac wait until the user agrees")
    func holdsAdditions() async throws {
        let (model, _, analyzer) = try await makeModel(4)
        let queue = model.visionQueue
        model.visionSettings.provider = .claude
        defer { model.visionSettings.provider = .appleOnDevice }
        model.anthropicKey = "test"
        let photos = model.photos
        let ids = photos.map(\.id)
        let analysis = analysis
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            if photo.id == ids[0] {
                await MainActor.run {
                    _ = queue.enqueue(Array(photos[1...2]), existingResults: [:])
                    queue.addToRun([ids[1]])
                    _ = queue.enqueue([photos[3]], existingResults: [:], joinsRun: true)
                }
            }
            return VisionResult(photo: photo, analysis: analysis, model: "test-model")
        }
        queue.enqueue([photos[0]], existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(Set(analyzer.photoIDs) == [ids[0], ids[1], ids[3]])
        #expect(queue.queuedCount == 1)

        queue.start(using: model)
        try await finish(queue)
        #expect(analyzer.photoIDs.last == ids[2])
    }

    @Test("Retrying a save that did reach Flickr settles it")
    func settlesLostReply() async throws {
        let (model, server, _) = try await makeModel(1)
        let queue = model.visionQueue
        queue.autoApply.applyTitle = true
        server.state.withLock { $0.dropped = ["flickr.photos.setMeta"] }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(server["1"]?.title == "Beach")
        #expect(queue.saveFailedCount == 1)

        server.state.withLock { $0.dropped = [] }
        await queue.retryFailedSaves(model: model)
        #expect(queue.appliedCount == 1)
        #expect(model.photos.first?.title == "Beach")
    }

    @Test("A Google token refreshed for one account doesn't replace the account connected meanwhile")
    func keepsNewGoogleAccount() async throws {
        let (model, _, _) = try await makeModel(1)
        func token(_ name: String) -> GoogleOAuthToken {
            GoogleOAuthToken(accessToken: name, refreshToken: "", expiresAt: .distantFuture, email: name)
        }
        model.googleOAuthToken = token("new")
        let credential = try await model.adoptRefreshed(token("refreshed"), replacing: token("old"))
        guard case .bearerToken("new") = credential else {
            Issue.record("used the old account")
            return
        }
        #expect(model.googleOAuthToken == token("new"))

        model.googleOAuthToken = nil
        await #expect(throws: VisionError.self) {
            _ = try await model.adoptRefreshed(token("refreshed"), replacing: token("old"))
        }
    }

    @Test("Uploads sent to the queue don't start other photos that were waiting")
    func uploadsDontStartOthers() async throws {
        let (model, server, analyzer) = try await makeModel(1)
        model.visionQueue.enqueue(model.photos, existingResults: [:])
        server.state.withLock { $0.photos["9"] = .init(title: "Uploaded") }

        await model.enqueueUploadedPhotosInAIQueue(photoIDs: ["9"], autoTagAndDescribe: false, autoStart: true)

        #expect(!model.visionQueue.isRunning)
        #expect(analyzer.photoIDs.isEmpty)
        #expect(model.visionQueue.queuedCount == 2)
    }
}
