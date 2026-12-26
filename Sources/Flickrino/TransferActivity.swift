import Foundation

/// The uploads and backups in progress. Each keeps the Mac from going to sleep while it runs, and all
/// of them can be stopped at once when the account they belong to signs out.
@MainActor
final class TransferActivity {
    /// Photos uploaded or matched since the app opened, so an unconfirmed upload is never taken for one of them.
    var uploadedPhotoIDs: Set<String> = []

    private var stops: [UUID: () -> Void] = [:]

    /// Runs `work`, stopping it if the calling task is canceled or `stopAll` is called.
    func run<Result: Sendable>(_ reason: String, _ work: @escaping @MainActor () async -> Result) async -> Result {
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: reason)
        let id = UUID()
        let task = Task { await work() }
        stops[id] = { task.cancel() }
        defer {
            stops[id] = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func stopAll() {
        for stop in stops.values { stop() }
    }
}
