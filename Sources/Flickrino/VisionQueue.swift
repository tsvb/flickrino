import FlickrKit
import Foundation
import Observation

/// Tracks live status of a single photo inside the continuous AI Vision streaming queue.
struct VisionQueueItem: Identifiable, Sendable {
    enum Status: Equatable, Sendable {
        case queued
        case analyzing
        case ready
        case applying(String)
        case applied(String)
        case failed(String)
        /// The analysis is fine, but writing it to Flickr didn't work.
        case saveFailed(String)

        var isPending: Bool {
            if case .queued = self { return true }
            return false
        }

        var isFailed: Bool {
            switch self {
            case .failed, .saveFailed: return true
            default: return false
            }
        }

        var failureMessage: String? {
            switch self {
            case let .failed(message), let .saveFailed(message): return message
            default: return nil
            }
        }

        var isFinished: Bool {
            switch self {
            case .ready, .applied: return true
            default: return false
            }
        }
    }

    let id: String
    var photo: Photo
    var status: Status = .queued
    var appliedTitle = false
    var appliedDescription = false
    var appliedTags = false
    var autoApplyOverride: VisionAutoApplyOptions? = nil
    /// Analyze again even if a result is stored and "Skip cached" is on.
    var ignoresCachedResult = false
    var canApplyResult: Bool {
        if case .saveFailed = status { return true }
        return status.isFinished
    }

    /// What didn't reach Flickr, so a retry repeats only the write.
    var unsavedFields: VisionFieldSelection? = nil
}

/// Which parts of an analysis to write to Flickr.
struct VisionFieldSelection: Equatable, Sendable {
    var options: VisionAutoApplyOptions
    var overwriteDescription = false

    var isEmpty: Bool { !options.isAnyEnabled }

    func adding(_ other: VisionFieldSelection) -> VisionFieldSelection {
        VisionFieldSelection(
            options: VisionAutoApplyOptions(
                applyTitle: options.applyTitle || other.options.applyTitle,
                fillEmptyDescription: options.fillEmptyDescription || other.options.fillEmptyDescription,
                mergeTags: options.mergeTags || other.options.mergeTags
            ),
            overwriteDescription: overwriteDescription || other.overwriteDescription
        )
    }

    func removing(_ other: VisionFieldSelection) -> VisionFieldSelection {
        let keepsDescription = options.fillEmptyDescription && !other.options.fillEmptyDescription
        return VisionFieldSelection(
            options: VisionAutoApplyOptions(
                applyTitle: options.applyTitle && !other.options.applyTitle,
                fillEmptyDescription: keepsDescription,
                mergeTags: options.mergeTags && !other.options.mergeTags
            ),
            overwriteDescription: keepsDescription && overwriteDescription
        )
    }
}

/// Optional hands-free actions applied to Flickr automatically as each photo finishes analysis.
struct VisionAutoApplyOptions: Equatable, Sendable {
    var applyTitle = false
    var fillEmptyDescription = false
    var mergeTags = false

    var isAnyEnabled: Bool {
        applyTitle || fillEmptyDescription || mergeTags
    }
}

/// Continuous, pausable, non-blocking AI Vision processing queue integrated into the main window.
///
/// Users can enqueue any number of photos (10 or 5,000), stream through them continuously
/// without artificial chunk limits, pause/resume at any moment, follow live per-photo status,
/// and optionally auto-apply titles, empty descriptions, and tags as each photo finishes.
@MainActor
@Observable
final class VisionQueue {
    var items: [VisionQueueItem] = []
    var isRunning = false { didSet { updateSleepAssertion() } }
    var isPaused = false { didSet { updateSleepAssertion() } }
    var autoApply = VisionAutoApplyOptions()
    var skipAlreadyAnalyzed = true

    /// Live status banner shown directly inside the AI Queue workspace (never hidden behind a dialog).
    var lastActionMessage: String?
    var lastActionIsError = false
    var bulkApplyProgress: Double?
    var bulkApplyLabel: String?
    private(set) var isBulkApplying = false { didSet { updateSleepAssertion() } }

    /// O(1) incrementally maintained counters eliminating linear filter scans during SwiftUI renders.
    private(set) var queuedCount = 0
    private(set) var activeCount = 0
    private(set) var readyCount = 0
    private(set) var appliedCount = 0
    private(set) var failedCount = 0
    private(set) var saveFailedCount = 0
    /// Estimated cost of the requests made since the queue was last cleared. Stored results add nothing.
    private(set) var totalSpentCost: Double = 0
    /// The settings the current run started with. Changes in Settings apply to the next run, so queued
    /// photos can't end up with a provider nobody chose for them.
    private(set) var runSettings: VisionSettings?
    /// Queued photos that the current run leaves alone, because what the user agreed to when starting it
    /// didn't include them: those queued already, and those added later if the run sends them off this Mac
    /// or saves results to Flickr by itself.
    private(set) var heldPhotoIDs: Set<String> = []
    /// Stopped, but still waiting for answers to requests that were already sent.
    @ObservationIgnored private var isFinishingAfterStop = false

    /// Internal non-observable bookkeeping for O(1) lookup, cancellation, and pause/resume.
    @ObservationIgnored private var indexByID: [String: Int] = [:]
    @ObservationIgnored private var activePhotoIDs: [String] = []
    @ObservationIgnored private var sleepAssertion: (any NSObjectProtocol)?
    @ObservationIgnored private var nextQueuedSearchCursor = 0
    @ObservationIgnored private var completedDurations: [Double] = []
    @ObservationIgnored private var currentConcurrency = 1
    @ObservationIgnored private var interRequestDelaySeconds: Double = 0
    @ObservationIgnored private var consecutiveRateLimitErrors = 0
    @ObservationIgnored private var lastFailure: (message: String, count: Int) = ("", 0)
    @ObservationIgnored private var runSucceeded = 0
    @ObservationIgnored private var runFailed = 0
    /// Replaced by tests.
    @ObservationIgnored var analyzePhoto: @Sendable (Photo, VisionExecutionContext) async -> VisionResult = {
        await VisionRunner.analyze(photo: $0, context: $1)
    }
    @ObservationIgnored private var prefetchedPhotoIDs: Set<String> = []
    @ObservationIgnored private var runGeneration: UInt64 = 0
    @ObservationIgnored private var workerTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var bulkApplyTask: Task<Void, Never>?
    @ObservationIgnored private var pauseContinuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private weak var activeModel: AppModel?

