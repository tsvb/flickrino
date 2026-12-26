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
        let (json, serverDate) = try await callWithDate("flickr.photos.recentlyUpdated", [
            "min_date": String(Int(minDate.timeIntervalSince1970)),
            "extras": Self.photoExtras,
            "per_page": String(perPage),
            "page": String(page),
        ])
        var result = try Self.page(from: json["photos"])
        result.serverDate = serverDate
        return result
    }

    /// One page of the account's photo IDs without `extras`, plus Flickr's own count of the library.
    func myPhotoIDs(page: Int, perPage: Int = 500) async throws -> (ids: [String], pages: Int, total: Int) {
        let token = try requireToken()
        let container = try await call("flickr.people.getPhotos", [
            "user_id": token.userID,
            "per_page": String(perPage),
            "page": String(page),
        ])["photos"]
        guard case let .array(entries) = container["photo"], let total = container["total"].int else {
            throw FlickrError.malformedResponse("photo list is missing")
        }
        return (entries.compactMap { $0["id"].string }, container["pages"].int ?? 1, total)
    }

    /// Lightweight membership fetch: returns every photo ID in an album in order,
    /// without requesting heavy `extras` fields. Throws rather than returning part of an album.
    func albumPhotoIDs(inAlbum albumID: String) async throws -> [String] {
        try await completeList(id: { $0 }) { page in
            let container = try await call("flickr.photosets.getPhotos", [
                "photoset_id": albumID,
                "per_page": "500",
                "page": String(page),
            ])["photoset"]
            guard case let .array(entries) = container["photo"] else {
                throw FlickrError.malformedResponse("album photo list is missing")
            }
            return (entries.compactMap { $0["id"].string }, container["pages"].int ?? 1, container["total"].int ?? 0)
        }
    }

    /// Reads every page of a list, or throws: if a photo is deleted meanwhile, the pages after it move up
    /// and one that is still there is never listed. The count tells, and reading again finds it.
    func completeList<Item>(
        id: (Item) -> String,
        isolation: isolated (any Actor)? = #isolation,
        page fetch: (Int) async throws -> (items: [Item], pages: Int, total: Int)
    ) async throws -> [Item] {
        var previous: (ids: Set<String>, total: Int)?
        for _ in 0..<3 {
            var items: [Item] = []
            var ids: Set<String> = []
            var total = 0
            var page = 1
            var lastPage = 1
            repeat {
                try Task.checkCancellation()
                let result = try await fetch(page)
                if page == 1 { total = result.total }
                for item in result.items where ids.insert(id(item)).inserted { items.append(item) }
                if result.items.isEmpty {
                    guard ids.count >= total else {
                        throw FlickrError.malformedResponse("Flickr returned an incomplete photo list")
                    }
                    break
                }
                lastPage = min(result.pages, LibrarySyncer.maxRemotePages)
                page += 1
            } while page <= lastPage

            if ids.count >= total { return items }
            // Flickr's count can stay slightly off for good. Finding the same photos twice settles it.
            if let previous, previous.ids == ids, previous.total == total, total - ids.count <= max(5, total / 1_000) {
                return items
            }
            previous = (ids, total)
        }
        throw FlickrError.malformedResponse("Flickr returned an incomplete photo list")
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
///   re-reads albums that changed plus a few not checked lately, and only ingests unchecked EXIF records.
///
/// Neither kind of listing can be taken at its word. Pages shift while they are being read, replies
/// come back blank, and `recentlyUpdated` never mentions deleted photos. So what was read is compared
/// with Flickr's own count, and the full list of IDs settles any difference.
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
        func run() async throws -> IndexStats {
            try await syncOnce(
                client: client, index: index, exifCache: exifCache, forceFull: forceFull,
                onPageIndexed: onPageIndexed, onProgress: onProgress
            )
        }
        do {
            return try await run()
        } catch let error as LibraryIndexError where error.isDamage {
            // The index starts a new file the next time it is used, so this fills it.
            return try await run()
        }
    }

    private static func syncOnce(
        client: FlickrClient,
        index: LibraryIndex,
        exifCache: ExifCache?,
        forceFull: Bool,
        onPageIndexed: (@Sendable () async -> Void)?,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws -> IndexStats {
        let token = try client.requireToken()
        var stats = try await index.stats()

        // If the user switched Flickr accounts, wipe both the SQLite index and EXIF cache cleanly first.
        var existingUser = stats.userID
        if existingUser == nil { existingUser = try await index.metaValue(for: LibraryIndex.salvagedUserKey) }
        if let existingUser, existingUser != token.userID {
            try await index.clear()
            await exifCache?.clear()
            stats = try await index.stats()
        }
        // Anything else that uses the index may find it damaged and start a new file, without an error
        // here. What this sync stored is gone then, so it must not record the library as complete.
        let file = await index.fileRevision

        let didChange: Bool
        if forceFull || stats.lastFullSync == nil {
            try await fullSync(
                client: client,
                userID: token.userID,
                index: index,
                file: file,
                exifCache: exifCache,
                onPageIndexed: onPageIndexed,
                onProgress: onProgress
            )
            didChange = true
        } else {
            didChange = try await incrementalSync(
                client: client,
                userID: token.userID,
                since: try await updatesSince(stats, index: index),
                index: index,
                file: file,
                exifCache: exifCache,
                onProgress: onProgress
            )
        }

        var finalStats = try await index.stats()
        finalStats.lastSyncHadChanges = didChange
        onProgress(SyncProgress(phase: .completed(finalStats)))
        return finalStats
    }

    private static func fullSync(
        client: FlickrClient,
        userID: String,
        index: LibraryIndex,
        file: Int,
        exifCache: ExifCache?,
        onPageIndexed: (@Sendable () async -> Void)?,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws {
        let startedAt = Date()
        onProgress(SyncProgress(phase: .fetchingPhotos(loaded: 0, total: 0)))

        async let albumsTask = updateAlbumList(client: client, index: index)
        async let firstPageTask = client.myPhotos(page: 1, perPage: 500)
        let (_, firstPage) = try await (albumsTask, firstPageTask)
        guard !firstPage.photos.isEmpty || firstPage.total == 0 else { throw incompleteListing }

        try await index.upsertPhotos(firstPage.photos, requestedAt: startedAt)
        try await index.setMetaValue(userID, for: "user_id", ifFileIs: file)
        if let onPageIndexed { await onPageIndexed() }

        var listing = try await readListing(startedAt: startedAt, firstPage: ListingPage(firstPage)) { page in
            let requestedAt = Date()
            let result = try await client.myPhotos(page: page, perPage: 500)
            try await index.upsertPhotos(result.photos, requestedAt: requestedAt)
            return ListingPage(result)
        } onProgress: { loaded, total in
            onProgress(SyncProgress(phase: .fetchingPhotos(loaded: loaded, total: total)))
        }

        if !listing.isComplete || listing.didTotalChange {
            let indexed = listing.ids
            listing = try await readUntilSettled { page in ListingPage(try await client.myPhotoIDs(page: page)) }
            try await fetchPhotos(listing.ids.subtracting(indexed), listedIn: listing, client: client, index: index)
        }
        let removal = try await removePhotosMissing(from: listing, client: client, index: index)
        if removal.isConclusive {
            try await recordLibraryCheck(total: listing.total, index: index, file: file)
        }

        // Paging can take minutes, so ask again rather than trust the list from the start.
        _ = try await updateAlbumList(client: client, index: index)
        _ = try await updateAlbumMemberships(all: true, client: client, index: index, onProgress: onProgress)
        _ = try await ingestCachedExif(exifCache, index: index, onProgress: onProgress)

        // Cancellation stops paging without raising an error, so check before moving the watermark.
        try Task.checkCancellation()
        try await index.setMetaValue(userID, for: "user_id", ifFileIs: file)
        try await index.setMetaValue(String(startedAt.timeIntervalSince1970), for: "last_full_sync", ifFileIs: file)
        try await recordUpdatesRead(startedAt: startedAt, serverDate: firstPage.serverDate, index: index, file: file)
        try? await index.optimize()
    }

    private static func incrementalSync(
        client: FlickrClient,
        userID: String,
        since: Date,
        index: LibraryIndex,
        file: Int,
        exifCache: ExifCache?,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws -> Bool {
        let startedAt = Date()
        onProgress(SyncProgress(phase: .checking))

        async let remoteTotalTask = client.myPhotoIDs(page: 1, perPage: 1).total
        let updates = try await readUntilSettled { page in
            let requestedAt = Date()
            let result = try await client.recentlyUpdatedPhotos(minDate: since, page: page, perPage: 500)
            try await index.upsertPhotos(result.photos, requestedAt: requestedAt)
            return ListingPage(result)
        } onProgress: { loaded, total in
            if loaded > 0 { onProgress(SyncProgress(phase: .fetchingPhotos(loaded: loaded, total: total))) }
        }

        let remoteTotal = try await remoteTotalTask
        var didReconcile = false
        var missingPhotosError: Error?
        do {
            didReconcile = try await reconcile(remoteTotal: remoteTotal, client: client, index: index, file: file)
        } catch {
            try Task.checkCancellation()
            if error is LibraryIndexError { throw error }
            // Photos deleted from Flickr can wait for the next sync. Missing ones can't: the index must
            // stop claiming to hold the whole library, or a backup made from it would leave them out.
            let known = error as? MissingPhotosError
            let isShort = try await index.photoCount() < remoteTotal
            if known != nil || isShort {
                try await index.setMetaValue(nil, for: "last_full_sync")
                missingPhotosError = known?.underlying ?? error
            }
        }

        let didAlbumListChange = try await updateAlbumList(client: client, index: index)
        let didMembershipChange = try await updateAlbumMemberships(
            all: false, client: client, index: index, onProgress: onProgress
        )
        let didIngestExif = try await ingestCachedExif(exifCache, index: index, onProgress: onProgress)

        // Cancellation stops paging without raising an error, so check before moving the watermark.
        try Task.checkCancellation()
        if let missingPhotosError { throw missingPhotosError }
        try await index.setMetaValue(userID, for: "user_id", ifFileIs: file)
        try await recordUpdatesRead(startedAt: startedAt, serverDate: updates.serverDate, index: index, file: file)
        return !updates.ids.isEmpty || didReconcile || didAlbumListChange || didMembershipChange || didIngestExif
    }

    private static func ingestCachedExif(
        _ exifCache: ExifCache?,
        index: LibraryIndex,
        onProgress: @Sendable (SyncProgress) -> Void
    ) async throws -> Bool {
        guard let exifCache else { return false }
        let uncheckedIDs = try await index.uncheckedExifPhotoIDs()
        guard !uncheckedIDs.isEmpty else { return false }
        let cached = await exifCache.allEntries(for: uncheckedIDs)
        guard !cached.isEmpty else { return false }
        onProgress(SyncProgress(phase: .indexingExif))
        try await index.updateExif(cached)
        return true
    }

    // MARK: - Where the Last Sync Left Off

    private static let updatesSinceKey = "updates_since"

    /// `recentlyUpdated` compares with Flickr's clock, so the starting point comes from there when it
    /// can. A Mac's clock may be off, which needs a wider overlap to not skip changes.
    private static func recordUpdatesRead(
        startedAt: Date, serverDate: Date?, index: LibraryIndex, file: Int
    ) async throws {
        let since = serverDate?.addingTimeInterval(-5 * 60) ?? startedAt.addingTimeInterval(-60 * 60)
        try await index.setMetaValue(String(since.timeIntervalSince1970), for: updatesSinceKey, ifFileIs: file)
        try await index.setMetaValue(String(startedAt.timeIntervalSince1970), for: "last_incremental_sync", ifFileIs: file)
    }

    private static func updatesSince(_ stats: IndexStats, index: LibraryIndex) async throws -> Date {
        if let saved = try await index.metaValue(for: updatesSinceKey).flatMap(Double.init), saved.isFinite {
            return Date(timeIntervalSince1970: saved)
        }
        return (stats.lastIncrementalSync ?? stats.lastFullSync ?? .distantPast).addingTimeInterval(-60 * 60)
    }

    // MARK: - Reading Listings

    private static var incompleteListing: FlickrError {
        .malformedResponse("Flickr returned an incomplete photo list. Nothing was removed; try syncing again.")
    }

    private struct ListingPage: Sendable {
        var ids: [String]
        var pages: Int
        var total: Int
        var serverDate: Date?

        init(_ page: PhotoPage) {
            ids = page.photos.map(\.id).filter { !$0.isEmpty }
            pages = page.pages
            total = page.total
            serverDate = page.serverDate
        }

        init(_ page: (ids: [String], pages: Int, total: Int)) {
            (ids, pages, total) = page
        }
    }

    private struct Listing {
        let startedAt: Date
        /// Flickr's count and clock when the read began.
        let total: Int
        let serverDate: Date?
        var pageByID: [String: Int] = [:]
        var didTotalChange = false
        var hasBlankPage = false

        var ids: Set<String> { Set(pageByID.keys) }

        /// New uploads join at the front, on a page already read. So this many distinct photos means
        /// all of those that existed when the read began, even if the pages shifted meanwhile.
        var isComplete: Bool { pageByID.count >= total }

        /// Flickr's count can stay slightly off for good. If a second read finds exactly the same photos
        /// with no page missing, the list is right and the count is not.
        func confirms(_ previous: Listing) -> Bool {
            !hasBlankPage && !pageByID.isEmpty && total == previous.total
                && total - pageByID.count <= max(5, total / 1_000)
                && ids == previous.ids
        }
    }

    /// Reads every page once. Check `isComplete` before relying on the result.
    private static func readListing(
        startedAt: Date = Date(),
        firstPage: ListingPage? = nil,
        fetch: @Sendable @escaping (Int) async throws -> ListingPage,
        onProgress: (_ loaded: Int, _ total: Int) -> Void = { _, _ in }
    ) async throws -> Listing {
        let first: ListingPage
        if let firstPage { first = firstPage } else { first = try await fetch(1) }
        var listing = Listing(startedAt: startedAt, total: first.total, serverDate: first.serverDate)

        func add(_ page: ListingPage, number: Int) {
            for id in page.ids { listing.pageByID[id] = number }
            if page.ids.isEmpty { listing.hasBlankPage = true }
            if page.total != first.total { listing.didTotalChange = true }
            onProgress(listing.pageByID.count, max(first.total, listing.pageByID.count))
        }
        add(first, number: 1)

        let lastPage = min(first.pages, maxRemotePages)
        guard lastPage > 1, !first.ids.isEmpty else { return listing }

        // Nothing follows a blank page, and one failure spoils the whole read.
        let stopAt = Mutex(Int.max)
        let outcomes = await runConcurrent(Array(2...lastPage), maxConcurrent: 3) { number -> Result<(Int, ListingPage)?, Error> in
            guard number < stopAt.withLock({ $0 }) else { return .success(nil) }
            do {
                try Task.checkCancellation()
                let page = try await fetch(number)
                if page.ids.isEmpty { stopAt.withLock { $0 = min($0, number) } }
                return .success((number, page))
            } catch {
                stopAt.withLock { $0 = 0 }
                return .failure(error)
            }
        } onResult: { outcome, _, _ in
            if case let .success((number, page)?) = outcome { add(page, number: number) }
        }
        try Task.checkCancellation()
        for outcome in outcomes { _ = try outcome.get() }
        return listing
    }

    /// Reads a listing until it accounts for every photo Flickr counts, or throws.
    private static func readUntilSettled(
        fetch: @Sendable @escaping (Int) async throws -> ListingPage,
        onProgress: (_ loaded: Int, _ total: Int) -> Void = { _, _ in }
    ) async throws -> Listing {
        var previous: Listing?
        for _ in 0..<3 {
            let listing = try await readListing(fetch: fetch, onProgress: onProgress)
            if listing.isComplete { return listing }
            if let previous, listing.confirms(previous) { return listing }
            previous = listing
        }
        throw incompleteListing
    }

    // MARK: - Comparing With Flickr's Count

    static let deletionCheckKey = "deletion_check"
    static let libraryCheckKey = "last_library_check"
    /// Equal counts can hide one photo too many and one too few, so the lists themselves are compared
    /// this often. Albums are re-read as often, in case a change left no trace in the album list.
    static let recheckInterval: TimeInterval = 7 * 24 * 60 * 60
    private static let maxDeletionProbes = 50

    /// Flickr listed photos that could not be fetched, so the index is known to lack them.
    private struct MissingPhotosError: Error {
        let underlying: Error
    }

    /// Adds photos the index missed and removes those deleted on flickr.com. Costs nothing when the
    /// counts agree and the last full comparison is recent. Returns whether anything changed.
    private static func reconcile(
        remoteTotal: Int, client: FlickrClient, index: LibraryIndex, file: Int
    ) async throws -> Bool {
        let difference = try await index.photoCount() - remoteTotal
        let lastCheck = try await index.metaValue(for: libraryCheckKey).flatMap(Double.init)
        let age = lastCheck.map { Date().timeIntervalSince1970 - $0 }
        if let age, (0..<recheckInterval).contains(age) {
            if difference == 0 {
                try await index.setMetaValue(nil, for: deletionCheckKey)
                return false
            }
            // Already looked into. Without this, a count that is off for good would mean relisting the
            // whole library on every launch.
            if try await index.metaValue(for: deletionCheckKey) == String(difference) { return false }
        }

        let listing = try await readUntilSettled { page in ListingPage(try await client.myPhotoIDs(page: page)) }
        let missing = listing.ids.subtracting(try await index.allPhotoIDs())
        do {
            try await fetchPhotos(missing, listedIn: listing, client: client, index: index)
        } catch where !(error is LibraryIndexError) {
            throw MissingPhotosError(underlying: error)
        }
        let removal = try await removePhotosMissing(from: listing, client: client, index: index)
        if removal.isConclusive {
            try await recordLibraryCheck(total: listing.total, index: index, file: file)
        }
        return !missing.isEmpty || removal.removed > 0
    }

    private static func recordLibraryCheck(total: Int, index: LibraryIndex, file: Int) async throws {
        let difference = try await index.photoCount() - total
        try await index.setMetaValue(difference == 0 ? nil : String(difference), for: deletionCheckKey, ifFileIs: file)
        try await index.setMetaValue(String(Date().timeIntervalSince1970), for: libraryCheckKey, ifFileIs: file)
    }

    /// Indexes photos that a listing mentions but paging skipped.
    private static func fetchPhotos(
        _ missing: Set<String>,
        listedIn listing: Listing,
        client: FlickrClient,
        index: LibraryIndex
    ) async throws {
        guard !missing.isEmpty else { return }
        let pages = Set(missing.compactMap { listing.pageByID[$0] }).sorted()
        let found = await runConcurrent(pages, maxConcurrent: 3) { page -> Result<[String], Error> in
            do {
                try Task.checkCancellation()
                let requestedAt = Date()
                let photos = try await client.myPhotos(page: page, perPage: 500).photos.filter { missing.contains($0.id) }
                try await index.upsertPhotos(photos, requestedAt: requestedAt)
                return .success(photos.map(\.id))
            } catch {
                return .failure(error)
            }
        } onResult: { _, _, _ in }
        try Task.checkCancellation()

        // The pages may have shifted once more, so ask for whatever is left by name.
        let remaining = missing.subtracting(try found.flatMap { try $0.get() })
        let lookups = await runConcurrent(Array(remaining), maxConcurrent: 3) { id -> Result<Void, Error> in
            do {
                try Task.checkCancellation()
                let requestedAt = Date()
                try await index.upsertPhotos([try await client.photo(for: id)], requestedAt: requestedAt)
                return .success(())
            } catch let FlickrError.api(code, _) where code == 1 {
                return .success(()) // Deleted since it was listed.
            } catch {
                return .failure(error)
            }
        } onResult: { _, _, _ in }
        try Task.checkCancellation()
        for lookup in lookups { try lookup.get() }
    }

    /// Removes indexed photos that are missing from a listing, after asking Flickr about them directly.
    ///
    /// A listing alone is not proof: a photo can slip between two pages, and a bad response can look
    /// like an empty library. The local row also holds AI results that cost money to recreate, so up to
    /// `maxDeletionProbes` photos are looked up, and the rest go only if every one of those is gone.
    private static func removePhotosMissing(
        from listing: Listing,
        client: FlickrClient,
        index: LibraryIndex
    ) async throws -> (removed: Int, isConclusive: Bool) {
        let candidates = try await index.photoIDs(notIn: listing.ids, lastWrittenBefore: listing.startedAt)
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
        let removeAll = listing.isComplete && confirmed.count == probes.count
        let gone = removeAll ? candidates : confirmed
        try await index.deletePhotos(gone)
        let everyCandidateChecked = probes.count == candidates.count && !answers.contains { $0.isGone == nil }
        return (gone.count, removeAll || everyCandidateChecked)
    }

    // MARK: - Albums

    /// Stores Flickr's current album list. Returns whether it changed.
    private static func updateAlbumList(client: FlickrClient, index: LibraryIndex) async throws -> Bool {
        for _ in 0..<3 {
            let revision = await index.albumListRevision
            let albums = try await client.albums()
            // Asks again if an album was created or edited in the app while this list was on its way.
            if let didChange = try await index.replaceAlbums(albums, ifRevisionIs: revision) { return didChange }
        }
        return true
    }

    /// Re-reads the photos of every album, or of those that changed and some not checked for a while.
    ///
    /// An album that can't be read keeps the photos it had and is tried again by the next sync
    /// (`IndexStats.staleAlbumCount`), so one bad album doesn't hold back the rest of the library.
    private static func updateAlbumMemberships(
        all: Bool,
        client: FlickrClient,
        index: LibraryIndex,
        onProgress: @Sendable @escaping (SyncProgress) -> Void
    ) async throws -> Bool {
        let albums = try await index.albumsNeedingMembership(
            checkedBefore: all ? .distantFuture : Date().addingTimeInterval(-recheckInterval),
            limit: all ? .max : max(20, try await index.albumCount() / 7)
        )
        guard !albums.isEmpty else { return false }

        let total = albums.count
        onProgress(SyncProgress(phase: .syncingAlbums(done: 0, total: total)))
        // When Flickr can't be reached at all, waiting for every album to time out could take hours.
        let failuresInARow = Mutex(0)
        let outcomes = await runConcurrent(albums, maxConcurrent: 4) { album -> Result<Bool, Error> in
            do {
                try Task.checkCancellation()
                if failuresInARow.withLock({ $0 }) < 10,
                   let didChange = try await updateMembership(of: album, client: client, index: index) {
                    failuresInARow.withLock { $0 = 0 }
                    return .success(didChange)
                }
                try await index.markAlbumStale(album.id)
                return .success(false)
            } catch let error as LibraryIndexError {
                return .failure(error)
            } catch {
                failuresInARow.withLock { $0 += 1 }
                do {
                    try Task.checkCancellation()
                    try await index.markAlbumStale(album.id)
                    return .success(false)
                } catch {
                    return .failure(error)
                }
            }
        } onResult: { _, done, _ in
            onProgress(SyncProgress(phase: .syncingAlbums(done: done, total: total)))
        }
        try Task.checkCancellation()
        return try outcomes.map { try $0.get() }.contains(true)
    }

    /// Returns whether the album's photos changed, or `nil` if the app kept editing it meanwhile.
    private static func updateMembership(of album: Album, client: FlickrClient, index: LibraryIndex) async throws -> Bool? {
        for _ in 0..<3 {
            let revision = await index.membershipRevision(of: album.id)
            do {
                let ids = try await client.albumPhotoIDs(inAlbum: album.id)
                if let didChange = try await index.replaceAlbumMembership(of: album, photoIDs: ids, ifRevisionIs: revision) {
                    return didChange
                }
            } catch let FlickrError.api(code, _) where code == 1 {
                // Deleted since the album list was read.
                try await index.deleteAlbum(album.id)
                return true
            }
        }
        return nil
    }
}
