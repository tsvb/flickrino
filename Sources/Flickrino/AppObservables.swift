import Foundation
import Observation

/// Isolated `@Observable` store for transient activity overlays, bulk progress bars,
/// duplicate-scan progress, and reverse-geocoding progress.
///
/// Keeping high-frequency progress ticks off `AppModel` prevents grid cells, sidebars,
/// and inspectors from re-evaluating every time a background operation advances.
@MainActor
@Observable
final class ActivityProgressStore {
    private static let progressMinInterval: CFAbsoluteTime = 0.08 // ~12.5 Hz

    // MARK: Foreground / Bulk Operation Activity

    var busyMessage: String?
    var progress: Double?
    private(set) var activeRunCount: Int = 0
    /// Whether anything running can be stopped partway, and whether that was asked for already.
    private(set) var canStop = false
    private(set) var isStopping = false

    @ObservationIgnored
    private var activeRuns: [(id: UUID, label: String, stop: StopSignal?)] = []
    /// Keeps the Mac from going to sleep halfway through a long edit.
    @ObservationIgnored
    private var sleepAssertion: (any NSObjectProtocol)?
    @ObservationIgnored
    private var lastProgressUpdate: CFAbsoluteTime = 0

    // MARK: Duplicate & Burst Scan Activity

    var isScanningDuplicates = false
    /// The scan is only comparing likely copies, so the groups already shown can be dealt with meanwhile.
    var isDuplicateScanInBackground = false
    var isDuplicateScanBlocking: Bool { isScanningDuplicates && !isDuplicateScanInBackground }
    var duplicateScanLabel: String?
    var duplicateScanProgress: Double?

    @ObservationIgnored
    private var lastDuplicateProgressUpdate: CFAbsoluteTime = 0

    // MARK: Reverse Geocoding Activity

    var isGeocodingPlaces = false
    var geocodeStatusLabel: String?
    var geocodeProgress: Double?

    @ObservationIgnored
    private var lastGeocodeProgressUpdate: CFAbsoluteTime = 0

    // MARK: Overlapping Run Accounting

    /// Registers an active `AppModel.run(_:_:)` block so overlapping runs do not
    /// prematurely clear `busyMessage` or `progress` while another run is still active.
    func beginRun(label: String, stop: StopSignal? = nil) -> UUID {
        let id = UUID()
        activeRuns.append((id: id, label: label, stop: stop))
        activeRunsChanged()
        busyMessage = label
        if activeRunCount == 1 {
            lastProgressUpdate = 0
        }
        return id
    }

    /// Ends a previously registered run, restoring the previous active run's label if one
    /// remains in flight, or clearing `busyMessage` and `progress` when the count hits zero.
    func endRun(id: UUID) {
        if let idx = activeRuns.lastIndex(where: { $0.id == id }) {
            activeRuns.remove(at: idx)
        }
        activeRunsChanged()
        if let top = activeRuns.last {
            busyMessage = top.label
        } else {
            busyMessage = nil
            progress = nil
            lastProgressUpdate = 0
        }
    }

    /// Asks stoppable work to finish the photos it has started and leave the rest.
    func stopRuns() {
        for run in activeRuns { run.stop?.stop() }
        activeRunsChanged()
    }