    var totalCount: Int { items.count }

    var completedCount: Int { readyCount + appliedCount }

    var progressFraction: Double {
        guard !items.isEmpty else { return 0 }
        return Double(completedCount + failedCount + saveFailedCount) / Double(items.count)
    }

    var currentPhotoTitle: String? {
        guard let photoID = activePhotoIDs.first,
              let idx = indexByID[photoID],
              items.indices.contains(idx) else { return nil }
        let photo = items[idx].photo
        return photo.title.isEmpty ? "Untitled (\(photo.id))" : photo.title
    }

    var estimatedRemainingLabel: String? {
        guard isRunning, !isPaused, !completedDurations.isEmpty else { return nil }
        let remaining = max(0, queuedCount - heldPhotoIDs.count) + activeCount
        guard remaining > 0 else { return nil }
        let avg = completedDurations.reduce(0, +) / Double(completedDurations.count)
        let effectiveRate = max(1.0, Double(currentConcurrency))
        let pacingOverhead = interRequestDelaySeconds * Double(remaining)
        let seconds = Int(((avg * Double(remaining)) / effectiveRate + pacingOverhead).rounded())
        if seconds < 60 { return "~\(max(1, seconds))s left" }
        let minutes = seconds / 60
        let remSec = seconds % 60
        return remSec > 0 ? "~\(minutes)m \(remSec)s left" : "~\(minutes)m left"
    }

    /// Appends photos to the queue without duplicating photos already queued.
    /// - Parameter joinsRun: the user agreed to analyze these photos, so a run in progress may take them.
    /// Returns how many new items were added.
    @discardableResult
    func enqueue(
        _ photos: [Photo],
        existingResults: [String: VisionResult],
        autoApplyOverride: VisionAutoApplyOptions? = nil,
        joinsRun: Bool = false
    ) -> Int {
        var added = 0
        let holds = !joinsRun && isRunning
            && (runSettings?.sendsPhotosOffDevice == true || (autoApplyOverride ?? autoApply).isAnyEnabled)
        var held: Set<String> = []
        items.reserveCapacity(items.count + photos.count)
        for photo in photos where indexByID[photo.id] == nil {
            let existing = existingResults[photo.id]
            let hasCached = existing?.analysis != nil
            let initialStatus: VisionQueueItem.Status = (skipAlreadyAnalyzed && hasCached) ? .ready : .queued
            let newIndex = items.count
            items.append(
                VisionQueueItem(
                    id: photo.id,
                    photo: photo,
                    status: initialStatus,
                    autoApplyOverride: autoApplyOverride
                )
            )
            indexByID[photo.id] = newIndex
            adjustCounters(for: initialStatus, photoID: photo.id, delta: +1)
            if holds, initialStatus == .queued { held.insert(photo.id) }
            added += 1
        }
        if !held.isEmpty { heldPhotoIDs.formUnion(held) }
        if added > 0 {
            let note = held.isEmpty ? "" : " Add \(held.count == 1 ? "it" : "them") to this run, or start again when it finishes."
            setActionStatus("Queued \(added.formatted()) photo\(added == 1 ? "" : "s").\(note)", isError: false)
        }
        return added
    }

    /// Lets the current run take photos that were added after it started.
    func addToRun(_ photoIDs: Set<String>) {
        guard isRunning else {
            setActionStatus("The run finished before the photos were added. Start the queue to analyze them.", isError: false)
            return
        }
        heldPhotoIDs.subtract(photoIDs)
        nextQueuedSearchCursor = 0
    }

    func removeItem(id: String) {
        guard let idx = indexByID[id] else { return }
        items.remove(at: idx)
        prefetchedPhotoIDs.remove(id)
        heldPhotoIDs.remove(id)
        rebuildIndexAndCounters()
    }

    func removeItems(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let originalCount = items.count
        items.removeAll { ids.contains($0.id) }
        guard items.count != originalCount else { return }
        for id in ids {
            prefetchedPhotoIDs.remove(id)
        }
        heldPhotoIDs.subtract(ids)
        rebuildIndexAndCounters()
    }

    func clearCompleted() {
        let originalCount = items.count
        items.removeAll { item in
            if item.status.isFinished {
                prefetchedPhotoIDs.remove(item.id)
                return true
            }
            return false
        }
        guard items.count != originalCount else { return }
        rebuildIndexAndCounters()
    }

    func clearAll() {
        stop()
        if isBulkApplying {
            stopBulkApply()
        }
        items.removeAll()
        indexByID.removeAll()
        activePhotoIDs.removeAll()
        queuedCount = 0
        activeCount = 0
        readyCount = 0
        appliedCount = 0
        failedCount = 0
        saveFailedCount = 0
        totalSpentCost = 0
        nextQueuedSearchCursor = 0
        completedDurations.removeAll()
        prefetchedPhotoIDs.removeAll()
        lastActionMessage = nil
    }

    func requeueFailed() {
        var count = 0
        for index in items.indices {
            guard case .failed = items[index].status else { continue }
            prefetchedPhotoIDs.remove(items[index].id)
            setStatus(.queued, forIndex: index)
            count += 1
        }
        if count > 0 {
            setActionStatus("Re-queued \(count) failed photo\(count == 1 ? "" : "s").", isError: false)
        }
    }

    /// Queues a finished item for a new analysis, replacing the stored one when it succeeds.
    private func requeueForReanalysis(at index: Int) {
        prefetchedPhotoIDs.remove(items[index].id)
        setStatus(.queued, forIndex: index)
        items[index].ignoresCachedResult = true
        items[index].appliedTitle = false
        items[index].appliedDescription = false
        items[index].appliedTags = false
    }

