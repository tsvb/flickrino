import Foundation

/// The uploads and backups in progress. Each keeps the Mac from going to sleep while it runs, and all
/// of them can be stopped at once when the account they belong to signs out.
@MainActor
final class TransferActivity {
    /// Photos uploaded or matched since the app opened, so an unconfirmed upload is never taken for one of them.
    var uploadedPhotoIDs: Set<String> = []

    private var running: [UUID: (label: String, stop: () -> Void)] = [:]

    /// A sentence to show before quitting, if that would interrupt anything.
    var unfinished: String? {
        let labels = Set(running.values.map(\.label)).sorted()
        return labels.isEmpty ? nil : labels.map { "\($0) isn\u{2019}t finished." }.joined(separator: " ")
    }

    /// Runs `work`, stopping it if the calling task is canceled or `stopAll` is called.
    func run<Result: Sendable>(_ label: String, _ work: @escaping @MainActor () async -> Result) async -> Result {
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: label)
        let id = UUID()
        let task = Task { await work() }
        running[id] = (label, { task.cancel() })
        defer {
            running[id] = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func stopAll() {
        for transfer in running.values { transfer.stop() }
    }
}
