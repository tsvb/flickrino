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

    public func save() async {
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

    /// Snapshot of cached EXIF records (optionally narrowed to `photoIDs`).
    public func allEntries(for photoIDs: Set<String>? = nil) async -> [String: [ExifEntry]] {
        if let index = libraryIndex {
            await migrateLegacyJSONIfNeeded(into: index)
            return (try? await index.allExifEntries(for: photoIDs)) ?? [:]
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

    /// Fetches EXIF for every photo not already cached, checkpointing batches cleanly.
    ///
    /// Transient failures (network errors, rate limits, cancellation) are intentionally NOT
    /// cached so a temporary blip cannot permanently poison a photo with empty EXIF.
    public func fetch(
        for photos: [Photo],
        using client: FlickrClient,
        maxConcurrent: Int = 6,
        progress: @Sendable @escaping (Int, Int) -> Void
    ) async -> [String: [ExifEntry]] {
        if let index = libraryIndex {
            await migrateLegacyJSONIfNeeded(into: index)
            let requestedIDs = Set(photos.map(\.id))
            var cachedMap = (try? await index.allExifEntries(for: requestedIDs)) ?? [:]
            let missing = photos.filter { cachedMap[$0.id] == nil }

            if !missing.isEmpty {
                var pendingBatch: [String: [ExifEntry]] = [:]
                pendingBatch.reserveCapacity(40)
                _ = await runConcurrent(missing, maxConcurrent: maxConcurrent) { photo -> (String, [ExifEntry]?) in
                    do {
                        return (photo.id, try await client.exif(for: photo.id))
                    } catch let FlickrError.api(code, _) where code == 1 || code == 2 {
                        // Code 1 (photo not found) or 2 (permission denied / EXIF hidden):
                        // genuinely no EXIF available, safe to cache as empty.
                        return (photo.id, [])
                    } catch {
                        // Transient network error, HTTP 429, or cancellation — leave uncached.
                        return (photo.id, nil)
                    }
                } onResult: { outcome, completed, total in
                    let (photoID, entries) = outcome
                    if let entries {
                        cachedMap[photoID] = entries
                        pendingBatch[photoID] = entries
                        if pendingBatch.count >= 40 {
                            let flushBatch = pendingBatch
                            pendingBatch.removeAll(keepingCapacity: true)
                            try? await index.saveExifBatch(flushBatch)
                        }
                    }
                    progress(completed, total)
                }
                if !pendingBatch.isEmpty {
                    try? await index.saveExifBatch(pendingBatch)
                }
            }

            var result: [String: [ExifEntry]] = [:]
            result.reserveCapacity(photos.count)
            for photo in photos {
                result[photo.id] = cachedMap[photo.id] ?? []
            }
            return result
        }

        // Standalone JSON-backed mode
        ensureLoaded()
        let missing = photos.filter { memory[$0.id] == nil }

        if !missing.isEmpty {
            var sinceLastSave = 0
            _ = await runConcurrent(missing, maxConcurrent: maxConcurrent) { photo -> (String, [ExifEntry]?) in
                do {
                    return (photo.id, try await client.exif(for: photo.id))
                } catch let FlickrError.api(code, _) where code == 1 || code == 2 {
                    return (photo.id, [])
                } catch {
                    return (photo.id, nil)
                }
            } onResult: { outcome, completed, total in
                let (photoID, entries) = outcome
                if let entries {
                    self.memory[photoID] = entries
                    self.dirty = true
                    sinceLastSave += 1
                    if sinceLastSave >= 50 {
                        await self.save()
                        sinceLastSave = 0
                    }
                }
                progress(completed, total)
            }
            await save()
        }

        var result: [String: [ExifEntry]] = [:]
        result.reserveCapacity(photos.count)
        for photo in photos {
            result[photo.id] = memory[photo.id] ?? []
        }
        return result
    }
}
