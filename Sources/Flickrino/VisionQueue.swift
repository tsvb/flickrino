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

        var isPending: Bool {
            if case .queued = self { return true }
            return false
        }

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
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
    var isRunning = false
    var isPaused = false
    var autoApply = VisionAutoApplyOptions()
    var skipAlreadyAnalyzed = true

    /// Live status banner shown directly inside the AI Queue workspace (never hidden behind a dialog).
    var lastActionMessage: String?
    var lastActionIsError = false
    var bulkApplyProgress: Double?
    var bulkApplyLabel: String?
    private(set) var isBulkApplying = false

    /// O(1) incrementally maintained counters eliminating linear filter scans during SwiftUI renders.
    private(set) var queuedCount = 0
    private(set) var activeCount = 0
    private(set) var readyCount = 0
    private(set) var appliedCount = 0
    private(set) var failedCount = 0
    private(set) var totalSpentCost: Double = 0

    /// Internal non-observable bookkeeping for O(1) lookup, cancellation, and pause/resume.
    @ObservationIgnored private var indexByID: [String: Int] = [:]
    @ObservationIgnored private var activePhotoIDs: [String] = []
    @ObservationIgnored private var itemCosts: [String: Double] = [:]
    @ObservationIgnored private var nextQueuedSearchCursor = 0
    @ObservationIgnored private var completedDurations: [Double] = []
    @ObservationIgnored private var currentConcurrency = 1
    @ObservationIgnored private var interRequestDelaySeconds: Double = 0
    @ObservationIgnored private var consecutiveRateLimitErrors = 0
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
        return Double(completedCount + failedCount) / Double(items.count)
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
        let remaining = queuedCount + activeCount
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
    /// Returns how many new items were added.
    @discardableResult
    func enqueue(
        _ photos: [Photo],
        existingResults: [String: VisionResult],
        autoApplyOverride: VisionAutoApplyOptions? = nil
    ) -> Int {
        var added = 0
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
            if let existing {
                recordItemCost(for: photo.id, result: existing)
            }
            added += 1
        }
        if added > 0 {
            setActionStatus("Queued \(added.formatted()) photo\(added == 1 ? "" : "s").", isError: false)
        }
        return added
    }

    func removeItem(id: String) {
        guard let idx = indexByID[id] else { return }
        items.remove(at: idx)
        itemCosts.removeValue(forKey: id)
        prefetchedPhotoIDs.remove(id)
        rebuildIndexAndCounters()
    }

    func removeItems(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let originalCount = items.count
        items.removeAll { ids.contains($0.id) }
        guard items.count != originalCount else { return }
        for id in ids {
            itemCosts.removeValue(forKey: id)
            prefetchedPhotoIDs.remove(id)
        }
        rebuildIndexAndCounters()
    }

    func clearCompleted() {
        let originalCount = items.count
        items.removeAll { item in
            if item.status.isFinished {
                itemCosts.removeValue(forKey: item.id)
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
        itemCosts.removeAll()
        queuedCount = 0
        activeCount = 0
        readyCount = 0
        appliedCount = 0
        failedCount = 0
        totalSpentCost = 0
        nextQueuedSearchCursor = 0
        completedDurations.removeAll()
        prefetchedPhotoIDs.removeAll()
        lastActionMessage = nil
    }

    func requeueFailed() {
        var count = 0
        for index in items.indices where items[index].status.isFailed {
            prefetchedPhotoIDs.remove(items[index].id)
            setStatus(.queued, forIndex: index)
            count += 1
        }
        if count > 0 {
            setActionStatus("Re-queued \(count) failed photo\(count == 1 ? "" : "s").", isError: false)
        }
    }

    func requeueAllForReanalysis() {
        prefetchedPhotoIDs.removeAll()
        for index in items.indices {
            setStatus(.queued, forIndex: index)
            items[index].appliedTitle = false
            items[index].appliedDescription = false
            items[index].appliedTags = false
        }
        setActionStatus("Marked all \(items.count.formatted()) photos to re-analyze.", isError: false)
    }

    /// Counts ready/applied items whose cached analysis came from a different AI model than the currently selected one.
    func staleModelCount(currentModelID: String, existingResults: [String: VisionResult]) -> Int {
        guard completedCount > 0 else { return 0 }
        var count = 0
        for item in items {
            guard item.status.isFinished,
                  let existing = existingResults[item.id],
                  existing.analysis != nil,
                  !existing.model.isEmpty,
                  existing.model != currentModelID else { continue }
            count += 1
        }
        return count
    }

    /// Re-queues only finished items analyzed by an older/different model (e.g. upgrading from Apple On-Device to Helium).
    @discardableResult
    func requeueDifferentModel(currentModelID: String, existingResults: [String: VisionResult]) -> Int {
        var count = 0
        for index in items.indices {
            let id = items[index].id
            guard items[index].status.isFinished,
                  let existing = existingResults[id],
                  existing.analysis != nil,
                  !existing.model.isEmpty,
                  existing.model != currentModelID else { continue }
            prefetchedPhotoIDs.remove(id)
            setStatus(.queued, forIndex: index)
            count += 1
        }
        if count > 0 {
            skipAlreadyAnalyzed = false
            setActionStatus("Re-queued \(count.formatted()) photo\(count == 1 ? "" : "s") to re-analyze with \(currentModelID).", isError: false)
        }
        return count
    }

    func start(using model: AppModel) {
        guard !isRunning else {
            if isPaused {
                isPaused = false
                consecutiveRateLimitErrors = 0
                resumeIfPaused()
                setActionStatus("Queue resumed.", isError: false)
            }
            return
        }
        guard model.canRunVision else {
            setActionStatus(model.visionUnavailableReason ?? "Configure an AI Vision provider first.", isError: true)
            return
        }

        // If the user turned off skipAlreadyAnalyzed and has only ready items, allow re-running them.
        if !skipAlreadyAnalyzed && queuedCount == 0 && readyCount > 0 {
            for idx in items.indices where items[idx].status == .ready {
                setStatus(.queued, forIndex: idx)
            }
        }

        guard queuedCount > 0 else {
            setActionStatus("No pending photos in the queue.", isError: false)
            return
        }

        runGeneration &+= 1
        let generation = runGeneration
        activeModel = model
        isRunning = true
        isPaused = false
        completedDurations.removeAll()
        nextQueuedSearchCursor = 0
        setActionStatus("Streaming \(queuedCount.formatted()) photo\(queuedCount == 1 ? "" : "s") with \(model.visionSettings.activeSummaryLabel)…", isError: false)

        workerTask = Task { [weak self, weak model] in
            guard let self, let model else { return }
            await self.runLoop(model: model, generation: generation)
        }
    }

    func togglePause() {
        guard isRunning else { return }
        isPaused.toggle()
        if !isPaused {
            consecutiveRateLimitErrors = 0
            resumeIfPaused()
        } else if let model = activeModel {
            Task { @MainActor in
                await model.flushPendingVisionPersistence()
            }
        }
        setActionStatus(isPaused ? "Queue paused." : "Queue resumed.", isError: false)
    }

    func stop() {
        runGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        isRunning = false
        isPaused = false
        resumeIfPaused()
        for idx in items.indices {
            if case .analyzing = items[idx].status {
                setStatus(.queued, forIndex: idx)
            } else if case .applying = items[idx].status {
                let summary = appliedSummary(for: items[idx])
                setStatus(summary.isEmpty ? .ready : .applied(summary), forIndex: idx)
            }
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
            }
        }

        queuedCount = queued
        activeCount = active
        readyCount = ready
        appliedCount = applied
        failedCount = failed
        nextQueuedSearchCursor = 0
        totalSpentCost = itemCosts.values.reduce(0, +)
    }

    private func recordItemCost(for photoID: String, result: VisionResult) {
        let newCost = VisionPricing.cost(
            model: result.model,
            input: result.inputTokens,
            output: result.outputTokens
        )
        let oldCost = itemCosts[photoID] ?? 0
        if newCost > 0 {
            itemCosts[photoID] = newCost
        } else {
            itemCosts.removeValue(forKey: photoID)
        }
        totalSpentCost = max(0, totalSpentCost - oldCost + newCost)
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

    private func nextQueuedPhotoID() -> String? {
        guard queuedCount > 0, !items.isEmpty else { return nil }
        if nextQueuedSearchCursor >= items.count {
            nextQueuedSearchCursor = 0
        }
        for idx in nextQueuedSearchCursor..<items.count {
            if items[idx].status == .queued {
                nextQueuedSearchCursor = idx + 1
                return items[idx].id
            }
        }
        for idx in 0..<min(nextQueuedSearchCursor, items.count) {
            if items[idx].status == .queued {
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

    private func runLoop(model: AppModel, generation: UInt64) async {
        defer {
            if runGeneration == generation {
                isRunning = false
                isPaused = false
                workerTask = nil
                prefetchTask?.cancel()
                prefetchTask = nil
                activeModel = nil
            }
            resumeIfPaused()
            prefetchedPhotoIDs.removeAll()
        }

        let provider = model.visionSettings.provider
        let baseConcurrency: Int
        switch provider {
        case .appleOnDevice, .localServer: baseConcurrency = 1
        case .gemini: baseConcurrency = 2
        case .applePrivateCloud, .claude: baseConcurrency = 3
        }
        currentConcurrency = baseConcurrency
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
                    if skipAlreadyAnalyzed, let cached = model.visionResults[photoID], cached.analysis != nil {
                        recordItemCost(for: photoID, result: cached)
                        setStatus(.ready, forID: photoID)
                        let effectiveOpts = effectiveAutoApplyOptions(forID: photoID)
                        if effectiveOpts.isAnyEnabled && model.canWrite {
                            activeWorkers += 1
                            group.addTask { [weak self, weak model] in
                                guard let self, let model, !Task.isCancelled else { return }
                                await self.applySelectedFields(
                                    for: photoID,
                                    result: cached,
                                    options: effectiveOpts,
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

                    let exec = await model.makeVisionExecutionContext()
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
                        let result = await VisionRunner.analyze(photo: photo, context: exec)
                        let elapsed = CFAbsoluteTimeGetCurrent() - start

                        let autoApplyPlan: VisionAutoApplyOptions? = await MainActor.run {
                            guard let self, let model else { return nil }
                            guard !Task.isCancelled,
                                  self.isRunning,
                                  self.runGeneration == generation,
                                  !VisionRunner.isCancellationResult(result) else {
                                return nil
                            }
                            if result.analysis != nil {
                                self.recordDuration(elapsed)
                            }
                            model.recordVisionResult(result)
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
                    if queuedCount > 0 && !Task.isCancelled && runGeneration == generation {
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
                let done = completedCount
                let failed = failedCount
                let msg = failed == 0
                    ? "Finished queue: \(done.formatted()) photo\(done == 1 ? "" : "s") processed."
                    : "Finished queue: \(done.formatted()) succeeded, \(failed.formatted()) failed."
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
            guard candidate.status == .queued,
                  prefetchedPhotoIDs.insert(candidate.id).inserted,
                  let url = candidate.photo.url(size: .large) ?? candidate.photo.url(size: .medium) else {
                continue
            }
            urls.append(url)
        }
        if urls.count < count && start > 0 {
            for idx in 0..<start where urls.count < count {
                let candidate = items[idx]
                guard candidate.status == .queued,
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

    private func handleAnalysisFinished(photoID: String, result: VisionResult) {
        guard let idx = indexByID[photoID], items.indices.contains(idx) else { return }
        recordItemCost(for: photoID, result: result)
        if let error = result.error {
            setStatus(.failed(error), forIndex: idx)
            handleErrorCircuitBreaker(error)
        } else {
            setStatus(.ready, forIndex: idx)
            consecutiveRateLimitErrors = 0
        }
    }

    /// Adaptively steps down concurrency on rate limits and auto-pauses the queue on
    /// fatal auth/zero-quota errors or repeated 429s instead of failing every queued photo.
    private func handleErrorCircuitBreaker(_ error: String) {
        let lower = error.lowercased()
        let isFatalAuthOrZeroQuota = lower.contains("0 free-tier quota")
            || lower.contains("limit: 0")
            || lower.contains("provider error 401")
            || lower.contains("provider error 403")
            || lower.contains("api key not valid")

        if isFatalAuthOrZeroQuota {
            isPaused = true
            setActionStatus("Queue auto-paused: \(error)", isError: true)
            return
        }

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
                    "Queue auto-paused after 3 consecutive rate-limit errors. Wait a minute and click Resume, or switch models in Settings → AI.",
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
        await applySelectedFields(
            for: photoID,
            result: result,
            options: opts,
            overwriteDescription: overwriteDescription,
            model: model
        )
    }

    func applyBulkToReady(
        applyTitle: Bool = false,
        applyDescription: Bool = false,
        overwriteDescription: Bool = false,
        mergeTags: Bool = false,
        model: AppModel
    ) async {
        guard !isBulkApplying else { return }
        guard model.canWrite else {
            setActionStatus("Reconnect with write access in Settings to save changes to Flickr.", isError: true)
            return
        }

        let targets: [(id: String, result: VisionResult)] = items.compactMap { item in
            switch item.status {
            case .ready, .applied:
                guard let result = model.visionResults[item.id], result.analysis != nil else { return nil }
                return (item.id, result)
            default:
                return nil
            }
        }
        guard !targets.isEmpty else {
            setActionStatus("No analyzed photos ready to apply.", isError: false)
            return
        }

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

        let opts = VisionAutoApplyOptions(
            applyTitle: applyTitle,
            fillEmptyDescription: applyDescription,
            mergeTags: mergeTags
        )

        isBulkApplying = true
        bulkApplyLabel = "\(label) (\(targets.count))…"
        bulkApplyProgress = 0

        let task = Task { [weak self, weak model] in
            guard let self, let model else { return }
            await self.runBulkApply(
                targets: targets,
                label: label,
                options: opts,
                overwriteDescription: overwriteDescription,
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
        targets: [(id: String, result: VisionResult)],
        label: String,
        options: VisionAutoApplyOptions,
        overwriteDescription: Bool,
        model: AppModel
    ) async {
        var updated = 0
        var skipped = 0
        var failed = 0
        var lastProgressTick = ContinuousClock.now

        _ = await runConcurrent(targets, maxConcurrent: 3) { target -> ApplyOutcome in
            guard !Task.isCancelled else { return .cancelled }
            return await self.applySelectedFields(
                for: target.id,
                result: target.result,
                options: options,
                overwriteDescription: overwriteDescription,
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

    @discardableResult
    private func applySelectedFields(
        for photoID: String,
        result: VisionResult,
        options: VisionAutoApplyOptions,
        overwriteDescription: Bool = false,
        model: AppModel
    ) async -> ApplyOutcome {
        guard model.canWrite, let client = model.client, let rawAnalysis = result.analysis else {
            return .skipped
        }
        guard indexByID[photoID] != nil else { return .skipped }
        let analysis = rawAnalysis.sanitized()

        do {
            return try await model.mutationCoordinator.serialized(for: photoID) { [weak self, weak model] in
                guard let self, let model else { return .cancelled }
                try Task.checkCancellation()

                let fallbackInfo: (photo: Photo, previousStatus: VisionQueueItem.Status)? = await MainActor.run {
                    guard let idx = self.indexByID[photoID], self.items.indices.contains(idx) else {
                        return nil
                    }
                    return (self.items[idx].photo, self.items[idx].status)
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

                let willChangeMeta = willChangeTitle || willChangeDesc
                let willChangeTags = nextTags != nil
                guard willChangeMeta || willChangeTags else { return .skipped }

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

                        if let partialErrorDescription {
                            self.setStatus(.failed(partialErrorDescription), forIndex: idx)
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
                    self.setStatus(.failed("Save failed: \(safeMessage)"), forID: photoID)
                }
                return .failed
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            let safeMessage = HardenedSession.redactSensitiveText(error.localizedDescription)
            setStatus(.failed("Save failed: \(safeMessage)"), forID: photoID)
            return .failed
        }
    }
}
