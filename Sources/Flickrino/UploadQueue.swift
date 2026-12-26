import FlickrKit
import Foundation
import Observation

struct UploadItem: Identifiable {
    enum State: Equatable {
        case waiting
        case uploading
        case done(photoID: String)
        case failed(String)
        /// Sent, but Flickr's answer never came, so it may or may not be there.
        case unconfirmed(Attempt)
    }

    /// What is needed to find an unconfirmed upload on Flickr.
    struct Attempt: Equatable {
        var userID: String?
        var title: String
        var startedAt: Date
        var endedAt: Date
    }

    /// An album this photo should be in but could not be added to.
    struct MissedAlbum: Equatable {
        var id: String
        var reason: String
    }

    let id = UUID()
    var url: URL
    var fileSize: Int64
    var isVideo: Bool
    var relativeFolder: String?
    var customTitle: String = ""
    var customTagText: String = ""
    var duplicateMatches: [UploadDuplicateMatch] = []
    var state: State = .waiting
    var missedAlbum: MissedAlbum?

    var customTags: [String] {
        FlickrTags.parse(customTagText)
    }

    var hasPotentialDuplicate: Bool { !duplicateMatches.isEmpty }
    /// Whether a match is strong enough to leave the file out. Cameras reuse names, so a title alone isn't.
    var isLikelyDuplicate: Bool { duplicateMatches.contains(where: \.isHighConfidence) }
}

/// The files staged in the upload sheet, and the work of scanning and uploading them.
@MainActor
@Observable
final class UploadQueue {
    var items: [UploadItem] = []
    private(set) var isUploading = false
    /// Why the last upload ended before every file was tried, unless someone stopped it.
    private(set) var stopReason: String?
    private(set) var scanNote: String?
    /// What the scans since the list was last idle have found, for `scanNote`.
    @ObservationIgnored private var scanTally = (files: 0, folders: Set<String>(), skipped: [UploadScan.SkipReason: Int]())
    private var pendingScans = 0
    private var pendingDuplicateChecks = 0

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// Changes when the queue is cleared or closed; scans started before that are discarded.
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var duplicateCheckTask: Task<Void, Never>?
    @ObservationIgnored private var activeSecurityScopedURLs: Set<URL> = []

    /// How long Flickr may still be working on a file after the connection was lost. Until then, not
    /// finding it there does not mean it won't turn up.
    @ObservationIgnored private let settleTime: TimeInterval
    @ObservationIgnored private let reconnectPatience: Duration
    /// How many files in a row must fail to connect before the rest are left for later.
    private static let maxConnectionFailures = 3

    init(settleTime: TimeInterval = 30, reconnectPatience: Duration = .seconds(60)) {
        self.settleTime = settleTime
        self.reconnectPatience = reconnectPatience
    }

    var isScanning: Bool { pendingScans > 0 }
    var isCheckingDuplicates: Bool { pendingDuplicateChecks > 0 }

    // MARK: - Staging Files