    /// Repeats the Flickr writes that failed. The analyses themselves are kept.
    func retryFailedSaves(model: AppModel) async {
        let targets = items.compactMap { item -> ApplyTarget? in
            guard case .saveFailed = item.status,
                  let fields = item.unsavedFields,
                  let result = model.visionResults[item.id], result.analysis != nil else { return nil }
            return ApplyTarget(id: item.id, result: result, fields: fields)
        }
        await applyInBulk(targets, label: "Retrying saves", model: model)
    }

    /// Counts ready/applied items whose cached analysis came from a different AI model than the currently selected one.
    func staleModelCount(currentModelID: String, existingResults: [String: VisionResult]) -> Int {
        itemsFromOtherModels(currentModelID: currentModelID, existingResults: existingResults).count
    }

    func itemsFromOtherModels(
        currentModelID: String,
        existingResults: [String: VisionResult]
    ) -> [VisionQueueItem] {
        guard completedCount > 0 else { return [] }
        return items.filter { item in
            guard item.status.isFinished,
                  let existing = existingResults[item.id],
                  existing.analysis != nil,
                  !existing.model.isEmpty else { return false }
            return existing.model != currentModelID
        }
    }

    /// Re-queues only finished items analyzed by an older/different model (e.g. upgrading from Apple On-Device to Helium).
    @discardableResult
    func requeueDifferentModel(currentModelID: String, existingResults: [String: VisionResult]) -> Int {
        var count = 0
        for item in itemsFromOtherModels(currentModelID: currentModelID, existingResults: existingResults) {
            guard let index = indexByID[item.id] else { continue }
            requeueForReanalysis(at: index)
            count += 1
        }
        if count > 0 {
            setActionStatus("Re-queued \(count.formatted()) photo\(count == 1 ? "" : "s") to re-analyze with \(currentModelID).", isError: false)
        }
        return count
    }

    /// - Parameter chosen: the photos the user agreed to analyze. Anything else in the queue waits.
    func start(using model: AppModel, only chosen: Set<String>? = nil) {
        guard !isRunning else {
            if isPaused {
                resume()
                setActionStatus("Queue resumed.", isError: false)
            }
            return
        }
        guard model.canRunVision else {
            setActionStatus(model.visionUnavailableReason ?? "Configure an AI Vision provider first.", isError: true)
            return
        }
        guard !model.visionSettings.needsPhotoConsent else {
            setActionStatus(VisionRunner.consentMissingMessage(model.visionSettings), isError: true)
            return
        }

        // If the user turned off skipAlreadyAnalyzed and has only ready items, allow re-running them.
        if !skipAlreadyAnalyzed && queuedCount == 0 && readyCount > 0 {
            for idx in items.indices where items[idx].status == .ready {
                requeueForReanalysis(at: idx)
            }
        }

        let held = chosen.map { chosen in
            Set(items.lazy.filter { $0.status.isPending && !chosen.contains($0.id) }.map(\.id))
        } ?? []
        let runCount = queuedCount - held.count
        guard runCount > 0 else {
            setActionStatus("No pending photos in the queue.", isError: false)
            return
        }

        runGeneration &+= 1
        let generation = runGeneration
        activeModel = model
        let settings = model.visionSettings
        runSettings = settings
        runSucceeded = 0
        runFailed = 0
        lastFailure = ("", 0)
        isRunning = true
        isPaused = false
        isFinishingAfterStop = false
        heldPhotoIDs = held
        completedDurations.removeAll()
        nextQueuedSearchCursor = 0
        setActionStatus("Streaming \(runCount.formatted()) photo\(runCount == 1 ? "" : "s") with \(settings.activeSummaryLabel)…", isError: false)

        workerTask = Task { [weak self, weak model] in
            guard let self, let model else { return }
            await self.runLoop(model: model, settings: settings, generation: generation)
        }
    }

    func togglePause() {
        guard isRunning else { return }
        if isPaused {
            resume()
        } else {
            isPaused = true
        }
        if isPaused, let model = activeModel {
            Task { @MainActor in
                await model.flushPendingVisionPersistence()
            }
        }
        setActionStatus(isPaused ? "Queue paused." : "Queue resumed.", isError: false)
    }

    /// Continues at full speed; if the provider is still limiting requests, the queue slows down again.
    private func resume() {
        isPaused = false
        consecutiveRateLimitErrors = 0
        lastFailure = ("", 0)
        interRequestDelaySeconds = 0
        currentConcurrency = Self.concurrency(for: runSettings?.provider ?? .appleOnDevice)
        resumeIfPaused()
    }

    private static func concurrency(for provider: VisionProvider) -> Int {
        switch provider {
        case .appleOnDevice, .localServer: return 1
        case .gemini: return 2
        case .applePrivateCloud, .claude: return 3
        }
    }

    func stop() {
        runGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        isRunning = false
        isPaused = false
        runSettings = nil
        heldPhotoIDs.removeAll()
        resumeIfPaused()
        var finishing = 0
        for idx in items.indices {
            if case .analyzing = items[idx].status {
                // Its task settles the status: `ready` if the answer still comes, `queued` if it wasn't sent.
                finishing += 1
            } else if case .applying = items[idx].status {
                let summary = appliedSummary(for: items[idx])
                setStatus(summary.isEmpty ? .ready : .applied(summary), forIndex: idx)
            }
        }
        if finishing > 0 {
            isFinishingAfterStop = true
            setActionStatus(
                "Stopping. \(finishing) photo\(finishing == 1 ? "" : "s") already sent will finish first.",
                isError: false
            )
        }
        if let model = activeModel {
            activeModel = nil
            Task { @MainActor in
                await model.flushPendingVisionPersistence()
            }
        }
    }

    func stopBulkApply() {
        let wasBulkApplying = isBulkApplying || bulkApplyTask != nil
        bulkApplyTask?.cancel()
        bulkApplyTask = nil
        isBulkApplying = false
        bulkApplyLabel = nil
        bulkApplyProgress = nil
        if wasBulkApplying {
            setActionStatus("Stopped bulk apply.", isError: false)
        }
    }

    func setActionStatus(_ message: String, isError: Bool) {
        lastActionMessage = message
        lastActionIsError = isError
    }

