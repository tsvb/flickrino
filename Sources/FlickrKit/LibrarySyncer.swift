import Foundation
import Synchronization

public extension FlickrClient {
    /// Fetches photos created or modified since `minDate` (`flickr.photos.recentlyUpdated`).
    /// Used for 1-call incremental syncs of the local SQLite index.
    func recentlyUpdatedPhotos(
        minDate: Date,
        page: Int = 1,
        perPage: Int = 500
    ) async throws -> PhotoPage {
        _ = try requireToken()
        let json = try await call("flickr.photos.recentlyUpdated", [
            "min_date": String(Int(minDate.timeIntervalSince1970)),
            "extras": Self.photoExtras,
            "per_page": String(perPage),
            "page": String(page),
        ])
        return try Self.page(from: json["photos"])
    }

    /// One page of the account's photo IDs without `extras`, plus Flickr's own count of the library.
    func myPhotoIDs(page: Int, perPage: Int = 500) async throws -> (ids: [String], pages: Int, total: Int) {
        let token = try requireToken()
        let container = try await call("flickr.people.getPhotos", [
            "user_id": token.userID,
            "per_page": String(perPage),
            "page": String(page),
        ])["photos"]
        guard let total = container["total"].int else {
            throw FlickrError.malformedResponse("photo list has no total")
        }
        return (container["photo"].array.compactMap { $0["id"].string }, container["pages"].int ?? 1, total)
    }

    /// Lightweight membership fetch: returns every photo ID in an album in order,
    /// without requesting heavy `extras` fields.
    func albumPhotoIDs(inAlbum albumID: String) async throws -> [String] {
        var ids: [String] = []
        var page = 1
        var totalPages = 1

        repeat {
            try Task.checkCancellation()
            let json = try await call("flickr.photosets.getPhotos", [
                "photoset_id": albumID,
                "per_page": "500",
                "page": String(page),
            ])
            let container = json["photoset"]
            let pageIDs = container["photo"].array.compactMap { $0["id"].string }
            if pageIDs.isEmpty { break }
            ids.append(contentsOf: pageIDs)
            totalPages = min(container["pages"].int ?? 1, LibrarySyncer.maxRemotePages)
            page += 1
        } while page <= totalPages

        return ids
    }
}

public struct SyncProgress: Sendable {
    public enum Phase: Sendable {
        case checking
        case fetchingPhotos(loaded: Int, total: Int)
        case syncingAlbums(done: Int, total: Int)
        case indexingExif
        case completed(IndexStats)
    }

    public var phase: Phase

    public init(phase: Phase) {
        self.phase = phase
    }

    public var label: String {
        switch phase {
        case .checking:
            return "Checking for updates…"
        case let .fetchingPhotos(loaded, total):
            return total > 0 ? "Indexing \(loaded.formatted()) / \(total.formatted()) photos…" : "Indexing photos…"
        case let .syncingAlbums(done, total):
            return "Syncing albums \(done)/\(total)…"
        case .indexingExif:
            return "Indexing EXIF…"
        case let .completed(stats):
            return "\(stats.photoCount.formatted()) photos indexed"
        }
    }

    public var fraction: Double? {
        switch phase {
        case let .fetchingPhotos(loaded, total) where total > 0:
            return min(1.0, Double(loaded) / Double(total))
        case let .syncingAlbums(done, total) where total > 0:
            return min(1.0, Double(done) / Double(total))
        default:
            return nil
        }
    }
}

/// Synchronizes a Flickr account into the local SQLite FTS5 `LibraryIndex`.
///
/// - **First run / Rebuild:** Fetches all photos at `per_page=500` (3 pages concurrently),
///   streams each page straight into SQLite without pinning pages in RAM, syncs album memberships,
///   and ingests cached EXIF.
/// - **Subsequent runs:** Uses `flickr.photos.recentlyUpdated` (usually 1 API call), only
///   re-syncs albums whose item counts changed, and only ingests unchecked EXIF records.
///   `recentlyUpdated` never mentions deleted photos, so the library's total is compared too, and
///   the full ID list is read only when the index holds more photos than Flickr does.
public enum LibrarySyncer {
    /// Hard safety ceiling on remote pagination counts to guard against malformed or adversarial responses.
    public static let maxRemotePages = 10_000

