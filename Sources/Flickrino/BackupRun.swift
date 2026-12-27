import FlickrKit
import Foundation
import Observation

/// One backup sheet's plan, progress, and result.
@MainActor
@Observable
final class BackupRun {
    enum Scope: Equatable {
        case selected
        case album(Album?)
        case fullLibrary
    }

    /// A backup that is waiting for an answer, because Flickr couldn't be checked for new photos, or
    /// because some of the albums it needs couldn't be read.
    struct StaleLibrary: Equatable {
        var lastSync: Date?
        /// Zero if the check itself failed.
        var unreadAlbums = 0
    }

    private struct LastRun {
        var scope: Scope
        var organizeByAlbum: Bool
        var destination: URL
        var size: PhotoSize
        var libraryAsOf: Date?
        /// This run and the retries that followed it, counted as one.
        var total: BackupSummary
    }

    private(set) var isPreparingPlan = false
    private(set) var isRunning = false
    private(set) var progress: BackupProgress?
    private(set) var failedPlanItems: [BackupPlanItem] = []
    private(set) var lastSummary: BackupSummary?
    /// Set when `start` ended without backing anything up. Start again with `acceptStaleLibrary` to go ahead.
    var staleLibrary: StaleLibrary?
    @ObservationIgnored private var lastRun: LastRun?

    @ObservationIgnored private let reconnectPatience: Duration

    init(reconnectPatience: Duration = .seconds(60)) {
        self.reconnectPatience = reconnectPatience
    }

    var isBusy: Bool { isRunning || isPreparingPlan }

    /// - Parameters:
    ///   - retryFailuresOnly: repeats only what failed last time, ignoring `scope`.
    ///   - acceptStaleLibrary: plans from the last sync if Flickr can't be checked for new photos.
    func start(
        scope: Scope,
        into destination: URL,
        size: PhotoSize,
        skipExisting: Bool,
        writeSidecars: Bool,
        organizeByAlbum: Bool,
        retryFailuresOnly: Bool = false,
        acceptStaleLibrary: Bool = false,
        model: AppModel
    ) async {
        guard !isBusy else { return }
        staleLibrary = nil
        await model.transfers.run("Backing up photos") {
            await self.run(
                scope: scope, into: destination, size: size, skipExisting: skipExisting,
                writeSidecars: writeSidecars, organizeByAlbum: organizeByAlbum,
                retryFailuresOnly: retryFailuresOnly, acceptStaleLibrary: acceptStaleLibrary, model: model
            )
        }
    }

