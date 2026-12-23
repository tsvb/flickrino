import Foundation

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
        return Self.page(from: json["photos"])
    }

    /// Lightweight membership fetch: returns every photo ID in an album in order,
    /// without requesting heavy `extras` fields.
    func albumPhotoIDs(inAlbum albumID: String) async throws -> [String] {
        var ids: [String] = []
        var page = 1
        var totalPages = 1

        repeat {
            let json = try await call("flickr.photosets.getPhotos", [
                "photoset_id": albumID,
                "per_page": "500",
                "page": String(page),
            ])
            let container = json["photoset"]
            let pageIDs = container["photo"].array.compactMap { $0["id"].string }
            ids.append(contentsOf: pageIDs)
            totalPages = container["pages"].int ?? 1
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
///   syncs album memberships without heavy extras, and ingests cached EXIF.
/// - **Subsequent runs:** Uses `flickr.photos.recentlyUpdated` (usually 1 API call) and only
///   re-syncs albums whose item counts changed.
public enum LibrarySyncer {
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

        // If the user switched Flickr accounts, wipe the old index cleanly first.
        if let existingUser = stats.userID, existingUser != token.userID {
            try await index.clear()
            stats = try await index.stats()
        }

        let needsFull = forceFull || stats.lastFullSync == nil
        let syncStartedAt = Date()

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
        } else {
            let since = (stats.lastIncrementalSync ?? stats.lastFullSync ?? Date.distantPast)
                .addingTimeInterval(-60) // 60s overlap buffer against clock skew
            try await incrementalSync(
                client: client,
                userID: token.userID,
                since: since,
                index: index,
                exifCache: exifCache,
                syncStartedAt: syncStartedAt,
                onProgress: onProgress
            )
        }

        let finalStats = try await index.stats()
        onProgress(SyncProgress(phase: .completed(finalStats)))
        return finalStats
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

        try await index.replaceAlbums(albums)
        try await index.upsertPhotos(firstPage.photos)
        try await index.setMetaValue(userID, for: "user_id")

        var seenIDs = Set(firstPage.photos.map(\.id))
        var loadedCount = firstPage.photos.count
        let totalExpected = max(firstPage.total, loadedCount)
        onProgress(SyncProgress(phase: .fetchingPhotos(loaded: loadedCount, total: totalExpected)))
        if let onPageIndexed { await onPageIndexed() }

        if firstPage.pages > 1 {
            let remainingPages = Array(2...firstPage.pages)
            let outcomes = await runConcurrent(remainingPages, maxConcurrent: 3) { page -> Result<PhotoPage, Error> in
                do {
                    return .success(try await client.myPhotos(page: page, perPage: 500))
                } catch {
                    return .failure(error)
                }
            } onResult: { outcome, _, _ in
                if case let .success(pageResult) = outcome {
                    try? await index.upsertPhotos(pageResult.photos)
                    for p in pageResult.photos { seenIDs.insert(p.id) }
                    loadedCount += pageResult.photos.count
                    onProgress(SyncProgress(phase: .fetchingPhotos(loaded: loadedCount, total: totalExpected)))
                }
            }

            // Propagate the first error if any page failed (so we don't mistakenly prune valid photos).
            for outcome in outcomes {
                if case let .failure(error) = outcome {
                    throw error
                }
            }
        }

        try Task.checkCancellation()
        try await index.deletePhotosNotIn(seenIDs)

        if !albums.isEmpty {
            try await syncAlbumMemberships(
                albums: albums,
                client: client,
                index: index,
                onProgress: onProgress
            )
        }

        if let exifCache {
            let cachedExif = await exifCache.allEntries()
            if !cachedExif.isEmpty {
                onProgress(SyncProgress(phase: .indexingExif))
                try await index.updateExif(cachedExif)
            }
        }

        let ts = String(syncStartedAt.timeIntervalSince1970)
        try await index.setMetaValue(userID, for: "user_id")
        try await index.setMetaValue(ts, for: "last_full_sync")
        try await index.setMetaValue(ts, for: "last_incremental_sync")
    }

    private static func incrementalSync(
        client: FlickrClient,
        userID: String,
        since: Date,
        index: LibraryIndex,
        exifCache: ExifCache?,
        syncStartedAt: Date,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws {
        onProgress(SyncProgress(phase: .checking))

        async let albumsTask = client.albums()
        async let firstUpdatesTask = client.recentlyUpdatedPhotos(minDate: since, page: 1, perPage: 500)
        let (albums, firstUpdates) = try await (albumsTask, firstUpdatesTask)

        var updatedCount = firstUpdates.photos.count
        if !firstUpdates.photos.isEmpty {
            try await index.upsertPhotos(firstUpdates.photos)
            onProgress(SyncProgress(phase: .fetchingPhotos(loaded: updatedCount, total: firstUpdates.total)))
        }

        if firstUpdates.pages > 1 {
            for page in 2...firstUpdates.pages {
                try Task.checkCancellation()
                let next = try await client.recentlyUpdatedPhotos(minDate: since, page: page, perPage: 500)
                try await index.upsertPhotos(next.photos)
                updatedCount += next.photos.count
                onProgress(SyncProgress(phase: .fetchingPhotos(loaded: updatedCount, total: next.total)))
            }
        }

        let existingCounts = try await index.indexedAlbumCounts()
        try await index.replaceAlbums(albums)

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

        if let exifCache {
            let stats = try await index.stats()
            let cachedCount = await exifCache.count
            if cachedCount > stats.exifIndexedCount {
                onProgress(SyncProgress(phase: .indexingExif))
                let entries = await exifCache.allEntries()
                try await index.updateExif(entries)
            }
        }

        let ts = String(syncStartedAt.timeIntervalSince1970)
        try await index.setMetaValue(userID, for: "user_id")
        try await index.setMetaValue(ts, for: "last_incremental_sync")
    }

    private static func syncAlbumMemberships(
        albums: [Album],
        client: FlickrClient,
        index: LibraryIndex,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws {
        let total = albums.count
        onProgress(SyncProgress(phase: .syncingAlbums(done: 0, total: total)))
        _ = await runConcurrent(albums, maxConcurrent: 4) { album -> (String, [String]?) in
            let ids = try? await client.albumPhotoIDs(inAlbum: album.id)
            return (album.id, ids)
        } onResult: { outcome, done, _ in
            if let ids = outcome.1 {
                try? await index.replaceAlbumMembership(albumID: outcome.0, photoIDs: ids)
            }
            onProgress(SyncProgress(phase: .syncingAlbums(done: done, total: total)))
        }
    }
}
