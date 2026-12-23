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

    /// Average seconds per photo for rough ETA display while streaming.
    private var completedDurations: [Double] = []
    private var currentConcurrency = 1
    private var interRequestDelaySeconds: Double = 0
    private var consecutiveRateLimitErrors = 0
    private var prefetchedPhotoIDs: Set<String> = []
    private var workerTask: Task<Void, Never>?

    var totalCount: Int { items.count }

    var queuedCount: Int { items.filter { $0.status == .queued }.count }

    var activeCount: Int {
        items.filter {
            switch $0.status {
            case .analyzing, .applying: return true
            default: return false
            }
        }.count
    }

    var completedCount: Int {
        items.filter {
            switch $0.status {
            case .ready, .applied: return true
            default: return false
            }
        }.count
    }

    var failedCount: Int { items.filter { $0.status.isFailed }.count }

    var progressFraction: Double {
        guard !items.isEmpty else { return 0 }
        return Double(completedCount + failedCount) / Double(items.count)
    }

    var currentPhotoTitle: String? {
        items.first(where: {
            if case .analyzing = $0.status { return true }
            if case .applying = $0.status { return true }
            return false
        }).map { $0.photo.title.isEmpty ? "Untitled (\($0.id))" : $0.photo.title }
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
    func enqueue(_ photos: [Photo], existingResults: [String: VisionResult]) -> Int {
        let existingIDs = Set(items.map(\.id))
        var added = 0
        for photo in photos where !existingIDs.contains(photo.id) {
            let hasCached = existingResults[photo.id]?.analysis != nil
            let initialStatus: VisionQueueItem.Status = (skipAlreadyAnalyzed && hasCached) ? .ready : .queued
            items.append(VisionQueueItem(id: photo.id, photo: photo, status: initialStatus))
            added += 1
        }
        if added > 0 {
            setActionStatus("Queued \(added.formatted()) photo\(added == 1 ? "" : "s").", isError: false)
        }
        return added
    }

    func removeItem(id: String) {
        items.removeAll { $0.id == id }
    }

    func clearCompleted() {
        items.removeAll { $0.status.isFinished }
    }

    func clearAll() {
        stop()
        items.removeAll()
        completedDurations.removeAll()
        prefetchedPhotoIDs.removeAll()
        lastActionMessage = nil
    }

    func requeueFailed() {
        var count = 0
        for index in items.indices where items[index].status.isFailed {
            items[index].status = .queued
            count += 1
        }
        if count > 0 {
            setActionStatus("Re-queued \(count) failed photo\(count == 1 ? "" : "s").", isError: false)
        }
    }

    func requeueAllForReanalysis() {
        for index in items.indices {
            items[index].status = .queued
            items[index].appliedTitle = false
            items[index].appliedDescription = false
            items[index].appliedTags = false
        }
        setActionStatus("Marked all \(items.count.formatted()) photos to re-analyze.", isError: false)
    }

    /// Counts ready/applied items whose cached analysis came from a different AI model than the currently selected one.
    func staleModelCount(currentModelID: String, existingResults: [String: VisionResult]) -> Int {
        items.filter { item in
            guard item.status.isFinished,
                  let existing = existingResults[item.id],
                  existing.analysis != nil else { return false }
            return !existing.model.isEmpty && existing.model != currentModelID
        }.count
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
            items[index].status = .queued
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
            if isPaused { isPaused = false }
            return
        }
        guard model.canRunVision else {
            setActionStatus(model.visionUnavailableReason ?? "Configure an AI Vision provider first.", isError: true)
            return
        }

        // If the user turned off skipAlreadyAnalyzed and has only ready items, allow re-running them.
        if !skipAlreadyAnalyzed && queuedCount == 0 && items.contains(where: { $0.status == .ready }) {
            for idx in items.indices where items[idx].status == .ready {
                items[idx].status = .queued
            }
        }

        guard queuedCount > 0 else {
            setActionStatus("No pending photos in the queue.", isError: false)
            return
        }

        isRunning = true
        isPaused = false
        completedDurations.removeAll()
        setActionStatus("Streaming \(queuedCount.formatted()) photo\(queuedCount == 1 ? "" : "s") with \(model.visionSettings.activeSummaryLabel)…", isError: false)

        workerTask = Task { [weak self, weak model] in
            guard let self, let model else { return }
            await self.runLoop(model: model)
        }
    }

    func togglePause() {
        guard isRunning else { return }
        isPaused.toggle()
        if !isPaused {
            consecutiveRateLimitErrors = 0
        }
        setActionStatus(isPaused ? "Queue paused." : "Queue resumed.", isError: false)
    }

    func stop() {
        workerTask?.cancel()
        workerTask = nil
        isRunning = false
        isPaused = false
        for idx in items.indices {
            if case .analyzing = items[idx].status {
                items[idx].status = .queued
            } else if case .applying = items[idx].status {
                items[idx].status = .ready
            }
        }
    }

    func setActionStatus(_ message: String, isError: Bool) {
        lastActionMessage = message
        lastActionIsError = isError
    }

    // MARK: - Continuous Streaming Worker

    private func runLoop(model: AppModel) async {
        defer {
            isRunning = false
            isPaused = false
            workerTask = nil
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

            while !Task.isCancelled {
                // Respect Pause without tearing down the queue.
                while isPaused && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled else { break }

                // Fill available concurrency slots from the live queue (picks up newly appended photos too!).
                while activeWorkers < currentConcurrency,
                      !isPaused,
                      let nextIndex = items.firstIndex(where: { $0.status == .queued }) {
                    let photo = items[nextIndex].photo
                    let photoID = photo.id

                    // Skip cached if requested and already present
                    if skipAlreadyAnalyzed, let cached = model.visionResults[photoID], cached.analysis != nil {
                        items[nextIndex].status = .ready
                        if autoApply.isAnyEnabled && model.canWrite {
                            await applySelectedFields(for: photoID, result: cached, options: autoApply, model: model)
                        }
                        continue
                    }

                    // Gentle pacing after a rate limit so we stay under per-minute quotas.
                    if interRequestDelaySeconds > 0 {
                        try? await Task.sleep(for: .seconds(interRequestDelaySeconds))
                        if Task.isCancelled || isPaused { break }
                    }

                    items[nextIndex].status = .analyzing
                    activeWorkers += 1

                    // Warm the disk cache for the next couple of queued photos while this inference runs.
                    prefetchUpcomingPhotos(after: nextIndex, count: 2)

                    let exec = await model.makeVisionExecutionContext()
                    group.addTask { [weak self, weak model] in
                        let start = CFAbsoluteTimeGetCurrent()
                        let result = await VisionRunner.analyze(photo: photo, context: exec)
                        let elapsed = CFAbsoluteTimeGetCurrent() - start

                        await MainActor.run {
                            guard let self, let model else { return }
                            if result.analysis != nil {
                                self.recordDuration(elapsed)
                            }
                            model.recordVisionResult(result)
                            self.handleAnalysisFinished(photoID: photoID, result: result)
                        }

                        if let self, let model, result.analysis != nil {
                            let shouldAutoApply = await MainActor.run { self.autoApply.isAnyEnabled && model.canWrite }
                            if shouldAutoApply {
                                let opts = await MainActor.run { self.autoApply }
                                await self.applySelectedFields(for: photoID, result: result, options: opts, model: model)
                            }
                        }
                    }
                }

                if activeWorkers == 0 {
                    // Nothing running and nothing queued — queue drained!
                    break
                }

                await group.next()
                activeWorkers -= 1
            }

            group.cancelAll()
        }

        if !Task.isCancelled {
            let done = completedCount
            let failed = failedCount
            let msg = failed == 0
                ? "Finished queue: \(done.formatted()) photo\(done == 1 ? "" : "s") processed."
                : "Finished queue: \(done.formatted()) succeeded, \(failed.formatted()) failed."
            setActionStatus(msg, isError: failed > 0)
            model.report(msg, kind: failed == 0 ? .success : .failure)
        }
    }

    private func prefetchUpcomingPhotos(after index: Int, count: Int) {
        var urls: [URL] = []
        var cursor = index + 1
        while cursor < items.count && urls.count < count {
            let candidate = items[cursor]
            cursor += 1
            guard candidate.status == .queued,
                  prefetchedPhotoIDs.insert(candidate.id).inserted,
                  let url = candidate.photo.url(size: .large) ?? candidate.photo.url(size: .medium) else {
                continue
            }
            urls.append(url)
        }
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) {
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
        guard let idx = items.firstIndex(where: { $0.id == photoID }) else { return }
        if let error = result.error {
            items[idx].status = .failed(error)
            handleErrorCircuitBreaker(error)
        } else {
            items[idx].status = .ready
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
        guard model.canWrite else {
            setActionStatus("Reconnect with write access in Settings to save changes to Flickr.", isError: true)
            return
        }

        let readyItems = items.filter {
            switch $0.status {
            case .ready, .applied: return model.visionResults[$0.id]?.analysis != nil
            default: return false
            }
        }
        guard !readyItems.isEmpty else {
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

        bulkApplyLabel = "\(label) (\(readyItems.count))…"
        bulkApplyProgress = 0
        defer {
            bulkApplyLabel = nil
            bulkApplyProgress = nil
        }

        let opts = VisionAutoApplyOptions(
            applyTitle: applyTitle,
            fillEmptyDescription: applyDescription,
            mergeTags: mergeTags
        )

        var updated = 0
        var skipped = 0
        var failed = 0

        for (i, item) in readyItems.enumerated() {
            if Task.isCancelled { break }
            bulkApplyProgress = Double(i) / Double(readyItems.count)
            guard let result = model.visionResults[item.id] else { continue }
            let outcome = await applySelectedFields(
                for: item.id,
                result: result,
                options: opts,
                overwriteDescription: overwriteDescription,
                model: model
            )
            switch outcome {
            case .updated: updated += 1
            case .skipped: skipped += 1
            case .failed: failed += 1
            }
        }

        await model.refreshLocalTagCountsPublic()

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

    private enum ApplyOutcome { case updated, skipped, failed }

    @discardableResult
    private func applySelectedFields(
        for photoID: String,
        result: VisionResult,
        options: VisionAutoApplyOptions,
        overwriteDescription: Bool = false,
        model: AppModel
    ) async -> ApplyOutcome {
        guard let client = model.client, let analysis = result.analysis else { return .skipped }
        guard let queueIdx = items.firstIndex(where: { $0.id == photoID }) else { return .skipped }

        let livePhoto = model.photos.first(where: { $0.id == photoID }) ?? items[queueIdx].photo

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

        items[queueIdx].status = .applying("Saving to Flickr…")

        do {
            if willChangeMeta {
                try await client.setMeta(photoID: photoID, title: nextTitle, description: nextDesc)
            }
            if let nextTags {
                try await client.setTags(photoID: photoID, tags: nextTags)
            }

            var updatedPhoto = livePhoto
            updatedPhoto.title = nextTitle
            updatedPhoto.description = nextDesc
            if let nextTags { updatedPhoto.tags = nextTags }

            // Write through to live grid & SQLite FTS5 immediately.
            model.applyPhotoUpdateFromQueue(updatedPhoto)

            if let refreshedIdx = items.firstIndex(where: { $0.id == photoID }) {
                items[refreshedIdx].photo = updatedPhoto
                if willChangeTitle { items[refreshedIdx].appliedTitle = true }
                if willChangeDesc { items[refreshedIdx].appliedDescription = true }
                if willChangeTags { items[refreshedIdx].appliedTags = true }

                var badges: [String] = []
                if items[refreshedIdx].appliedTitle { badges.append("Title") }
                if items[refreshedIdx].appliedDescription { badges.append("Desc") }
                if items[refreshedIdx].appliedTags { badges.append("Tags") }
                items[refreshedIdx].status = .applied(badges.joined(separator: " · "))
            }
            return .updated
        } catch {
            if let refreshedIdx = items.firstIndex(where: { $0.id == photoID }) {
                items[refreshedIdx].status = .failed("Save failed: \(error.localizedDescription)")
            }
            return .failed
        }
    }
}