    private func run(
        scope: Scope,
        into destination: URL,
        size: PhotoSize,
        skipExisting: Bool,
        writeSidecars: Bool,
        organizeByAlbum: Bool,
        retryFailuresOnly: Bool,
        acceptStaleLibrary: Bool,
        model: AppModel
    ) async {
        guard let client = model.client else { return }

        let plan: [BackupPlanItem]
        var scope = scope
        var organizeByAlbum = organizeByAlbum
        var libraryAsOf: Date?
        var earlier: BackupSummary?
        let isRetry = retryFailuresOnly && !failedPlanItems.isEmpty
        if isRetry, let lastRun {
            plan = failedPlanItems
            // The choices in the sheet may have changed since.
            (scope, organizeByAlbum, libraryAsOf) = (lastRun.scope, lastRun.organizeByAlbum, lastRun.libraryAsOf)
            if lastRun.destination == destination, lastRun.size == size { earlier = lastRun.total }
        } else {
            isPreparingPlan = true
            defer { isPreparingPlan = false }
            do {
                if scope != .selected, model.isLocalIndexComplete {
                    let isCurrent = try await model.refreshLibraryForBackup()
                    guard model.token?.userID == client.userID else { return }
                    libraryAsOf = model.indexStats.lastIncrementalSync ?? model.indexStats.lastFullSync
                    guard isCurrent || acceptStaleLibrary else {
                        staleLibrary = StaleLibrary(lastSync: libraryAsOf)
                        return
                    }
                    var unread = try await model.libraryIndex.staleAlbumIDs()
                    if case let .album(album) = scope {
                        unread.formIntersection([album?.id ?? ""])
                    } else if !organizeByAlbum, !writeSidecars {
                        unread = [] // Albums play no part in this backup.
                    }
                    guard unread.isEmpty || acceptStaleLibrary else {
                        staleLibrary = StaleLibrary(lastSync: libraryAsOf, unreadAlbums: unread.count)
                        return
                    }
                }
                switch scope {
                case .selected:
                    plan = try await model.buildBackupPlan(
                        album: nil,
                        fullLibrary: false,
                        organizeIntoAlbumFolders: false
                    )
                case let .album(album):
                    plan = try await model.buildBackupPlan(
                        album: album,
                        fullLibrary: false,
                        organizeIntoAlbumFolders: organizeByAlbum
                    )
                case .fullLibrary:
                    plan = try await model.buildBackupPlan(
                        album: nil,
                        fullLibrary: true,
                        organizeIntoAlbumFolders: organizeByAlbum
                    )
                }
            } catch {
                if !(error is CancellationError), !Task.isCancelled {
                    let reason = HardenedSession.redactSensitiveText(error.localizedDescription)
                    model.report("Backup not started: couldn\u{2019}t list every photo. \(reason)", kind: .failure)
                }
                return
            }
            // Signing out empties the library, so a plan made meanwhile may be missing photos.
            guard !Task.isCancelled, model.token?.userID == client.userID else { return }
        }

        guard !plan.isEmpty else {
            model.report("No photos matched the selected export scope.", kind: .info)
            return
        }

        lastSummary = nil
        failedPlanItems = []
        isRunning = true
        progress = BackupProgress(
            completed: 0,
            total: plan.count,
            downloaded: 0,
            skipped: 0,
            failed: 0,
            bytesDownloaded: 0,
            currentFile: ""
        )

        let scoped = destination.startAccessingSecurityScopedResource()
        defer {
            if scoped { destination.stopAccessingSecurityScopedResource() }
            isRunning = false
        }

        let options = BackupOptions(
            size: size,
            skipExisting: skipExisting,
            writeJSONSidecars: writeSidecars,
            writeManifest: scope != .selected || writeSidecars,
            organizeIntoAlbumFolders: scope != .selected && organizeByAlbum,
            scopeName: isRetry && earlier == nil ? "Retried from \(scope.name)" : scope.name,
            libraryAsOf: libraryAsOf
        )

        let planIDs = Set(plan.map(\.photo.id))
        let exifSnapshot: [String: [ExifEntry]]
        let visionSnapshot: [String: VisionResult]
        if writeSidecars {
            exifSnapshot = await model.exifCache.allEntries(for: planIDs)
            var filteredVision: [String: VisionResult] = [:]
            filteredVision.reserveCapacity(min(planIDs.count, model.visionResults.count))
            for id in planIDs {
                if let res = model.visionResults[id] {
                    filteredVision[id] = res
                }
            }
            visionSnapshot = filteredVision
        } else {
            exifSnapshot = [:]
            visionSnapshot = [:]
        }

        guard !Task.isCancelled else { return }

        let gate = BackupProgressGate()
        let exporter = BackupExporter(client: client, reconnectPatience: reconnectPatience)
        let summary = await exporter.export(
            plan: plan,
            into: destination,
            options: options,
            exifByPhotoID: exifSnapshot,
            visionByPhotoID: visionSnapshot,
            continuing: earlier
        ) { update in
            guard gate.shouldEmit(completed: update.completed, total: update.total) else { return }
            Task { @MainActor in
                guard !gate.isFinished else { return }
                self.progress = update
            }
        }

        gate.markFinished()

        let wasStopped = summary.attemptedCount < summary.total
        // After a stop, retrying only the failures would look like finishing the backup.
        if !summary.failures.isEmpty, !wasStopped {
            let failedIDs = Set(summary.failures.map(\.photo.id))
            failedPlanItems = plan.filter { failedIDs.contains($0.photo.id) }
        } else {
            failedPlanItems = []
        }
        lastRun = LastRun(
            scope: scope, organizeByAlbum: organizeByAlbum, destination: destination, size: size,
            libraryAsOf: libraryAsOf, total: earlier.map(summary.continuing) ?? summary
        )

        lastSummary = summary
        progress = BackupProgress(
            completed: summary.attemptedCount,
            total: summary.total,
            downloaded: summary.downloaded,
            skipped: summary.skipped,
            failed: summary.failures.count,
            bytesDownloaded: summary.bytesDownloaded,
            currentFile: ""
        )
        report(summary, wasStopped: wasStopped, model: model)
    }