    private func activeRunsChanged() {
        activeRunCount = activeRuns.count
        let signals = activeRuns.compactMap(\.stop)
        canStop = !signals.isEmpty
        isStopping = !signals.isEmpty && signals.allSatisfy(\.isStopped)
        if signals.isEmpty, let assertion = sleepAssertion {
            ProcessInfo.processInfo.endActivity(assertion)
            sleepAssertion = nil
        } else if !signals.isEmpty, sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: .userInitiated,
                reason: "Editing photos on Flickr"
            )
        }
    }

    /// Updates `progress` at most ~12 Hz (always flushing `nil`, `0`, `>= 1.0`, or `force: true`).
    func setProgressThrottled(_ value: Double?, force: Bool = false) {
        guard let value else {
            progress = nil
            lastProgressUpdate = 0
            return
        }
        let clamped = min(max(value, 0), 1)
        let now = CFAbsoluteTimeGetCurrent()
        if force || clamped <= 0 || clamped >= 1 || progress == nil || (now - lastProgressUpdate) >= Self.progressMinInterval {
            progress = clamped
            lastProgressUpdate = now
        }
    }

    /// Updates duplicate scan progress and label at most ~12 Hz.
    func setDuplicateScanProgressThrottled(
        _ value: Double?,
        label: String? = nil,
        force: Bool = false
    ) {
        guard let value else {
            duplicateScanProgress = nil
            if let label { duplicateScanLabel = label }
            lastDuplicateProgressUpdate = 0
            return
        }
        let clamped = min(max(value, 0), 1)
        let now = CFAbsoluteTimeGetCurrent()
        if force || clamped <= 0 || clamped >= 1 || duplicateScanProgress == nil || (now - lastDuplicateProgressUpdate) >= Self.progressMinInterval {
            duplicateScanProgress = clamped
            if let label { duplicateScanLabel = label }
            lastDuplicateProgressUpdate = now
        }
    }

    /// Updates reverse-geocoding progress and label at most ~12 Hz.
    func setGeocodeProgressThrottled(
        _ value: Double?,
        label: String? = nil,
        force: Bool = false
    ) {
        guard let value else {
            geocodeProgress = nil
            if let label { geocodeStatusLabel = label }
            lastGeocodeProgressUpdate = 0
            return
        }
        let clamped = min(max(value, 0), 1)
        let now = CFAbsoluteTimeGetCurrent()
        if force || clamped <= 0 || clamped >= 1 || geocodeProgress == nil || (now - lastGeocodeProgressUpdate) >= Self.progressMinInterval {
            geocodeProgress = clamped
            if let label { geocodeStatusLabel = label }
            lastGeocodeProgressUpdate = now
        }
    }

    /// Clears workspace scan/geocoding status (e.g. during sign-out).
    func resetWorkspaceActivities() {
        isScanningDuplicates = false
        isDuplicateScanInBackground = false
        duplicateScanLabel = nil
        duplicateScanProgress = nil
        lastDuplicateProgressUpdate = 0
        isGeocodingPlaces = false
        geocodeStatusLabel = nil
        geocodeProgress = nil
        lastGeocodeProgressUpdate = 0
    }
}

/// Isolated `@Observable` store for background SQLite index sync progress,
/// using a monotonic `syncGeneration` counter to discard late callbacks from
/// cancelled or finished sync runs.
@MainActor
@Observable
final class SyncStatusStore {
    private static let progressMinInterval: CFAbsoluteTime = 0.08 // ~12.5 Hz

    var isSyncingIndex = false
    var syncStatusLabel: String?
    var syncFraction: Double?
    private(set) var syncGeneration: UInt64 = 0

    @ObservationIgnored
    private var lastProgressUpdate: CFAbsoluteTime = 0

    /// Starts a new sync generation and marks the index as syncing.
    func beginSync(label: String) -> UInt64 {
        syncGeneration &+= 1
        isSyncingIndex = true
        syncStatusLabel = label
        syncFraction = nil
        lastProgressUpdate = 0
        return syncGeneration
    }

    /// Applies progress updates only if `generation` matches the currently active sync.
    func updateProgress(generation: UInt64, label: String, fraction: Double?) {
        guard generation == syncGeneration, isSyncingIndex else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let isTerminalOrPhaseChange = fraction == nil
            || (fraction ?? 0) >= 1.0
            || syncStatusLabel == nil
            || syncFraction == nil
        if isTerminalOrPhaseChange || (now - lastProgressUpdate) >= Self.progressMinInterval {
            syncStatusLabel = label
            syncFraction = fraction
            lastProgressUpdate = now
        }
    }

    /// Ends the sync only if `generation` is still the active generation.
    func endSync(generation: UInt64) {
        guard generation == syncGeneration else { return }
        isSyncingIndex = false
        syncStatusLabel = nil
        syncFraction = nil
        lastProgressUpdate = 0
    }

    /// Immediately invalidates any in-flight sync callbacks (e.g. on sign-out or rebuild).
    func cancelSync() {
        syncGeneration &+= 1
        isSyncingIndex = false
        syncStatusLabel = nil
        syncFraction = nil
        lastProgressUpdate = 0
    }
}
