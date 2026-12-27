import Foundation

/// Persistent cache of per-photo EXIF metadata.
///
/// EXIF needs one API call per photo, so analyzing a large library is slow the
/// first time and instant afterwards. When initialized with a `LibraryIndex`,
/// records live directly in SQLite (`photo_exif`) with zero full-library RAM cache
/// and zero JSON rewrites; one-time migration automatically imports any legacy
/// `exif-cache.json` and removes it.
public actor ExifCache {
    private let libraryIndex: LibraryIndex?
    private let fileURL: URL?
    private var memory: [String: [ExifEntry]] = [:]
    private var loaded = false
    private var dirty = false
    private var migratedLegacyJSON = false
    private var migrationTask: Task<Bool, Never>?

    /// Standalone JSON-backed initializer (retained for backward compatibility and isolated tests).
    public init(fileURL: URL? = nil) {
        self.libraryIndex = nil
        if let fileURL {
            self.fileURL = fileURL
        } else {
            self.fileURL = Self.defaultFileURL()
        }
    }

    /// SQLite-backed initializer storing EXIF directly in `LibraryIndex`'s `photo_exif` table.
    ///
    /// If `legacyFileURL` is omitted for a file-backed `LibraryIndex`, `exif-cache.json` in the
    /// same directory is migrated once and deleted. For an in-memory `LibraryIndex`, legacy
    /// migration only runs if `legacyFileURL` is explicitly provided.
    public init(libraryIndex: LibraryIndex, legacyFileURL: URL? = nil) {
        self.libraryIndex = libraryIndex
        if let legacyFileURL {
            self.fileURL = legacyFileURL
        } else if let dbDir = libraryIndex.databaseDirectoryURL {
            self.fileURL = dbDir.appendingPathComponent("exif-cache.json")
        } else {
            self.fileURL = nil
        }
    }

    private static func defaultFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Flickrino", isDirectory: true)
        return support.appendingPathComponent("exif-cache.json")
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL,
              SecureFileIO.isRegularNonSymlinkFile(fileURL),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [ExifEntry]].self, from: data)
        else { return }
        memory = decoded
    }

    private func migrateLegacyJSONIfNeeded(into index: LibraryIndex) async {
        if migratedLegacyJSON { return }
        if let existingTask = migrationTask {
            _ = await existingTask.value
            return
        }

        let legacyURL = self.fileURL
        let task = Task<Bool, Never> {
            guard let legacyURL,
                  FileManager.default.fileExists(atPath: legacyURL.path) else {
                return true
            }
            guard SecureFileIO.isRegularNonSymlinkFile(legacyURL),
                  let data = try? Data(contentsOf: legacyURL),
                  let decoded = try? JSONDecoder().decode([String: [ExifEntry]].self, from: data) else {
                return true
            }
            if !decoded.isEmpty {
                let pairs = Array(decoded)
                var offset = 0
                while offset < pairs.count {
                    let end = min(offset + 500, pairs.count)
                    let chunk = Dictionary(uniqueKeysWithValues: pairs[offset..<end].map { ($0.key, $0.value) })
                    do {
                        try await index.saveExifBatch(chunk)
                    } catch {
                        // Preserve legacy JSON if SQLite migration failed so no EXIF data is lost.
                        return false
                    }
                    offset = end
                }
            }
            try? FileManager.default.removeItem(at: legacyURL)
            return true
        }
        migrationTask = task
        let succeeded = await task.value
        if succeeded {
            migratedLegacyJSON = true
        }
        migrationTask = nil
    }

    public func save() {
        guard libraryIndex == nil else { return }
        guard dirty, let fileURL else { return }
        if let data = try? JSONEncoder().encode(memory) {
            try? SecureFileIO.writePrivateData(data, to: fileURL)
            dirty = false
        }
    }

    public func cached(_ photoID: String) async -> [ExifEntry]? {
        if let index = libraryIndex {
            await migrateLegacyJSONIfNeeded(into: index)
            return try? await index.exifEntries(for: photoID)
        }
        ensureLoaded()
        return memory[photoID]
    }

    public func store(_ entries: [ExifEntry], for photoID: String) async {
        if let index = libraryIndex {
            await migrateLegacyJSONIfNeeded(into: index)
            try? await index.saveExifEntries(entries, for: photoID)
            return
        }
        ensureLoaded()
        memory[photoID] = entries
        dirty = true
    }

    public func clear() async {
        if let index = libraryIndex {
            migratedLegacyJSON = true
            try? await index.clearExif()
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        loaded = true
        memory.removeAll()
        dirty = false
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    public var count: Int {
        get async {
            if let index = libraryIndex {
                await migrateLegacyJSONIfNeeded(into: index)
                return (try? await index.exifEntryCount()) ?? 0
            }
            ensureLoaded()
            return memory.count
        }
    }

    private static let readBatchSize = 2_000

    /// Snapshot of cached EXIF records (optionally narrowed to `photoIDs`).
    /// - Parameter tags: when given, SQLite reads keep only these EXIF tags. Pass
    ///   `MetadataAnalyzer.exifTags` for charts and CSV, which need a fraction of each record.
    public func allEntries(
        for photoIDs: Set<String>? = nil,
        onlyTags tags: Set<String>? = nil
    ) async -> [String: [ExifEntry]] {
        if let index = libraryIndex {
            await migrateLegacyJSONIfNeeded(into: index)
            guard let photoIDs else {
                return (try? await index.allExifEntries(onlyTags: tags)) ?? [:]
            }
            // One long read would hold the index, and with it every search, until it finished.
            // Cancellation is ignored on purpose: Analytics redraws from this after Stop.
            let ordered = photoIDs.sorted()
            var result: [String: [ExifEntry]] = [:]
            result.reserveCapacity(ordered.count)
            for start in stride(from: 0, to: ordered.count, by: Self.readBatchSize) {
                let batch = Set(ordered[start..<min(start + Self.readBatchSize, ordered.count)])
                if let entries = try? await index.allExifEntries(for: batch, onlyTags: tags) {
                    result.merge(entries) { _, new in new }
                }
            }
            return result
        }
        ensureLoaded()
        guard let photoIDs else { return memory }
        var filtered: [String: [ExifEntry]] = [:]
        filtered.reserveCapacity(min(photoIDs.count, memory.count))
        for id in photoIDs {
            if let entries = memory[id] {
                filtered[id] = entries
            }
        }
        return filtered
    }

    /// Fetches EXIF for every photo not already cached and returns the records for all of `photos`.
    public func fetch(
        for photos: [Photo],
        using client: FlickrClient,
        maxConcurrent: Int = 6,
        progress: @Sendable @escaping (Int, Int) -> Void
    ) async -> [String: [ExifEntry]] {
        await fetchMissing(for: photos, using: client, maxConcurrent: maxConcurrent, progress: progress)
        var result = await allEntries(for: Set(photos.map(\.id)))
        for photo in photos where result[photo.id] == nil {
            result[photo.id] = []
        }
        return result
    }

    /// Fetches and stores EXIF for every photo not already cached, checkpointing batches cleanly.
    ///
    /// Transient failures (network errors, rate limits, cancellation) are intentionally NOT
    /// cached so a temporary blip cannot permanently poison a photo with empty EXIF.
    ///
    /// - Parameter interval: the least time between calls; by default, what suits the client's key.
    public func fetchMissing(
        for photos: [Photo],
        using client: FlickrClient,
        maxConcurrent: Int = 6,
        interval: Duration? = nil,
        progress: @Sendable @escaping (Int, Int) -> Void
    ) async {
        let missing: [Photo]
        if let index = libraryIndex {
            await migrateLegacyJSONIfNeeded(into: index)
            let stored = (try? await index.storedExifPhotoIDs()) ?? []
            missing = photos.filter { !stored.contains($0.id) }
        } else {
            ensureLoaded()
            missing = photos.filter { memory[$0.id] == nil }
        }
        guard !missing.isEmpty else { return }

        let interval = interval ?? client.bulkCallInterval
        let pacer = CallPacer(interval: interval)
        // Paced calls are slow to repeat, so fewer of them are at risk if the app quits.
        let batchSize = interval > .zero ? 5 : 40
        var pending: [String: [ExifEntry]] = [:]
        _ = await runConcurrent(missing, maxConcurrent: maxConcurrent) { photo -> (String, [ExifEntry]?) in
            do {
                try await pacer.waitForTurn()
                let entries = try await client.exif(for: photo.id)
                return (photo.id, entries)
            } catch let FlickrError.api(code, _) where code == 1 || code == 2 {
                // Code 1 (photo not found) or 2 (permission denied / EXIF hidden):
                // genuinely no EXIF available, safe to cache as empty.
                return (photo.id, [])
            } catch {
                // Transient network error, HTTP 429, or cancellation — leave uncached.
                return (photo.id, nil)
            }
        } onResult: { outcome, completed, total in
            if let entries = outcome.1 {
                pending[outcome.0] = entries
                if pending.count >= batchSize {
                    let batch = pending
                    pending.removeAll(keepingCapacity: true)
                    await self.storeFetched(batch)
                }
            }
            progress(completed, total)
        }
        await storeFetched(pending)
    }

    private func storeFetched(_ batch: [String: [ExifEntry]]) async {
        guard !batch.isEmpty else { return }
        if let index = libraryIndex {
            try? await index.saveExifBatch(batch)
        } else {
            memory.merge(batch) { _, new in new }
            dirty = true
            save()
        }
    }
}