    // MARK: - Internal Indexing & Counter Maintenance

    private func setStatus(_ newStatus: VisionQueueItem.Status, forID photoID: String) {
        guard let idx = indexByID[photoID] else { return }
        setStatus(newStatus, forIndex: idx)
    }

    private func setStatus(_ newStatus: VisionQueueItem.Status, forIndex idx: Int) {
        guard items.indices.contains(idx) else { return }
        let oldStatus = items[idx].status
        guard oldStatus != newStatus else { return }
        let photoID = items[idx].id
        adjustCounters(for: oldStatus, photoID: photoID, delta: -1)
        items[idx].status = newStatus
        adjustCounters(for: newStatus, photoID: photoID, delta: +1)
        if case .queued = newStatus {
            nextQueuedSearchCursor = min(nextQueuedSearchCursor, idx)
        }
    }

    private func adjustCounters(for status: VisionQueueItem.Status, photoID: String, delta: Int) {
        switch status {
        case .queued:
            queuedCount += delta
        case .analyzing, .applying:
            activeCount += delta
            if delta > 0 {
                if !activePhotoIDs.contains(photoID) {
                    activePhotoIDs.append(photoID)
                }
            } else {
                activePhotoIDs.removeAll { $0 == photoID }
            }
        case .ready:
            readyCount += delta
        case .applied:
            appliedCount += delta
        case .failed:
            failedCount += delta
        case .saveFailed:
            saveFailedCount += delta
        }
    }

    private func rebuildIndexAndCounters() {
        indexByID.removeAll(keepingCapacity: true)
        indexByID.reserveCapacity(items.count)
        activePhotoIDs.removeAll(keepingCapacity: true)

        var queued = 0
        var active = 0
        var ready = 0
        var applied = 0
        var failed = 0
        var saveFailed = 0

        for (idx, item) in items.enumerated() {
            indexByID[item.id] = idx
            switch item.status {
            case .queued:
                queued += 1
            case .analyzing, .applying:
                active += 1
                activePhotoIDs.append(item.id)
            case .ready:
                ready += 1
            case .applied:
                applied += 1
            case .failed:
                failed += 1
            case .saveFailed:
                saveFailed += 1
            }
        }

        queuedCount = queued
        activeCount = active
        readyCount = ready
        appliedCount = applied
        failedCount = failed
        saveFailedCount = saveFailed
        nextQueuedSearchCursor = 0
    }

    private func effectiveAutoApplyOptions(forID photoID: String) -> VisionAutoApplyOptions {
        guard let idx = indexByID[photoID], items.indices.contains(idx) else { return autoApply }
        return items[idx].autoApplyOverride ?? autoApply
    }

    private func appliedSummary(for item: VisionQueueItem) -> String {
        var badges: [String] = []
        if item.appliedTitle { badges.append("Title") }
        if item.appliedDescription { badges.append("Desc") }
        if item.appliedTags { badges.append("Tags") }
        return badges.joined(separator: " · ")
    }

    private func isRunnable(_ item: VisionQueueItem) -> Bool {
        item.status == .queued && !heldPhotoIDs.contains(item.id)
    }

    private func nextQueuedPhotoID() -> String? {
        guard queuedCount > 0, !items.isEmpty else { return nil }
        if nextQueuedSearchCursor >= items.count {
            nextQueuedSearchCursor = 0
        }
        for idx in nextQueuedSearchCursor..<items.count {
            if isRunnable(items[idx]) {
                nextQueuedSearchCursor = idx + 1
                return items[idx].id
            }
        }
        for idx in 0..<min(nextQueuedSearchCursor, items.count) {
            if isRunnable(items[idx]) {
                nextQueuedSearchCursor = idx + 1
                return items[idx].id
            }
        }
        return nil
    }

    private func resumeIfPaused() {
        if let continuation = pauseContinuation {
            pauseContinuation = nil
            continuation.resume()
        }
    }