    func add(_ incomingURLs: [URL], model: AppModel) {
        guard !incomingURLs.isEmpty, !isUploading else { return }
        for url in incomingURLs {
            if !activeSecurityScopedURLs.contains(url), url.startAccessingSecurityScopedResource() {
                activeSecurityScopedURLs.insert(url)
            }
        }

        // A second drop waits for the first scan instead of replacing it, so no files are lost.
        let previousScan = scanTask
        let gen = scanGeneration
        if pendingScans == 0 { scanTally = (0, [], [:]) }
        pendingScans += 1
        scanNote = nil

        scanTask = Task {
            await previousScan?.value
            guard scanGeneration == gen else { return }
            let existing = Set(items.map(\.url))
            let scanning = Task.detached(priority: .userInitiated) {
                UploadScanner.scanCountingSkips(urls: incomingURLs, excluding: existing)
            }
            let scan = await withTaskCancellationHandler { await scanning.value } onCancel: { scanning.cancel() }
            guard scanGeneration == gen else { return }

            let liveExisting = Set(items.map(\.url))
            let newItems: [UploadItem] = scan.files.compactMap { file in
                guard !liveExisting.contains(file.url) else { return nil }
                return UploadItem(
                    url: file.url,
                    fileSize: file.fileSize,
                    isVideo: file.isVideo,
                    relativeFolder: file.relativeFolder
                )
            }
            if !newItems.isEmpty {
                items.append(contentsOf: newItems)
            }
            pendingScans -= 1
            releaseUnusedSecurityScopes()

            scanTally.files += newItems.count
            scanTally.folders.formUnion(newItems.compactMap(\.relativeFolder))
            scanTally.skipped.merge(scan.skipped, uniquingKeysWith: +)
            scanNote = scanSummary

            if !newItems.isEmpty && model.isLocalIndexReady {
                let newURLs = newItems.map(\.url)
                pendingDuplicateChecks += 1
                duplicateCheckTask = Task {
                    let matchesByURL = await model.checkUploadDuplicates(for: newURLs)
                    guard scanGeneration == gen else { return }
                    pendingDuplicateChecks -= 1
                    for idx in items.indices {
                        if let matches = matchesByURL[items[idx].url] {
                            items[idx].duplicateMatches = matches
                        }
                    }
                }
            }
        }
    }

