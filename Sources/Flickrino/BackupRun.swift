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

    private(set) var isPreparingPlan = false
    private(set) var isRunning = false
    private(set) var progress: BackupProgress?
    private(set) var failedPlanItems: [BackupPlanItem] = []
    private(set) var lastSummary: BackupSummary?

    var isBusy: Bool { isRunning || isPreparingPlan }

    /// - Parameter retryFailuresOnly: repeats only what failed last time, ignoring `scope`.
    func start(
        scope: Scope,
        into destination: URL,
        size: PhotoSize,
        skipExisting: Bool,
        writeSidecars: Bool,
        organizeByAlbum: Bool,
        retryFailuresOnly: Bool = false,
        model: AppModel
    ) async {
        guard let client = model.client else { return }

        let plan: [BackupPlanItem]
        if retryFailuresOnly, !failedPlanItems.isEmpty {
            plan = failedPlanItems
        } else {
            isPreparingPlan = true
            let built: [BackupPlanItem]
            do {
                switch scope {
                case .selected:
                    built = try await model.buildBackupPlan(
                        album: nil,
                        fullLibrary: false,
                        organizeIntoAlbumFolders: false
                    )
                case let .album(album):
                    built = try await model.buildBackupPlan(
                        album: album,
                        fullLibrary: false,
                        organizeIntoAlbumFolders: organizeByAlbum
                    )
                case .fullLibrary:
                    built = try await model.buildBackupPlan(
                        album: nil,
                        fullLibrary: true,
                        organizeIntoAlbumFolders: organizeByAlbum
                    )
                }
            } catch {
                isPreparingPlan = false
                if !(error is CancellationError), !Task.isCancelled {
                    let reason = HardenedSession.redactSensitiveText(error.localizedDescription)
                    model.report("Backup not started: couldn\u{2019}t list every photo. \(reason)", kind: .failure)
                }
                return
            }
            isPreparingPlan = false
            guard !Task.isCancelled else { return }
            plan = built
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
            organizeIntoAlbumFolders: scope != .selected && organizeByAlbum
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
        let exporter = BackupExporter(client: client)
        let summary = await exporter.export(
            plan: plan,
            into: destination,
            options: options,
            exifByPhotoID: exifSnapshot,
            visionByPhotoID: visionSnapshot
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

        if wasStopped {
            let failures = summary.failures.isEmpty ? "" : ", \(summary.failures.count.formatted()) failed"
            model.report(
                "Backup stopped: \(summary.succeededCount.formatted()) of \(summary.total.formatted()) photos saved\(failures). Start it again to get the rest.",
                kind: summary.failures.isEmpty ? .info : .failure
            )
            return
        }

        var parts: [String] = []
        if summary.downloaded > 0 { parts.append("\(summary.downloaded) downloaded") }
        if summary.skipped > 0 { parts.append("\(summary.skipped) skipped") }
        if !summary.failures.isEmpty { parts.append("\(summary.failures.count) failed") }
        let detail = parts.isEmpty ? "Nothing to export." : parts.joined(separator: ", ") + "."
        model.report(
            "Backup finished: \(detail)",
            kind: summary.failures.isEmpty ? .success : .failure
        )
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