    private func report(_ summary: BackupSummary, wasStopped: Bool, model: AppModel) {
        var notes: [String] = []
        if summary.savedReduced > 0 {
            let count = summary.savedReduced
            notes.append("\(count.formatted()) saved at reduced size, because Flickr didn\u{2019}t offer the original.")
        }
        if let recordError = summary.recordError {
            notes.append(HardenedSession.redactSensitiveText(recordError))
        }

        if wasStopped {
            let failures = summary.failures.isEmpty ? "" : ", \(summary.failures.count.formatted()) failed"
            let reason = summary.stopReason.map { " \($0.localizedDescription)" } ?? ""
            let saved = "\(summary.succeededCount.formatted()) of \(summary.total.formatted()) photos saved\(failures)."
            let message = ["Backup stopped\(reason.isEmpty ? ":" : ".\(reason)") \(saved) Start it again to get the rest."] + notes
            let isProblem = !summary.failures.isEmpty || summary.stopReason != nil || summary.recordError != nil
            model.report(message.joined(separator: " "), kind: isProblem ? .failure : .info)
            return
        }

        var parts: [String] = []
        if summary.downloaded > 0 { parts.append("\(summary.downloaded) downloaded") }
        if summary.skipped > 0 { parts.append("\(summary.skipped) skipped") }
        if !summary.failures.isEmpty { parts.append("\(summary.failures.count) failed") }
        let detail = parts.isEmpty ? "Nothing to export." : parts.joined(separator: ", ") + "."
        model.report(
            (["Backup finished: \(detail)"] + notes).joined(separator: " "),
            kind: summary.failures.isEmpty && summary.recordError == nil ? .success : .failure
        )
    }
}

extension BackupRun.Scope {
    /// Names the backup in its manifest.
    var name: String {
        switch self {
        case .selected: "Selected Photos"
        case let .album(album): "Album: \(album?.title ?? "")"
        case .fullLibrary: "Entire Library"
        }
    }
}

/// The folder a backup goes to, remembered between launches.
enum BackupDestination: Equatable {
    case available(URL)
    /// The last folder can't be found, most likely because its drive isn't connected.
    case missing(path: String)

    /// Where to go if no folder was ever chosen. In the App Sandbox, only folders that the user picks can
    /// be written to, so there is none.
    static func fallback(isSandboxed: Bool = isSandboxed) -> URL? {
        isSandboxed ? nil : FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    /// macOS sets this for every sandboxed app.
    static let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// - Parameters:
    ///   - bookmark: preferred, because it still finds a folder that was moved or renamed.
    ///   - fallback: where to go if no folder was ever chosen.
    static func restore(bookmark: Data?, path: String, fallback: URL?) -> (BackupDestination?, isStale: Bool) {
        var lastPath = path
        if let bookmark {
            var isStale = false
            let resolved = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale
            )
            if let resolved, exists(resolved) { return (.available(resolved), isStale) }
            lastPath = resolved?.path(percentEncoded: false)
                ?? URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path ?? path
        }
        if !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if exists(url) { return (.available(url), false) }
        }
        if bookmark != nil || !path.isEmpty { return (.missing(path: lastPath), false) }
        return (fallback.map(Self.available), false)
    }

    private static func exists(_ folder: URL) -> Bool {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: folder.path)
    }
}

private final class BackupProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: CFAbsoluteTime = 0
    private var finished = false

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    func shouldEmit(completed: Int, total: Int) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        if completed >= total || now - lastEmit >= 0.1 {
            lastEmit = now
            return true
        }
        return false
    }
}
