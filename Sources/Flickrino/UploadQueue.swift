import FlickrKit
import Foundation
import Observation

struct UploadItem: Identifiable {
    enum State: Equatable {
        case waiting
        case uploading
        case done(photoID: String)
        case failed(String)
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

    var customTags: [String] {
        FlickrTags.parse(customTagText)
    }

    var hasPotentialDuplicate: Bool { !duplicateMatches.isEmpty }
}

/// The files staged in the upload sheet, and the work of scanning and uploading them.
@MainActor
@Observable
final class UploadQueue {
    var items: [UploadItem] = []
    private(set) var isUploading = false
    private(set) var scanNote: String?
    private var pendingScans = 0
    private var pendingDuplicateChecks = 0

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// Changes when the queue is cleared or closed; scans started before that are discarded.
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var duplicateCheckTask: Task<Void, Never>?
    @ObservationIgnored private var activeSecurityScopedURLs: Set<URL> = []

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
        pendingScans += 1
        scanNote = nil

        scanTask = Task {
            await previousScan?.value
            guard scanGeneration == gen else { return }
            let existing = Set(items.map(\.url))
            let discovered = await Task.detached(priority: .userInitiated) {
                UploadScanner.scan(urls: incomingURLs, excluding: existing)
            }.value
            guard scanGeneration == gen else { return }

            let liveExisting = Set(items.map(\.url))
            let newItems: [UploadItem] = discovered.compactMap { file in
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

            let folderCount = Set(newItems.compactMap(\.relativeFolder)).count
            if newItems.isEmpty {
                scanNote = "No new supported photos or videos found."
            } else if folderCount > 0 {
                scanNote = "Added \(newItems.count) file\(newItems.count == 1 ? "" : "s") from \(folderCount) folder\(folderCount == 1 ? "" : "s")."
            } else {
                scanNote = nil
            }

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

    func remove(id: UploadItem.ID) {
        items.removeAll { $0.id == id }
        releaseUnusedSecurityScopes()
    }

    func remove(atOffsets offsets: IndexSet) {
        guard !isUploading else { return }
        for index in offsets.reversed() { items.remove(at: index) }
        releaseUnusedSecurityScopes()
    }

    /// Drops flagged files that have not been uploaded yet.
    func removeDuplicates() {
        items.removeAll { item in
            guard item.hasPotentialDuplicate else { return false }
            switch item.state {
            case .waiting, .failed: return true
            case .uploading, .done: return false
            }
        }
        releaseUnusedSecurityScopes()
    }

    func removeAll() {
        discardPendingScans()
        items.removeAll()
        scanNote = nil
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
    /// serial keeps the per-file status honest. Retries previously failed items on re-run.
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
        guard let client = model.client else { return false }
        isUploading = true
        defer { isUploading = false }

        var uploadedIDs: [String] = []
        var albumFailures = 0
        var wasStopped = false

        for index in items.indices {
            switch items[index].state {
            case .waiting, .failed: break
            case .uploading, .done: continue
            }
            if Task.isCancelled {
                wasStopped = true
                break
            }

            items[index].state = .uploading

            var perFile = options
            let item = items[index]
            perFile.title = UploadMetadata.resolvedTitle(
                fileURL: item.url,
                customTitle: item.customTitle,
                batchPrefix: options.title
            )
            perFile.tags = UploadMetadata.resolvedTags(
                batchTags: options.tags,
                customTags: item.customTags
            )

            let fileURL = item.url
            let needsScope = !activeSecurityScopedURLs.contains(fileURL) && fileURL.startAccessingSecurityScopedResource()
            defer { if needsScope { fileURL.stopAccessingSecurityScopedResource() } }

            do {
                let photoID = try await client.upload(fileURL: fileURL, options: perFile)
                items[index].state = .done(photoID: photoID)
                uploadedIDs.append(photoID)

                if let albumID {
                    // Unstructured, so stopping now can't leave an uploaded photo out of its album.
                    let adding = Task { try await client.addPhoto(photoID, toAlbum: albumID) }
                    if case .failure = await adding.result { albumFailures += 1 }
                }
            } catch where error is CancellationError || Task.isCancelled {
                items[index].state = .waiting
                wasStopped = true
                break
            } catch {
                items[index].state = .failed(HardenedSession.redactSensitiveText(error.localizedDescription))
            }
        }

        let failed = items.filter { if case .failed = $0.state { return true } else { return false } }.count
        let skipsAIQueue = wasStopped && sendToAIQueue
        reportResult(
            uploaded: uploadedIDs.count, failed: failed, albumFailures: albumFailures,
            wasStopped: wasStopped, skipsAIQueue: skipsAIQueue, model: model
        )

        guard !uploadedIDs.isEmpty else { return false }
        if sendToAIQueue, !skipsAIQueue {
            await model.enqueueUploadedPhotosInAIQueue(
                photoIDs: uploadedIDs,
                autoTagAndDescribe: autoApplyAI,
                autoStart: startAI
            )
            if model.isLocalIndexReady {
                model.startIndexSync(forceFull: false)
            }
            return failed == 0
        }
        if model.isLocalIndexReady {
            model.startIndexSync(forceFull: false)
        } else {
            // Unstructured, so the new photos appear even after a stop.
            await Task {
                async let albumsTask: Void = model.loadAlbums()
                async let photosTask: Void = model.loadPhotos(reset: true)
                _ = await (albumsTask, photosTask)
            }.value
        }
        return false
    }

    private func reportResult(
        uploaded: Int,
        failed: Int,
        albumFailures: Int,
        wasStopped: Bool,
        skipsAIQueue: Bool,
        model: AppModel
    ) {
        guard uploaded > 0 || failed > 0 else { return }
        let files = "\(uploaded) file\(uploaded == 1 ? "" : "s")"
        let album = albumFailures == 0 ? "" : "\(albumFailures) couldn\u{2019}t be added to the album."

        var message: String
        if wasStopped {
            message = "Upload stopped. \(files) uploaded"
            if failed > 0 { message += ", \(failed) failed" }
            if skipsAIQueue, uploaded > 0 { message += ", but not sent to the AI queue" }
            message += "."
            if !album.isEmpty { message += " \(album)" }
        } else if failed > 0 {
            message = "Uploaded \(uploaded), \(failed) failed."
            if !album.isEmpty { message += " \(album)" }
        } else {
            message = album.isEmpty ? "Uploaded \(files)." : "Uploaded \(files), but \(album)"
        }
        let kind: Banner.Kind = failed > 0 || albumFailures > 0 ? .failure : (wasStopped ? .info : .success)
        model.report(message, kind: kind)
    }
}
