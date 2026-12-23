import Foundation

/// Serializes remote Flickr + local SQLite mutations per photo ID so concurrent
/// manual edits, bulk jobs, and AI Vision auto-apply never race on full-replace
/// endpoints (`setMeta`, `setTags`) or overwrite each other with stale snapshots.
actor PhotoMutationCoordinator {
    private var tails: [String: Task<Void, Never>] = [:]

    /// Runs `work` strictly serialized after any in-flight mutation for `photoID`.
    func serialized<T: Sendable>(
        for photoID: String,
        _ work: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let previous = tails[photoID]
        let workTask = Task<T, Error> {
            if let previous {
                await previous.value
            }
            try Task.checkCancellation()
            return try await work()
        }
        let barrier = Task<Void, Never> {
            _ = try? await workTask.value
        }
        tails[photoID] = barrier
        defer {
            if tails[photoID] == barrier {
                tails[photoID] = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await workTask.value
        } onCancel: {
            workTask.cancel()
        }
    }
}