    private func waitWhilePaused() async {
        while isPaused && !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if !isPaused || Task.isCancelled {
                        continuation.resume()
                    } else {
                        self.pauseContinuation = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeIfPaused()
                }
            }
        }
    }

    // MARK: - Continuous Streaming Worker

    private func runLoop(model: AppModel, settings: VisionSettings, generation: UInt64) async {
        defer {
            if runGeneration == generation {
                isRunning = false
                isPaused = false
                workerTask = nil
                prefetchTask?.cancel()
                prefetchTask = nil
                activeModel = nil
                runSettings = nil
                heldPhotoIDs.removeAll()
            }
            resumeIfPaused()
            prefetchedPhotoIDs.removeAll()
        }

        let analyzePhoto = self.analyzePhoto
        let account = model.accountGeneration
        currentConcurrency = Self.concurrency(for: settings.provider)
        interRequestDelaySeconds = 0
        consecutiveRateLimitErrors = 0
        prefetchedPhotoIDs.removeAll()

        await withTaskGroup(of: Void.self) { group in
            var activeWorkers = 0

            while !Task.isCancelled && runGeneration == generation {
                // Respect Pause without polling or tearing down the queue.
                if isPaused {
                    await model.flushPendingVisionPersistence()
                    await waitWhilePaused()
                    continue
                }
                guard !Task.isCancelled && runGeneration == generation else { break }

                // Fill available concurrency slots from the live queue (picks up newly appended photos too!).
                while activeWorkers < currentConcurrency,
                      !isPaused,
                      !Task.isCancelled,
                      runGeneration == generation,
                      let photoID = nextQueuedPhotoID() {
                    // Skip cached if requested and already present; dispatch auto-apply concurrently in the TaskGroup.
                    if skipAlreadyAnalyzed,
                       let idx = indexByID[photoID], !items[idx].ignoresCachedResult,
                       let cached = model.visionResults[photoID], cached.analysis != nil {
                        setStatus(.ready, forID: photoID)
                        runSucceeded += 1
                        let effectiveOpts = effectiveAutoApplyOptions(forID: photoID)
                        if effectiveOpts.isAnyEnabled && model.canWrite {
                            activeWorkers += 1
                            group.addTask { [weak self, weak model] in
                                guard let self, let model, !Task.isCancelled else { return }
                                await self.applySelectedFields(
                                    for: photoID,
                                    result: cached,
                                    options: effectiveOpts,
                                    waits: true,
                                    model: model
                                )
                            }
                        }
                        continue
                    }

                    // Gentle pacing after a rate limit so we stay under per-minute quotas.
                    if interRequestDelaySeconds > 0 {
                        try? await Task.sleep(for: .seconds(interRequestDelaySeconds))
                        if Task.isCancelled || isPaused || runGeneration != generation { break }
                    }

                    let exec = await model.makeVisionExecutionContext(for: settings)
                    guard !Task.isCancelled, !isPaused, isRunning, runGeneration == generation else { break }

                    // Re-resolve photoID AFTER every suspension point (queue items may have changed).
                    guard let idx = indexByID[photoID],
                          items.indices.contains(idx),
                          items[idx].status == .queued else {
                        continue
                    }
                    let photo = items[idx].photo
                    setStatus(.analyzing, forIndex: idx)
                    activeWorkers += 1

                    group.addTask { [weak self, weak model] in
                        let start = CFAbsoluteTimeGetCurrent()
                        let result = await analyzePhoto(photo, exec)
                        let elapsed = CFAbsoluteTimeGetCurrent() - start

                        let autoApplyPlan: VisionAutoApplyOptions? = await MainActor.run {
                            guard let self, let model, model.accountGeneration == account else { return nil }
                            // An answer that arrives after stopping is kept, because it has been paid for.
                            let isCurrentRun = !Task.isCancelled && self.isRunning && self.runGeneration == generation
                            if !VisionRunner.isCancellationResult(result) {
                                model.recordVisionResult(result)
                            }
                            guard isCurrentRun else {
                                self.settleAfterStop(photoID: photoID, result: result)
                                return nil
                            }
                            guard !VisionRunner.isCancellationResult(result) else { return nil }
                            if result.analysis != nil {
                                self.recordDuration(elapsed)
                            }
                            self.handleAnalysisFinished(photoID: photoID, result: result)

                            guard result.analysis != nil, model.canWrite else { return nil }
                            let opts = self.effectiveAutoApplyOptions(forID: photoID)
                            return opts.isAnyEnabled ? opts : nil
                        }

                        if let self, let model, let opts = autoApplyPlan, !Task.isCancelled {
                            await self.applySelectedFields(
                                for: photoID,
                                result: result,
                                options: opts,
                                waits: true,
                                model: model
                            )
                        }
                    }
                }

                // Warm the disk cache for upcoming queued photos strictly AFTER all active slots
                // have been marked `.analyzing` so we never prefetch items already in the current batch.
                if !isPaused && !Task.isCancelled && runGeneration == generation {
                    prefetchUpcomingPhotos(count: max(2, currentConcurrency), generation: generation)
                }

                if activeWorkers == 0 {
                    if isPaused && !Task.isCancelled && runGeneration == generation {
                        continue
                    }
                    if queuedCount > 0, items.contains(where: isRunnable), !Task.isCancelled, runGeneration == generation {
                        continue
                    }
                    // Nothing running and nothing queued — queue drained!
                    break
                }

                await group.next()
                activeWorkers -= 1
            }

            group.cancelAll()
        }

        if Task.isCancelled {
            Task { @MainActor in
                await model.flushPendingVisionPersistence()
            }
        } else {
            await model.flushPendingVisionPersistence()
            if runGeneration == generation {
                let done = runSucceeded
                let failed = runFailed
                let waiting = heldPhotoIDs.count
                let note = waiting == 0 ? "" : " \(waiting.formatted()) more \(waiting == 1 ? "is" : "are") waiting in the queue."
                let msg = (failed == 0
                    ? "Finished queue: \(done.formatted()) photo\(done == 1 ? "" : "s") processed."
                    : "Finished queue: \(done.formatted()) succeeded, \(failed.formatted()) failed.") + note
                setActionStatus(msg, isError: failed > 0)
                model.report(msg, kind: failed == 0 ? .success : .failure)
            }
        }
    }

    /// Prefetches upcoming `.queued` photos in a tracked background task cancelled by `stop()` / `clearAll()`.
    /// Because callers invoke this after filling `currentConcurrency` slots (marking them `.analyzing`),
    /// it strictly prefetches items ahead of the current batch.
    private func prefetchUpcomingPhotos(count: Int, generation: UInt64) {
        guard queuedCount > 0, prefetchTask == nil, count > 0 else { return }

        var urls: [URL] = []
        urls.reserveCapacity(count)

        let start = min(nextQueuedSearchCursor, items.count)
        for idx in start..<items.count where urls.count < count {
            let candidate = items[idx]
            guard isRunnable(candidate),
                  prefetchedPhotoIDs.insert(candidate.id).inserted,
                  let url = candidate.photo.url(size: .large) ?? candidate.photo.url(size: .medium) else {
                continue
            }
            urls.append(url)
        }
        if urls.count < count && start > 0 {
            for idx in 0..<start where urls.count < count {
                let candidate = items[idx]
                guard isRunnable(candidate),
                      prefetchedPhotoIDs.insert(candidate.id).inserted,
                      let url = candidate.photo.url(size: .large) ?? candidate.photo.url(size: .medium) else {
                    continue
                }
                urls.append(url)
            }
        }

        guard !urls.isEmpty else { return }
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.runGeneration == generation else { return }
                    self.prefetchTask = nil
                }
            }
            for url in urls {
                if Task.isCancelled { break }
                _ = try? await ImageStore.shared.data(for: url)
            }
        }
    }

    private func recordDuration(_ seconds: Double) {
        completedDurations.append(seconds)
        if completedDurations.count > 20 {
            completedDurations.removeFirst()
        }
    }

    private func addCost(of result: VisionResult) {
        totalSpentCost += VisionPricing.cost(
            model: result.model,
            input: result.inputTokens,
            output: result.outputTokens
        )
    }

    /// Updates a photo whose run was stopped while it was being analyzed.
    private func settleAfterStop(photoID: String, result: VisionResult) {
        addCost(of: result)
        if let idx = indexByID[photoID], items.indices.contains(idx), items[idx].status == .analyzing {
            if VisionRunner.isCancellationResult(result) {
                setStatus(.queued, forIndex: idx)
            } else if let error = result.error {
                setStatus(.failed(error), forIndex: idx)
            } else {
                items[idx].ignoresCachedResult = false
                setStatus(.ready, forIndex: idx)
            }
        }
        if isFinishingAfterStop, !items.contains(where: { $0.status == .analyzing }) {
            isFinishingAfterStop = false
            setActionStatus("Queue stopped.", isError: false)
        }
    }

    private func handleAnalysisFinished(photoID: String, result: VisionResult) {
        addCost(of: result)
        guard let idx = indexByID[photoID], items.indices.contains(idx) else { return }
        if let error = result.error {
            runFailed += 1
            setStatus(.failed(error), forIndex: idx)
            handleErrorCircuitBreaker(error, stopsRun: result.stopsRun)
        } else {
            runSucceeded += 1
            items[idx].ignoresCachedResult = false
            setStatus(.ready, forIndex: idx)
            consecutiveRateLimitErrors = 0
            lastFailure = ("", 0)
        }
    }

    /// A long run shouldn't stall because the Mac went to sleep, but a paused one can wait for its owner.
    private func updateSleepAssertion() {
        let isWorking = (isRunning && !isPaused) || isBulkApplying
        if isWorking, sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Working through the AI queue")
        } else if !isWorking, let assertion = sleepAssertion {
            ProcessInfo.processInfo.endActivity(assertion)
            sleepAssertion = nil
        }
    }

    /// Slows down on rate limits, and pauses instead of failing every queued photo when the problem
    /// is the provider or the connection rather than the photo.
    private func handleErrorCircuitBreaker(_ error: String, stopsRun: Bool) {
        lastFailure = lastFailure.message == error ? (error, lastFailure.count + 1) : (error, 1)
        if stopsRun || lastFailure.count >= 5 {
            isPaused = true
            setActionStatus("Queue paused: \(error)", isError: true)
            return
        }

        let lower = error.lowercased()
        let isRateLimit = lower.contains("provider error 429")
            || lower.contains("rate limit")
            || lower.contains("quota")
        if isRateLimit {
            consecutiveRateLimitErrors += 1
            currentConcurrency = 1
            interRequestDelaySeconds = max(interRequestDelaySeconds, 2.5)
            if consecutiveRateLimitErrors >= 3 {
                isPaused = true
                setActionStatus(
                    "Queue paused after 3 rate-limit errors in a row. Wait a minute and click Resume, or stop, pick another model in Settings → AI, and start again.",
                    isError: true
                )
            } else {
                setActionStatus("Rate limit hit — slowed queue to 1 at a time with pacing.", isError: true)
            }
        }
    }

    // MARK: - Inline Per-Photo & Bulk Flickr Writes (Visible Live Feedback!)

    func applySingle(
        photoID: String,
        applyTitle: Bool = false,
        applyDescription: Bool = false,
        overwriteDescription: Bool = true,
        mergeTags: Bool = false,
        model: AppModel
    ) async {
        guard model.canWrite else {
            setActionStatus("Reconnect with write access in Settings to save changes to Flickr.", isError: true)
            return
        }
        guard let result = model.visionResults[photoID], result.analysis != nil else { return }
        let opts = VisionAutoApplyOptions(
            applyTitle: applyTitle,
            fillEmptyDescription: applyDescription,
            mergeTags: mergeTags
        )
        let outcome = await applySelectedFields(
            for: photoID,
            result: result,
            options: opts,
            overwriteDescription: overwriteDescription,
            model: model
        )
        if outcome == .skipped {
            setActionStatus("Nothing to change: Flickr already has this, or a description you wrote.", isError: false)
        }
    }

    /// Photos whose results can be applied to Flickr, including those whose last save failed.
    var applicablePhotoIDs: Set<String> {
        Set(items.lazy.filter(\.canApplyResult).map(\.id))
    }

    var applicableCount: Int { completedCount + saveFailedCount }

    /// - Parameter photoIDs: the photos the user agreed to change. The queue may have more by now.
    func applyBulkToReady(
        _ photoIDs: Set<String>,
        applyTitle: Bool = false,
        applyDescription: Bool = false,
        overwriteDescription: Bool = false,
        mergeTags: Bool = false,
        model: AppModel
    ) async {
        let label: String
        if applyTitle && applyDescription && mergeTags {
            label = "Applying titles, descriptions & tags"
        } else if applyTitle {
            label = "Applying titles"
        } else if applyDescription {
            label = overwriteDescription ? "Replacing descriptions" : "Filling empty descriptions"
        } else {
            label = "Merging tags"
        }

        let fields = VisionFieldSelection(
            options: VisionAutoApplyOptions(
                applyTitle: applyTitle,
                fillEmptyDescription: applyDescription,
                mergeTags: mergeTags
            ),
            overwriteDescription: overwriteDescription
        )
        let targets = items.compactMap { item -> ApplyTarget? in
            guard photoIDs.contains(item.id), item.canApplyResult,
                  let result = model.visionResults[item.id], result.analysis != nil else { return nil }
            return ApplyTarget(id: item.id, result: result, fields: fields)
        }
        await applyInBulk(targets, label: label, model: model)
    }

    private struct ApplyTarget: Sendable {
        let id: String
        let result: VisionResult
        let fields: VisionFieldSelection
    }

    private func applyInBulk(_ targets: [ApplyTarget], label: String, model: AppModel) async {
        guard !isBulkApplying else { return }
        guard model.canWrite else {
            setActionStatus("Reconnect with write access in Settings to save changes to Flickr.", isError: true)
            return
        }
        guard !targets.isEmpty else {
            setActionStatus("No analyzed photos ready to apply.", isError: false)
            return
        }

        isBulkApplying = true
        bulkApplyLabel = "\(label) (\(targets.count))…"
        bulkApplyProgress = 0

        let task = Task { [weak self, weak model] in
            guard let self, let model else { return }
            await self.runBulkApply(
                targets: targets,
                label: label,
                model: model
            )
        }
        bulkApplyTask = task

        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        if bulkApplyTask == task {
            bulkApplyTask = nil
            isBulkApplying = false
            bulkApplyLabel = nil
            bulkApplyProgress = nil
        }
    }

    private func runBulkApply(
        targets: [ApplyTarget],
        label: String,
        model: AppModel
    ) async {
        if targets.count > 1, let plain = bulkApplyLabel {
            // Titles and descriptions are read before they are written.
            let calls = targets.reduce(0) { sum, target in
                let options = target.fields.options
                return sum + (options.applyTitle || options.fillEmptyDescription ? 2 : 0) + (options.mergeTags ? 1 : 0)
            }
            let explained = await AppModel.label(plain, forCalls: calls, client: model.client)
            guard !Task.isCancelled else { return }
            bulkApplyLabel = explained
        }

        var updated = 0
        var skipped = 0
        var failed = 0
        var lastProgressTick = ContinuousClock.now

        _ = await runConcurrent(targets, maxConcurrent: 3) { target -> ApplyOutcome in
            guard !Task.isCancelled else { return .cancelled }
            return await self.applySelectedFields(
                for: target.id,
                result: target.result,
                options: target.fields.options,
                overwriteDescription: target.fields.overwriteDescription,
                waits: targets.count > 1,
                model: model
            )
        } onResult: { outcome, done, total in
            switch outcome {
            case .updated: updated += 1
            case .skipped: skipped += 1
            case .failed: failed += 1
            case .cancelled: break
            }

            let now = ContinuousClock.now
            if done == total || now - lastProgressTick >= .milliseconds(83) {
                lastProgressTick = now
                self.bulkApplyProgress = Double(done) / Double(max(1, total))
            }
        }

        await model.refreshLocalTagCountsPublic()

        if Task.isCancelled {
            let summary = updated > 0
                ? "Stopped bulk apply after updating \(updated.formatted()) photo\(updated == 1 ? "" : "s")."
                : "Stopped bulk apply."
            setActionStatus(summary, isError: false)
            return
        }

        let summary: String
        if failed == 0 {
            let skipNote = skipped > 0 ? " (\(skipped) unchanged)" : ""
            summary = "\(label): updated \(updated.formatted()) photo\(updated == 1 ? "" : "s")\(skipNote)."
        } else {
            summary = "\(label): updated \(updated.formatted()), \(failed.formatted()) failed."
        }
        setActionStatus(summary, isError: failed > 0)
        model.report(summary, kind: failed == 0 ? .success : .failure)
    }

    private enum ApplyOutcome: Sendable {
        case updated
        case skipped
        case failed
        case cancelled
    }

    /// - Parameter waits: whether this is part of a job over many photos, which has to go slowly with the
    ///   key that everyone shares.
    @discardableResult
    private func applySelectedFields(
        for photoID: String,
        result: VisionResult,
        options: VisionAutoApplyOptions,
        overwriteDescription: Bool = false,
        waits: Bool = false,
        model: AppModel
    ) async -> ApplyOutcome {
        guard model.canWrite, let flickr = model.client, let rawAnalysis = result.analysis else {
            return .skipped
        }
        guard indexByID[photoID] != nil else { return .skipped }
        let analysis = rawAnalysis.sanitized()
        let requested = VisionFieldSelection(options: options, overwriteDescription: overwriteDescription)

        let coordinator = model.mutationCoordinator
        do {
            return try await flickr.inTurn(waits: waits) { client in
                try await coordinator.serialized(for: photoID) { [weak self, weak model] in
                    guard let self, let model else { return .cancelled }
                    try Task.checkCancellation()

                    let fallbackInfo: (
                        photo: Photo, previousStatus: VisionQueueItem.Status, unsaved: VisionFieldSelection
                    )? = await MainActor.run {
                        guard let idx = self.indexByID[photoID], self.items.indices.contains(idx) else {
                            return nil
                        }
                        let none = VisionFieldSelection(options: VisionAutoApplyOptions())
                        return (self.items[idx].photo, self.items[idx].status, self.items[idx].unsavedFields ?? none)
                    }
                    guard let fallbackInfo else { return .skipped }

                    let livePhoto = options.applyTitle || options.fillEmptyDescription
                        ? try await model.resolvePhotoForMetaWrite(for: photoID, client: client, fallback: fallbackInfo.photo)
                        : await model.authoritativePhoto(for: photoID, fallback: fallbackInfo.photo)
                    try Task.checkCancellation()

                    let nextTitle: String
                    let willChangeTitle: Bool
                    if options.applyTitle, !analysis.suggestedTitle.isEmpty, livePhoto.title != analysis.suggestedTitle {
                        nextTitle = analysis.suggestedTitle
                        willChangeTitle = true
                    } else {
                        nextTitle = livePhoto.title
                        willChangeTitle = false
                    }

                    let nextDesc: String
                    let willChangeDesc: Bool
                    if options.fillEmptyDescription, !analysis.summary.isEmpty {
                        let hasExisting = !livePhoto.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        if (overwriteDescription || !hasExisting) && livePhoto.description != analysis.summary {
                            nextDesc = analysis.summary
                            willChangeDesc = true
                        } else {
                            nextDesc = livePhoto.description
                            willChangeDesc = false
                        }
                    } else {
                        nextDesc = livePhoto.description
                        willChangeDesc = false
                    }

                    let nextTags: [String]?
                    if options.mergeTags, !analysis.suggestedTags.isEmpty {
                        nextTags = BulkMetadata.updatedTags(
                            existing: livePhoto.tags,
                            adding: analysis.suggestedTags,
                            removing: []
                        )
                    } else {
                        nextTags = nil
                    }

                    // What this write settles. Leaving a description alone doesn't settle an earlier request
                    // to replace it.
                    var settled = requested
                    if fallbackInfo.unsaved.overwriteDescription, nextDesc != analysis.summary {
                        settled.options.fillEmptyDescription = false
                    }

                    let willChangeMeta = willChangeTitle || willChangeDesc
                    let willChangeTags = nextTags != nil
                    guard willChangeMeta || willChangeTags else {
                        let remaining = fallbackInfo.unsaved.removing(settled)
                        guard case .saveFailed = fallbackInfo.previousStatus, remaining != fallbackInfo.unsaved else {
                            return .skipped
                        }
                        // The earlier save did reach Flickr, and only its reply was lost.
                        await MainActor.run {
                            model.applyPhotoUpdateFromQueue(livePhoto, changedMeta: true, changedTags: false)
                            guard let idx = self.indexByID[photoID], self.items.indices.contains(idx) else { return }
                            self.items[idx].photo = livePhoto
                            if options.applyTitle, livePhoto.title == analysis.suggestedTitle {
                                self.items[idx].appliedTitle = true
                            }
                            if options.fillEmptyDescription, livePhoto.description == analysis.summary {
                                self.items[idx].appliedDescription = true
                            }
                            self.items[idx].unsavedFields = remaining.isEmpty ? nil : remaining
                            let summary = self.appliedSummary(for: self.items[idx])
                            self.setStatus(
                                !remaining.isEmpty ? fallbackInfo.previousStatus : summary.isEmpty ? .ready : .applied(summary),
                                forIndex: idx
                            )
                        }
                        return .updated
                    }

                    await MainActor.run {
                        self.setStatus(.applying("Saving to Flickr…"), forID: photoID)
                    }

                    async let metaCall: Result<Bool, Error> = {
                        guard willChangeMeta else { return .success(false) }
                        do {
                            try await client.setMeta(photoID: photoID, title: nextTitle, description: nextDesc)
                            return .success(true)
                        } catch {
                            return .failure(error)
                        }
                    }()

                    async let tagsCall: Result<[String]?, Error> = {
                        guard let nextTags else { return .success(nil) }
                        do {
                            try await client.addTags(photoID: photoID, tags: analysis.suggestedTags)
                            return .success(nextTags)
                        } catch {
                            return .failure(error)
                        }
                    }()

                    let (metaOutcome, tagsOutcome) = await (metaCall, tagsCall)

                    let didUpdateMeta: Bool
                    let metaError: Error?
                    switch metaOutcome {
                    case let .success(updated):
                        didUpdateMeta = updated
                        metaError = nil
                    case let .failure(error):
                        didUpdateMeta = false
                        metaError = error
                    }

                    let appliedTagsList: [String]?
                    let tagsError: Error?
                    switch tagsOutcome {
                    case let .success(tags):
                        appliedTagsList = tags
                        tagsError = nil
                    case let .failure(error):
                        appliedTagsList = nil
                        tagsError = error
                    }
                    let didUpdateTags = appliedTagsList != nil

                    if didUpdateMeta || didUpdateTags {
                        var updatedPhoto = livePhoto
                        if didUpdateMeta {
                            updatedPhoto.title = nextTitle
                            updatedPhoto.description = nextDesc
                        }
                        if let appliedTagsList {
                            updatedPhoto.tags = appliedTagsList
                        }

                        let partialErrorDescription: String?
                        if let metaError {
                            partialErrorDescription = "Partially saved (metadata failed): \(HardenedSession.redactSensitiveText(metaError.localizedDescription))"
                        } else if let tagsError {
                            partialErrorDescription = "Partially saved (tags failed): \(HardenedSession.redactSensitiveText(tagsError.localizedDescription))"
                        } else {
                            partialErrorDescription = nil
                        }

                        await MainActor.run {
                            model.applyPhotoUpdateFromQueue(
                                updatedPhoto,
                                changedMeta: didUpdateMeta,
                                changedTags: didUpdateTags
                            )
                            guard let idx = self.indexByID[photoID], self.items.indices.contains(idx) else { return }
                            self.items[idx].photo = updatedPhoto
                            if didUpdateMeta && willChangeTitle { self.items[idx].appliedTitle = true }
                            if didUpdateMeta && willChangeDesc { self.items[idx].appliedDescription = true }
                            if didUpdateTags { self.items[idx].appliedTags = true }

                            var failed = requested
                            if metaError == nil {
                                failed.options.applyTitle = false
                                failed.options.fillEmptyDescription = false
                                failed.overwriteDescription = false
                            }
                            if tagsError == nil { failed.options.mergeTags = false }
                            // An earlier failure counts until that same field is saved.
                            let remaining = fallbackInfo.unsaved.removing(settled).adding(failed)
                            self.items[idx].unsavedFields = remaining.isEmpty ? nil : remaining
                            if let partialErrorDescription {
                                self.setStatus(.saveFailed(partialErrorDescription), forIndex: idx)
                            } else if !remaining.isEmpty {
                                self.setStatus(fallbackInfo.previousStatus, forIndex: idx)
                            } else {
                                self.setStatus(.applied(self.appliedSummary(for: self.items[idx])), forIndex: idx)
                            }
                        }

                        return partialErrorDescription == nil ? .updated : .failed
                    }

                    let firstError = metaError ?? tagsError
                    if firstError is CancellationError || Task.isCancelled {
                        await MainActor.run {
                            guard let idx = self.indexByID[photoID],
                                  self.items.indices.contains(idx),
                                  case .applying = self.items[idx].status else { return }
                            self.setStatus(fallbackInfo.previousStatus, forIndex: idx)
                        }
                        return .cancelled
                    }

                    let safeMessage = HardenedSession.redactSensitiveText(
                        firstError?.localizedDescription ?? "Unknown error"
                    )
                    await MainActor.run {
                        self.markSaveFailed(photoID, message: safeMessage, fields: requested)
                    }
                    return .failed
                }
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            let safeMessage = HardenedSession.redactSensitiveText(error.localizedDescription)
            markSaveFailed(photoID, message: safeMessage, fields: requested)
            return .failed
        }
    }

    private func markSaveFailed(_ photoID: String, message: String, fields: VisionFieldSelection) {
        guard let idx = indexByID[photoID], items.indices.contains(idx) else { return }
        items[idx].unsavedFields = items[idx].unsavedFields?.adding(fields) ?? fields
        setStatus(.saveFailed("Save failed: \(message)"), forIndex: idx)
    }
}
