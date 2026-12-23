import Foundation

/// Disk-backed cache of per-photo EXIF.
///
/// EXIF needs one API call per photo, so analyzing a large library is slow the
/// first time and instant afterwards. Loads lazily off the main thread so app
/// startup never blocks on disk I/O.
public actor ExifCache {
    private var memory: [String: [ExifEntry]] = [:]
    private let fileURL: URL
    private var loaded = false
    private var dirty = false

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Flickrino", isDirectory: true)
            self.fileURL = support.appendingPathComponent("exif-cache.json")
        }
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [ExifEntry]].self, from: data)
        else { return }
        memory = decoded
    }

    public func save() {
        guard dirty else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(memory) {
            try? data.write(to: fileURL, options: .atomic)
            dirty = false
        }
    }

    public func cached(_ photoID: String) -> [ExifEntry]? {
        ensureLoaded()
        return memory[photoID]
    }

    public func store(_ entries: [ExifEntry], for photoID: String) {
        ensureLoaded()
        memory[photoID] = entries
        dirty = true
    }

    public func clear() {
        loaded = true
        memory.removeAll()
        dirty = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    public var count: Int {
        ensureLoaded()
        return memory.count
    }

    /// Snapshot of all cached EXIF records for bulk ingestion into `LibraryIndex`.
    public func allEntries() -> [String: [ExifEntry]] {
        ensureLoaded()
        return memory
    }

    /// Fetches EXIF for every photo not already cached, checkpointing to disk periodically.
    ///
    /// Transient failures (network errors, rate limits, cancellation) are intentionally NOT
    /// cached so a temporary blip cannot permanently poison a photo with empty EXIF.
    public func fetch(
        for photos: [Photo],
        using client: FlickrClient,
        maxConcurrent: Int = 6,
        progress: @Sendable @escaping (Int, Int) -> Void
    ) async -> [String: [ExifEntry]] {
        ensureLoaded()
        let missing = photos.filter { memory[$0.id] == nil }

        if !missing.isEmpty {
            var sinceLastSave = 0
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
                    self.store(entries, for: photoID)
                    sinceLastSave += 1
                    if sinceLastSave >= 50 {
                        self.save()
                        sinceLastSave = 0
                    }
                }
                progress(completed, total)
            }
            save()
        }

        var result: [String: [ExifEntry]] = [:]
        result.reserveCapacity(photos.count)
        for photo in photos {
            result[photo.id] = memory[photo.id] ?? []
        }
        return result
    }
}