    public static func sync(
        client: FlickrClient,
        index: LibraryIndex,
        exifCache: ExifCache? = nil,
        forceFull: Bool = false,
        onPageIndexed: (@Sendable () async -> Void)? = nil,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws -> IndexStats {
        let token = try client.requireToken()
        var stats = try await index.stats()

        // If the user switched Flickr accounts, wipe both the SQLite index and EXIF cache cleanly first.
        if let existingUser = stats.userID, existingUser != token.userID {
            try await index.clear()
            await exifCache?.clear()
            stats = try await index.stats()
        }

        let needsFull = forceFull || stats.lastFullSync == nil
        let syncStartedAt = Date()
        let didChange: Bool

        if needsFull {
            try await fullSync(
                client: client,
                userID: token.userID,
                index: index,
                exifCache: exifCache,
                syncStartedAt: syncStartedAt,
                onPageIndexed: onPageIndexed,
                onProgress: onProgress
            )
            didChange = true
        } else {
            let since = (stats.lastIncrementalSync ?? stats.lastFullSync ?? Date.distantPast)
                .addingTimeInterval(-60) // 60s overlap buffer against clock skew
            didChange = try await incrementalSync(
                client: client,
                userID: token.userID,
                since: since,
                index: index,
                exifCache: exifCache,
                syncStartedAt: syncStartedAt,
                onProgress: onProgress
            )
        }

        var finalStats = try await index.stats()
        finalStats.lastSyncHadChanges = didChange
        onProgress(SyncProgress(phase: .completed(finalStats)))
        return finalStats
    }

    private static var incompleteListing: FlickrError {
        .malformedResponse("Flickr returned an incomplete photo list. Nothing was removed; try syncing again.")
    }

    private static func fullSync(
        client: FlickrClient,
        userID: String,
        index: LibraryIndex,
        exifCache: ExifCache?,
        syncStartedAt: Date,
        onPageIndexed: (@Sendable () async -> Void)?,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws {
        onProgress(SyncProgress(phase: .fetchingPhotos(loaded: 0, total: 0)))

        async let albumsTask = client.albums()
        async let firstPageTask = client.myPhotos(page: 1, perPage: 500)
        let (albums, firstPage) = try await (albumsTask, firstPageTask)
        guard !firstPage.photos.isEmpty || firstPage.total == 0 else { throw incompleteListing }

        try await index.replaceAlbums(albums)
        try await index.upsertPhotos(firstPage.photos)
        try await index.setMetaValue(userID, for: "user_id")

        var seenIDs = Set(firstPage.photos.map(\.id))
        var loadedCount = firstPage.photos.count
        let totalExpected = max(firstPage.total, loadedCount)
        onProgress(SyncProgress(phase: .fetchingPhotos(loaded: loadedCount, total: totalExpected)))
        if let onPageIndexed { await onPageIndexed() }

        let cappedPages = min(firstPage.pages, maxRemotePages)
        if cappedPages > 1, !firstPage.photos.isEmpty {
            let remainingPages = Array(2...cappedPages)
            let firstEmptyPage = Mutex<Int?>(nil)
            let outcomes = await runConcurrent(remainingPages, maxConcurrent: 3) { page -> Result<[String], Error> in
                if let emptyAt = firstEmptyPage.withLock({ $0 }), page >= emptyAt {
                    return .success([])
                }
                do {
                    try Task.checkCancellation()
                    let pageResult = try await client.myPhotos(page: page, perPage: 500)
                    if pageResult.photos.isEmpty {
                        firstEmptyPage.withLock { current in
                            if current == nil || page < current! { current = page }
                        }
                        return .success([])
                    }
                    try await index.upsertPhotos(pageResult.photos)
                    return .success(pageResult.photos.map(\.id))
                } catch {
                    return .failure(error)
                }
            } onResult: { outcome, _, _ in
                if case let .success(ids) = outcome, !ids.isEmpty {
                    for id in ids { seenIDs.insert(id) }
                    loadedCount += ids.count
                    onProgress(SyncProgress(phase: .fetchingPhotos(loaded: loadedCount, total: totalExpected)))
                }
            }

            // Propagate the first error if any fetch or SQLite upsert failed so we never prune valid photos.
            for outcome in outcomes {
                if case let .failure(error) = outcome {
                    throw error
                }
            }

            // A blank page in the middle of the listing is a bad response, not the end of the library.
            // Pruning on it would delete real photos along with their saved EXIF and AI results.
            if let emptyAt = firstEmptyPage.withLock({ $0 }), emptyAt < cappedPages, seenIDs.count < firstPage.total {
                throw incompleteListing
            }
        }

        try Task.checkCancellation()
        _ = try await removePhotosGoneFromFlickr(
            seenIDs: seenIDs,
            isListingComplete: seenIDs.count >= firstPage.total,
            client: client,
            index: index,
            syncStartedAt: syncStartedAt
        )

        if !albums.isEmpty {
            try await syncAlbumMemberships(
                albums: albums,
                client: client,
                index: index,
                onProgress: onProgress
            )
        }

        if let exifCache {
            let uncheckedIDs = try await index.uncheckedExifPhotoIDs()
            if !uncheckedIDs.isEmpty {
                let cachedExif = await exifCache.allEntries(for: uncheckedIDs)
                if !cachedExif.isEmpty {
                    onProgress(SyncProgress(phase: .indexingExif))
                    try await index.updateExif(cachedExif)
                }
            }
        }

        // Cancellation stops paging without raising an error, so check before moving the watermark.
        try Task.checkCancellation()
        let ts = String(syncStartedAt.timeIntervalSince1970)
        try await index.setMetaValue(userID, for: "user_id")
        try await index.setMetaValue(ts, for: "last_full_sync")
        try await index.setMetaValue(ts, for: "last_incremental_sync")
        try? await index.optimize()
    }

    private static func incrementalSync(
        client: FlickrClient,
        userID: String,
        since: Date,
        index: LibraryIndex,
        exifCache: ExifCache?,
        syncStartedAt: Date,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws -> Bool {
        onProgress(SyncProgress(phase: .checking))

        async let albumsTask = client.albums()
        async let firstUpdatesTask = client.recentlyUpdatedPhotos(minDate: since, page: 1, perPage: 500)
        async let remoteTotalTask = try? client.myPhotoIDs(page: 1, perPage: 1).total
        let (albums, firstUpdates) = try await (albumsTask, firstUpdatesTask)

        var updatedCount = firstUpdates.photos.count
        let totalExpected = max(firstUpdates.total, updatedCount)
        if !firstUpdates.photos.isEmpty {
            try await index.upsertPhotos(firstUpdates.photos)
            onProgress(SyncProgress(phase: .fetchingPhotos(loaded: updatedCount, total: totalExpected)))
        }

        let cappedPages = min(firstUpdates.pages, maxRemotePages)
        if cappedPages > 1, !firstUpdates.photos.isEmpty {
            let remainingPages = Array(2...cappedPages)
            let firstEmptyPage = Mutex<Int?>(nil)
            let outcomes = await runConcurrent(remainingPages, maxConcurrent: 3) { page -> Result<Int, Error> in
                if let emptyAt = firstEmptyPage.withLock({ $0 }), page >= emptyAt {
                    return .success(0)
                }
                do {
                    try Task.checkCancellation()
                    let next = try await client.recentlyUpdatedPhotos(minDate: since, page: page, perPage: 500)
                    if next.photos.isEmpty {
                        firstEmptyPage.withLock { current in
                            if current == nil || page < current! { current = page }
                        }
                        return .success(0)
                    }
                    try await index.upsertPhotos(next.photos)
                    return .success(next.photos.count)
                } catch {
                    return .failure(error)
                }
            } onResult: { outcome, _, _ in
                if case let .success(count) = outcome, count > 0 {
                    updatedCount += count
                    onProgress(SyncProgress(phase: .fetchingPhotos(loaded: updatedCount, total: max(totalExpected, updatedCount))))
                }
            }

            for outcome in outcomes {
                if case let .failure(error) = outcome {
                    throw error
                }
            }
        }

        var removedCount = 0
        if let remoteTotal = await remoteTotalTask {
            removedCount = try await removeDeletedPhotos(
                remoteTotal: remoteTotal,
                client: client,
                index: index,
                syncStartedAt: syncStartedAt
            )
        }

        let previousAlbums = try await index.loadAlbums()
        let albumsChanged = previousAlbums != albums
        let existingCounts = try await index.indexedAlbumCounts()
        if albumsChanged {
            try await index.replaceAlbums(albums)
        }

        // Only re-fetch memberships for albums that are new or whose item count changed.
        let changedAlbums = albums.filter { album in
            existingCounts[album.id] != album.totalCount
        }
        if !changedAlbums.isEmpty {
            try await syncAlbumMemberships(
                albums: changedAlbums,
                client: client,
                index: index,
                onProgress: onProgress
            )
        }

        var exifUpdated = false
        if let exifCache {
            let uncheckedIDs = try await index.uncheckedExifPhotoIDs()
            if !uncheckedIDs.isEmpty {
                let toIngest = await exifCache.allEntries(for: uncheckedIDs)
                if !toIngest.isEmpty {
                    onProgress(SyncProgress(phase: .indexingExif))
                    try await index.updateExif(toIngest)
                    exifUpdated = true
                }
            }
        }

        // Cancellation stops paging without raising an error, so check before moving the watermark.
        try Task.checkCancellation()
        let ts = String(syncStartedAt.timeIntervalSince1970)
        try await index.setMetaValue(userID, for: "user_id")
        try await index.setMetaValue(ts, for: "last_incremental_sync")
        return updatedCount > 0 || removedCount > 0 || !changedAlbums.isEmpty || albumsChanged || exifUpdated
    }

    // MARK: - Photos Deleted on flickr.com

    static let deletionCheckKey = "deletion_check"
    private static let maxDeletionProbes = 50

    /// Finds photos deleted on flickr.com since the last sync. Costs nothing when the counts agree.
    /// A failed listing is not a sync failure: nothing is removed and the next sync tries again.
    private static func removeDeletedPhotos(
        remoteTotal: Int,
        client: FlickrClient,
        index: LibraryIndex,
        syncStartedAt: Date
    ) async throws -> Int {
        let localCount = try await index.photoCount()
        guard localCount > remoteTotal else { return 0 }

        // Flickr's total can stay slightly off for good. Without this, that would mean relisting the
        // whole library on every launch.
        let mismatch = "\(localCount)/\(remoteTotal)"
        guard try await index.metaValue(for: deletionCheckKey) != mismatch else { return 0 }

        do {
            let first = try await client.myPhotoIDs(page: 1)
            var seenIDs = Set(first.ids)
            var isConsistent = true
            let lastPage = min(first.pages, maxRemotePages)
            if lastPage > 1, !first.ids.isEmpty {
                let outcomes = await runConcurrent(Array(2...lastPage), maxConcurrent: 3) { page -> Result<(ids: [String], pages: Int, total: Int), Error> in
                    do {
                        return .success(try await client.myPhotoIDs(page: page))
                    } catch {
                        return .failure(error)
                    }
                } onResult: { _, _, _ in }
                try Task.checkCancellation()
                for outcome in outcomes {
                    let page = try outcome.get()
                    seenIDs.formUnion(page.ids)
                    // A changed total means the pages shifted while they were being read.
                    if page.total != first.total { isConsistent = false }
                }
            }

            let result = try await removePhotosGoneFromFlickr(
                seenIDs: seenIDs,
                isListingComplete: isConsistent && seenIDs.count >= first.total,
                client: client,
                index: index,
                syncStartedAt: syncStartedAt
            )
            if result.isConclusive {
                let remaining = localCount - result.removed
                try await index.setMetaValue(
                    remaining > remoteTotal ? "\(remaining)/\(remoteTotal)" : nil,
                    for: deletionCheckKey
                )
            }
            return result.removed
        } catch {
            try Task.checkCancellation()
            if error is LibraryIndexError { throw error }
            return 0
        }
    }

    /// Removes indexed photos that are missing from a listing, after asking Flickr about them directly.
    ///
    /// A listing alone is not proof: a photo can slip between two pages, and a bad response can look
    /// like an empty library. The local row also holds AI results that cost money to recreate, so up to
    /// `maxDeletionProbes` photos are looked up, and the rest go only if every one of those is gone.
    private static func removePhotosGoneFromFlickr(
        seenIDs: Set<String>,
        isListingComplete: Bool,
        client: FlickrClient,
        index: LibraryIndex,
        syncStartedAt: Date
    ) async throws -> (removed: Int, isConclusive: Bool) {
        let candidates = try await index.photoIDs(notIn: seenIDs, lastWrittenBefore: syncStartedAt)
        guard !candidates.isEmpty else { return (0, true) }

        let step = max(1, (candidates.count + maxDeletionProbes - 1) / maxDeletionProbes)
        let probes = stride(from: 0, to: candidates.count, by: step).map { candidates[$0] }
        let answers = await runConcurrent(probes, maxConcurrent: 3) { id -> (id: String, isGone: Bool?) in
            do {
                _ = try await client.info(for: id)
                return (id, false)
            } catch let FlickrError.api(code, _) where code == 1 {
                return (id, true)
            } catch {
                return (id, nil)
            }
        } onResult: { _, _, _ in }
        try Task.checkCancellation()

        let confirmed = answers.filter { $0.isGone == true }.map(\.id)
        let removeAll = isListingComplete && confirmed.count == probes.count
        let gone = removeAll ? candidates : confirmed
        try await index.deletePhotos(gone)
        let everyCandidateChecked = probes.count == candidates.count && !answers.contains { $0.isGone == nil }
        return (gone.count, removeAll || everyCandidateChecked)
    }

    private static func syncAlbumMemberships(
        albums: [Album],
        client: FlickrClient,
        index: LibraryIndex,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws {
        let total = albums.count
        onProgress(SyncProgress(phase: .syncingAlbums(done: 0, total: total)))
        let outcomes = await runConcurrent(albums, maxConcurrent: 4) { album -> Result<Void, Error> in
            do {
                try Task.checkCancellation()
                let ids = try await client.albumPhotoIDs(inAlbum: album.id)
                try await index.replaceAlbumMembership(albumID: album.id, photoIDs: ids)
                return .success(())
            } catch {
                return .failure(error)
            }
        } onResult: { _, done, _ in
            onProgress(SyncProgress(phase: .syncingAlbums(done: done, total: total)))
        }

        for outcome in outcomes {
            if case let .failure(error) = outcome {
                throw error
            }
        }
    }
}