    private var scanSummary: String? {
        let (files, folders, skipped) = scanTally
        var parts: [String] = []
        if files == 0 {
            parts.append("No new supported photos or videos found.")
        } else if !folders.isEmpty {
            parts.append("Added \(files) file\(files == 1 ? "" : "s") from \(folders.count) folder\(folders.count == 1 ? "" : "s").")
        }
        if let left = UploadScan.summary(of: skipped) { parts.append(left) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    func remove(id: UploadItem.ID) {
        items.removeAll { $0.id == id }
        releaseUnusedSecurityScopes()
    }

    func remove(atOffsets offsets: IndexSet) {
        guard !isUploading else { return }
        for index in offsets.reversed() { items.remove(at: index) }
        releaseUnusedSecurityScopes()
    }

    /// Drops likely duplicates that have not been uploaded yet. Files that only look similar stay.
    func removeDuplicates() {
        items.removeAll { item in
            guard item.isLikelyDuplicate else { return false }
            switch item.state {
            case .waiting, .failed, .unconfirmed: return true
            case .uploading, .done: return false
            }
        }
        releaseUnusedSecurityScopes()
    }

    func removeAll() {
        discardPendingScans()
        items.removeAll()
        scanNote = nil
        stopReason = nil
        releaseUnusedSecurityScopes()
    }

    /// Call when the sheet closes.
    func close() {
        discardPendingScans()
        for url in activeSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeSecurityScopedURLs.removeAll()
    }

    private func discardPendingScans() {
        scanTask?.cancel()
        duplicateCheckTask?.cancel()
        scanGeneration &+= 1
        pendingScans = 0
        pendingDuplicateChecks = 0
    }

    // MARK: - File Access

    private func releaseUnusedSecurityScopes() {
        // A folder still waiting to be scanned has no items yet but needs its scope.
        guard pendingScans == 0, !activeSecurityScopedURLs.isEmpty else { return }
        for url in Self.unusedScopes(activeSecurityScopedURLs, files: items.map(\.url)) {
            url.stopAccessingSecurityScopedResource()
            activeSecurityScopedURLs.remove(url)
        }
    }

    /// The scopes that no longer cover any of `files`, either as the file itself or as its folder.
    static func unusedScopes(_ scopes: Set<URL>, files: [URL]) -> [URL] {
        guard !files.isEmpty else { return Array(scopes) }
        let livePaths = Set(files.map { $0.standardizedFileURL.path })
        return scopes.filter { scope in
            let rootPath = scope.standardizedFileURL.path
            // Files dropped one by one match exactly; only dropped folders need the full search.
            if livePaths.contains(rootPath) { return false }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return !livePaths.contains { $0.hasPrefix(prefix) }
        }
    }

    // MARK: - Uploading

    /// Uploads serially. Flickr throttles parallel uploads from one account, and
    /// serial keeps the per-file status honest. Retries previously failed items on re-run, and looks
    /// for unconfirmed ones on Flickr before sending them again.
    ///
    /// - Returns: true when everything went to the AI queue and the sheet can close.
    func upload(
        options: UploadOptions,
        albumID: String?,
        sendToAIQueue: Bool,
        autoApplyAI: Bool,
        startAI: Bool,
        model: AppModel
    ) async -> Bool {
        guard let client = model.client, !isUploading else { return false }
        isUploading = true
        stopReason = nil
        defer { isUploading = false }
        let aiSettings = model.visionSettings
        return await model.transfers.run("Uploading photos") {
            await self.run(
                client: client, options: options, albumID: albumID,
                sendToAIQueue: sendToAIQueue, autoApplyAI: autoApplyAI, startAI: startAI, aiSettings: aiSettings, model: model
            )
        }
    }

    private func run(
        client: FlickrClient,
        options: UploadOptions,
        albumID: String?,
        sendToAIQueue: Bool,
        autoApplyAI: Bool,
        startAI: Bool,
        aiSettings: VisionSettings,
        model: AppModel
    ) async -> Bool {
        var uploadedIDs: [String] = []
        var wasStopped = false
        var problem: TransferProblem?
        var connectionFailures = 0
        let runStartedAt = Date()

        /// Records an upload that is on Flickr for certain, and does what comes after it.
        func finish(_ index: Int, photoID: String) async {
            items[index].state = .done(photoID: photoID)
            uploadedIDs.append(photoID)
            model.transfers.uploadedPhotoIDs.insert(photoID)
            connectionFailures = 0
            if let albumID { await addToAlbum(index, photoID: photoID, albumID: albumID, client: client) }
        }

        /// Decides whether `error` also means the end for the files after this one.
        func shouldStop(after error: any Error) async -> Bool {
            switch TransferProblem(error) {
            case nil:
                connectionFailures = 0
                return false
            case .unreachable:
                connectionFailures += 1
                guard connectionFailures >= Self.maxConnectionFailures else { return false }
                if await client.isReachable(within: reconnectPatience) {
                    connectionFailures = 0
                    return false
                }
                if !Task.isCancelled { problem = .unreachable }
                return true
            case let found?:
                problem = found
                return true
            }
        }

        for index in items.indices {
            var attempt: UploadItem.Attempt?
            switch items[index].state {
            case .waiting, .failed: break
            // Nothing sent to another account matters to this one.
            case let .unconfirmed(earlier): attempt = earlier.userID == client.userID ? earlier : nil
            case .uploading, .done: continue
            }
            if isOver(client: client, model: model) {
                wasStopped = true
                break
            }

            let previousState = items[index].state
            let item = items[index]
            items[index].state = .uploading

            let fileURL = item.url
            let needsScope = !activeSecurityScopedURLs.contains(fileURL) && fileURL.startAccessingSecurityScopedResource()
            defer { if needsScope { fileURL.stopAccessingSecurityScopedResource() } }

            if let attempt {
                do {
                    if let photoID = try await find(item, attempt: attempt, waitsToSettle: true, client: client, model: model) {
                        await finish(index, photoID: photoID)
                        continue
                    }
                } catch {
                    // Without an answer, sending it again could make a duplicate.
                    items[index].state = previousState
                    if error is CancellationError || Task.isCancelled {
                        wasStopped = true
                        break
                    }
                    if await shouldStop(after: error) { break }
                    continue
                }
            }

            var perFile = options
            perFile.title = UploadMetadata.resolvedTitle(
                fileURL: item.url,
                customTitle: item.customTitle,
                batchPrefix: options.title
            )
            perFile.tags = UploadMetadata.resolvedTags(
                batchTags: options.tags,
                customTags: item.customTags
            )

            let startedAt = Date()
            do {
                await finish(index, photoID: try await client.upload(fileURL: fileURL, options: perFile))
            } catch let UploadError.unconfirmed(reason) {
                items[index].state = .unconfirmed(UploadItem.Attempt(
                    userID: client.userID, title: perFile.title, startedAt: startedAt, endedAt: Date()
                ))
                if Task.isCancelled {
                    wasStopped = true
                    break
                }
                if await shouldStop(after: reason) { break }
            } catch where error is CancellationError || Task.isCancelled {
                items[index].state = .waiting
                wasStopped = true
                break
            } catch {
                items[index].state = .failed(HardenedSession.redactSensitiveText(error.localizedDescription))
                if await shouldStop(after: error) { break }
            }
        }
        // Also true if Stop was pressed while the last photo was being added to its album.
        if isOver(client: client, model: model) { wasStopped = true }

        // Usually only the answer was lost, so one look now can settle it.
        if !wasStopped, problem == nil {
            for index in items.indices {
                guard case let .unconfirmed(attempt) = items[index].state, attempt.startedAt >= runStartedAt else { continue }
                let found = try? await find(items[index], attempt: attempt, waitsToSettle: false, client: client, model: model)
                if let photoID = found ?? nil { await finish(index, photoID: photoID) }
            }
            if isOver(client: client, model: model) { wasStopped = true }
        }

        stopReason = problem?.localizedDescription
        let isSameAccount = model.token?.userID == client.userID
        let skipsAIQueue = (wasStopped || problem != nil) && sendToAIQueue
        let result = RunResult(
            uploaded: uploadedIDs.count, problem: problem, wasStopped: wasStopped, skipsAIQueue: skipsAIQueue
        )
        report(result, model: model)

        guard isSameAccount else { return false }
        if sendToAIQueue, !skipsAIQueue, !uploadedIDs.isEmpty {
            await model.enqueueUploadedPhotosInAIQueue(
                photoIDs: uploadedIDs,
                autoTagAndDescribe: autoApplyAI,
                autoStart: startAI,
                agreedTo: aiSettings
            )
            if model.isLocalIndexReady {
                model.startIndexSync(forceFull: false)
            }
            return items.allSatisfy { item in
                if case .done = item.state { return item.missedAlbum == nil } else { return false }
            }
        }
        // An unconfirmed photo may be there too. Once it is in the library, adding its file again is flagged.
        guard !uploadedIDs.isEmpty || unconfirmedCount > 0 else { return false }
        if model.isLocalIndexReady {
            model.startIndexSync(forceFull: false)
        } else if !uploadedIDs.isEmpty {
            // Unstructured, so the new photos appear even after a stop.
            await Task {
                async let albumsTask: Void = model.loadAlbums()
                async let photosTask: Void = model.loadPhotos(reset: true)
                _ = await (albumsTask, photosTask)
            }.value
        }
        return false
    }

    /// Whether the run was stopped, or the account it uploads to is no longer the one signed in.
    private func isOver(client: FlickrClient, model: AppModel) -> Bool {
        Task.isCancelled || model.token?.userID != client.userID
    }

    /// Looks for an unconfirmed upload on Flickr. Nil means it is not there.
    /// - Parameter waitsToSettle: gives Flickr time to finish before believing that.
    private func find(
        _ item: UploadItem,
        attempt: UploadItem.Attempt,
        waitsToSettle: Bool,
        client: FlickrClient,
        model: AppModel
    ) async throws -> String? {
        func look() async throws -> String? {
            try await client.findUpload(
                of: item.url, title: attempt.title, isVideo: item.isVideo,
                startedAt: attempt.startedAt, endedAt: attempt.endedAt,
                excluding: model.transfers.uploadedPhotoIDs
            )
        }
        if let photoID = try await look() { return photoID }
        let remaining = attempt.endedAt.addingTimeInterval(settleTime).timeIntervalSinceNow
        guard waitsToSettle, remaining > 0 else { return nil }
        try await Task.sleep(for: .seconds(min(remaining, settleTime)))
        return try await look()
    }

    // MARK: - Albums

    private var missedAlbumCount: Int { items.count { $0.missedAlbum != nil } }
    private var unconfirmedCount: Int {
        items.count { if case .unconfirmed = $0.state { true } else { false } }
    }
    private var failedCount: Int {
        items.count { if case .failed = $0.state { true } else { false } }
    }

    private func addToAlbum(_ index: Int, photoID: String, albumID: String, client: FlickrClient) async {
        // Unstructured, so stopping now can't leave an uploaded photo out of its album.
        let adding = Task { try await client.addPhoto(photoID, toAlbum: albumID) }
        do {
            try await adding.value
            items[index].missedAlbum = nil
        } catch FlickrError.api(code: 3, _) {
            // Already in the album: an earlier try worked, and only its answer was lost.
            items[index].missedAlbum = nil
        } catch {
            items[index].missedAlbum = UploadItem.MissedAlbum(
                id: albumID, reason: HardenedSession.redactSensitiveText(error.localizedDescription)
            )
        }
    }

    /// Adds uploaded photos to the album they missed, without uploading anything.
    func retryMissedAlbums(model: AppModel) async {
        guard let client = model.client, !isUploading else { return }
        isUploading = true
        defer { isUploading = false }
        let before = missedAlbumCount
        await model.transfers.run("Adding photos to an album") {
            for index in self.items.indices {
                guard let album = self.items[index].missedAlbum, case let .done(photoID) = self.items[index].state,
                      !self.isOver(client: client, model: model) else { continue }
                await self.addToAlbum(index, photoID: photoID, albumID: album.id, client: client)
            }
        }
        let added = before - missedAlbumCount
        if missedAlbumCount > 0 {
            model.report("\(missedAlbumCount) photo\(missedAlbumCount == 1 ? "" : "s") still couldn\u{2019}t be added to the album.", kind: .failure)
        } else if added > 0 {
            model.report("Added \(added) photo\(added == 1 ? "" : "s") to the album.", kind: .success)
        }
        if added > 0, model.isLocalIndexReady, !isOver(client: client, model: model) {
            model.startIndexSync(forceFull: false)
        }
    }

    // MARK: - Reporting

    private struct RunResult {
        var uploaded: Int
        var problem: TransferProblem?
        var wasStopped: Bool
        var skipsAIQueue: Bool
    }

    private func report(_ result: RunResult, model: AppModel) {
        let uploaded = result.uploaded
        let failed = failedCount, unconfirmed = unconfirmedCount, missed = missedAlbumCount
        guard uploaded > 0 || failed > 0 || unconfirmed > 0 || result.problem != nil else { return }

        let files = "\(uploaded) file\(uploaded == 1 ? "" : "s")"
        var others = ""
        if failed > 0 { others += ", \(failed) failed" }
        if unconfirmed > 0 { others += ", \(unconfirmed) not confirmed" }

        var sentences: [String] = []
        if result.wasStopped || result.problem != nil {
            sentences.append("Upload stopped.")
            if let problem = result.problem { sentences.append(problem.localizedDescription) }
            let queue = result.skipsAIQueue && uploaded > 0 ? ", but not sent to the AI queue" : ""
            sentences.append("\(files) uploaded\(others)\(queue).")
        } else if !others.isEmpty {
            sentences.append("Uploaded \(uploaded)\(others).")
        } else if missed > 0 {
            sentences.append("Uploaded \(files), but \(missed) couldn\u{2019}t be added to the album.")
        } else {
            sentences.append("Uploaded \(files).")
        }
        if missed > 0, !(sentences.last?.hasSuffix("the album.") ?? false) {
            sentences.append("\(missed) couldn\u{2019}t be added to the album.")
        }
        if unconfirmed > 0 {
            sentences.append("Upload again to look for \(unconfirmed == 1 ? "it" : "them") on Flickr before sending anything twice.")
        }

        let isProblem = failed > 0 || unconfirmed > 0 || missed > 0 || result.problem != nil
        model.report(sentences.joined(separator: " "), kind: isProblem ? .failure : (result.wasStopped ? .info : .success))
    }
}
