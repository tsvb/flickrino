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

    @Test("Starting with chosen photos leaves the rest of the queue alone")
    func analyzesOnlyChosenPhotos() async throws {
        let (model, _, analyzer) = try await makeModel(5)
        let queue = model.visionQueue
        let ids = model.photos.map(\.id)
        queue.enqueue(Array(model.photos.prefix(2)), existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        analyzer.calls.withLock { $0 = [] }

        queue.enqueue(Array(model.photos.dropFirst(2)), existingResults: [:])
        queue.requeueDifferentModel(currentModelID: "newer-model", existingResults: model.visionResults)
        #expect(queue.queuedCount == 5)
        queue.start(using: model, only: Set(ids.prefix(2)))
        #expect(queue.heldPhotoIDs == Set(ids.dropFirst(2)))
        try await finish(queue)
        #expect(Set(analyzer.photoIDs) == Set(ids.prefix(2)))
        #expect(queue.queuedCount == 3 && queue.heldPhotoIDs.isEmpty)

        // Nothing chosen is queued anymore, so nothing starts.
        queue.start(using: model, only: Set(ids.prefix(2)))
        #expect(!queue.isRunning)
        queue.start(using: model)
        try await finish(queue)
        #expect(analyzer.photoIDs.count == 5)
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
        model.visionSettings.allowPhotos(to: .claude)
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

    @Test("Photos added to a run on this Mac wait too if results are saved to Flickr by themselves")
    func holdsAdditionsThatWouldBeSaved() async throws {
        let (model, server, analyzer) = try await makeModel(3)
        let queue = model.visionQueue
        queue.autoApply.applyTitle = true
        let photos = model.photos
        let analysis = analysis
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            await MainActor.run { _ = queue.enqueue(photos, existingResults: [:]) }
            return VisionResult(photo: photo, analysis: analysis, model: "test-model")
        }
        let titles = server.state.withLock { $0.photos.mapValues(\.title) }
        queue.enqueue([photos[0]], existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(analyzer.photoIDs == [photos[0].id])
        #expect(server[photos[0].id]?.title == "Beach")
        for photo in photos.dropFirst() { #expect(server[photo.id]?.title == titles[photo.id]) }
    }

    @Test("Applying to all changes exactly the photos that were counted")
    func bulkApplyMatchesCount() async throws {
        let (model, server, _) = try await makeModel(4)
        let queue = model.visionQueue
        queue.autoApply.applyTitle = true
        server.state.withLock { $0.failing = ["flickr.photos.setMeta"] }
        queue.enqueue(Array(model.photos.prefix(2)), existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        server.state.withLock { $0.failing = [] }
        queue.autoApply.applyTitle = false
        queue.enqueue([model.photos[2]], existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(queue.saveFailedCount == 2 && queue.readyCount == 1)
        let agreed = queue.applicablePhotoIDs
        #expect(agreed.count == queue.applicableCount && agreed.count == 3)

        // One more finishes while the question is open.
        queue.enqueue([model.photos[3]], existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        await queue.applyBulkToReady(agreed, applyDescription: true, overwriteDescription: true, model: model)
        let changed = server.state.withLock { $0.photos.filter { $0.value.description == "A beach" }.map(\.key) }
        #expect(Set(changed) == agreed)
    }

    @Test("An AI description doesn't replace one written on flickr.com since the last sync")
    func keepsDescriptionFromTheWeb() async throws {
        let (model, server, _) = try await makeModel(2)
        server.state.withLock { $0.photos["1"]?.description = "Written on the web" }
        for photo in model.photos { await model.fillDescription("A beach", for: photo) }
        #expect(server["1"]?.description == "Written on the web")
        #expect(model.photos.first { $0.id == "1" }?.description == "Written on the web")
        #expect(server["2"]?.description == "A beach")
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

    @Test("Uploads join a run only if it uses the AI model their sheet named", arguments: [true, false])
    func uploadsKeepProvider(sameModel: Bool) async throws {
        let (model, server, analyzer) = try await makeModel(1)
        let queue = model.visionQueue
        model.visionSettings.provider = .claude
        model.visionSettings.allowPhotos(to: .claude)
        defer { model.visionSettings.provider = .appleOnDevice }
        model.anthropicKey = "test"
        server.state.withLock { $0.photos["9"] = .init(title: "Uploaded") }
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let analysis = analysis
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            if photo.id == "1" { await Task { for await _ in answers { break } }.value }
            return VisionResult(photo: photo, analysis: analysis, model: "test-model")
        }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await eventually("the run is busy") { analyzer.photoIDs == ["1"] }

        if !sameModel { model.visionSettings.provider = .appleOnDevice }
        await model.enqueueUploadedPhotosInAIQueue(
            photoIDs: ["9"], autoTagAndDescribe: false, autoStart: true, agreedTo: model.visionSettings
        )
        #expect(queue.heldPhotoIDs == (sameModel ? [] : ["9"]))
        if !sameModel { #expect(queue.lastActionMessage?.contains("sends photos to Anthropic") == true) }
        answer.finish()
        try await finish(queue)
        #expect(Set(analyzer.photoIDs) == (sameModel ? ["1", "9"] : ["1"]))
    }

    @Test("Uploads wait if the AI settings changed after their sheet named a model")
    func uploadsWaitAfterChange() async throws {
        let (model, server, analyzer) = try await makeModel(1)
        server.state.withLock { $0.photos["9"] = .init(title: "Uploaded") }
        var agreed = model.visionSettings
        agreed.provider = .localServer
        await model.enqueueUploadedPhotosInAIQueue(
            photoIDs: ["9"], autoTagAndDescribe: false, autoStart: true, agreedTo: agreed
        )
        #expect(!model.visionQueue.isRunning && model.visionQueue.queuedCount == 1)
        #expect(analyzer.photoIDs.isEmpty)
    }

    @Test("No photo goes to a service the user hasn't agreed to, however the analysis starts", arguments: [
        VisionProvider.claude, .gemini, .applePrivateCloud,
    ])
    func needsConsent(provider: VisionProvider) async throws {
        let (model, server, analyzer) = try await makeModel(1)
        let queue = model.visionQueue
        defer { model.visionSettings.provider = .appleOnDevice }
        model.visionSettings.provider = provider
        // Agreeing to one service says nothing about another.
        for other in VisionProvider.allCases { model.visionSettings.allowPhotos(to: other) }
        model.visionSettings.withdrawPhotos(from: provider)
        model.anthropicKey = "test"
        model.geminiKey = "test"

        // The check that every analysis passes through, which comes before the photo is even fetched.
        let photo = try #require(model.photos.first)
        let result = await VisionRunner.analyze(photo: photo, model: model)
        #expect(result.analysis == nil && result.stopsRun)
        #expect(result.error == VisionRunner.consentMissingMessage(model.visionSettings))

        // Private Cloud Compute may not be available on the Mac that runs this.
        guard model.canRunVision else { return }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        #expect(!queue.isRunning && queue.lastActionIsError)
        queue.clearAll()
        server.state.withLock { $0.photos["9"] = .init(title: "Uploaded") }
        await model.enqueueUploadedPhotosInAIQueue(
            photoIDs: ["9"], autoTagAndDescribe: false, autoStart: true, agreedTo: model.visionSettings
        )
        #expect(!queue.isRunning && queue.queuedCount == 1)
        #expect(analyzer.photoIDs.isEmpty)

        model.visionSettings.allowPhotos(to: provider)
        queue.start(using: model)
        try await finish(queue)
        #expect(analyzer.photoIDs == ["9"])
    }

    @Test("Withdrawing permission ends a run that sends photos to that service, and no other")
    func withdrawingStopsRun() async throws {
        let (model, _, analyzer) = try await makeModel(5)
        let queue = model.visionQueue
        model.visionSettings.provider = .claude
        model.visionSettings.allowPhotos(to: .claude)
        defer { model.visionSettings.provider = .appleOnDevice }
        model.anthropicKey = "test"
        queue.analyzePhoto = { photo, context in
            analyzer.calls.withLock { $0.append((photo.id, context.settings.provider)) }
            try? await Task.sleep(for: .seconds(60))
            return VisionResult(photo: photo, error: VisionRunner.cancelledErrorMessage, model: "test-model")
        }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await eventually("the run is busy") { !analyzer.photoIDs.isEmpty }
        model.withdrawPhotoConsent(from: .gemini)
        #expect(queue.isRunning)
        model.withdrawPhotoConsent(from: .claude)
        #expect(!queue.isRunning && model.visionSettings.needsPhotoConsent)
        try await eventually("the photos are queued again") { queue.queuedCount == 5 }
        #expect(analyzer.photoIDs.count < 5)
    }

    @Test("Saving one field doesn't hide that another one still isn't on Flickr")
    func keepsOtherFailure() async throws {
        let (model, server, _) = try await makeModel(1)
        let queue = model.visionQueue
        queue.autoApply.applyTitle = true
        server.state.withLock { $0.failing = ["flickr.photos.setMeta"] }
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(queue.saveFailedCount == 1)

        server.state.withLock { $0.failing = [] }
        // The second time, there is nothing left to change.
        for _ in 1...2 {
            await queue.applySingle(photoID: "1", mergeTags: true, model: model)
            #expect(server["1"]?.tags == ["sea"])
            #expect(queue.saveFailedCount == 1)
        }

        await queue.retryFailedSaves(model: model)
        #expect(server["1"]?.title == "Beach")
        #expect(queue.saveFailedCount == 0 && queue.items.first?.unsavedFields == nil)
    }

    @Test("Quitting while AI results are being saved asks first")
    func bulkApplyIsUnfinishedWork() async throws {
        let (model, server, _) = try await makeModel(1)
        let queue = model.visionQueue
        queue.enqueue(model.photos, existingResults: [:])
        queue.start(using: model)
        try await finish(queue)
        #expect(model.unfinishedWork == nil)

        server.state.withLock { $0.held = ["flickr.photos.setMeta"] }
        let task = Task { await queue.applyBulkToReady(queue.applicablePhotoIDs, applyTitle: true, model: model) }
        try await eventually("the title is being saved") { server.requests.contains { $0.hasPrefix("flickr.photos.setMeta") } }
        #expect(model.unfinishedWork == "AI results are still being saved to Flickr.")
        task.cancel()
        await task.value
        #expect(model.unfinishedWork == nil)
    }

    @Test("An answer about a photo that was deleted meanwhile doesn't bring it back")
    func deletedPhotoStaysDeleted() async throws {
        let (model, _, _) = try await makeModel(2)
        let photo = try #require(model.photos.first { $0.id == "1" })
        try await model.libraryIndex.deletePhotos(["1"])
        try await model.libraryIndex.saveVisionResults([VisionResult(photo: photo, analysis: analysis, model: "m")])
        #expect(try await model.libraryIndex.stats().photoCount == 1)
    }

    @Test("Uploads sent to the queue don't start other photos that were waiting")
    func uploadsDontStartOthers() async throws {
        let (model, server, analyzer) = try await makeModel(1)
        model.visionQueue.enqueue(model.photos, existingResults: [:])
        server.state.withLock { $0.photos["9"] = .init(title: "Uploaded") }

        await model.enqueueUploadedPhotosInAIQueue(photoIDs: ["9"], autoTagAndDescribe: false, autoStart: true, agreedTo: model.visionSettings)

        #expect(!model.visionQueue.isRunning)
        #expect(analyzer.photoIDs.isEmpty)
        #expect(model.visionQueue.queuedCount == 2)
    }
}
