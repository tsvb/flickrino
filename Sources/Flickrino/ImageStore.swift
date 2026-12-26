import AppKit
import CoreGraphics
import CryptoKit
import FlickrKit
import ImageIO
import SwiftUI

/// Prefetch lane scope so grid scrolling, inspector detail previews, and lightbox
/// neighbor warming never cancel one another's background prefetch work.
enum PrefetchScope: Hashable, Sendable {
    case grid
    case detail
    case lightbox
}

/// High-performance image loader and two-tier cache (in-memory `NSCache` + persistent SHA256 disk cache).
///
/// Key properties:
/// - **Hardened ephemeral media session** (`HardenedSession.media`, TLS 1.2+, Flickr-only URL & redirect validation,
///   size-bounded responses, ImageIO magic-byte verification prior to disk caching).
/// - **Private disk cache hygiene** (`0o700` directory, `0o600` atomic writes, fixed `.cache` extension,
///   non-symlink regular-file checks, off-actor async LRU pruning only on actual writes).
/// - **Decompression-bomb guard** (rejects images exceeding 20,000 px per side or 100 MP before decoding).
/// - **Shared URL-level download coalescing** across `image(for:)`, `prefetch(...)`, and `data(for:)`
///   with waiter-counted cancellation and `UUID` token cleanup.
/// - **Off-MainActor `NSCache` population**, native-resolution bare-URL caching, large-bitmap (>40 MB)
///   cache bypass, and scoped prefetch tasks.
@MainActor
final class ImageStore {
    typealias PrefetchScope = Flickrino.PrefetchScope

    static let shared = ImageStore()

    private let memory = MemoryImageCache()
    private let pipeline: ImagePipeline
    private var prefetchTasks: [PrefetchScope: Task<Void, Never>] = [:]

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let diskDirectory = caches.appendingPathComponent("Flickrino/thumbnails", isDirectory: true)
        pipeline = ImagePipeline(diskDirectory: diskDirectory)

        // Opportunistically enforce the 500 MB LRU cap in the background after launch.
        Task.detached(priority: .background) { [pipeline] in
            await pipeline.pruneDiskCacheIfNeeded()
        }
    }

    /// Synchronous zero-latency memory lookup for frame-0 rendering.
    func cached(_ url: URL, maxPixelSize: Int? = nil) -> NSImage? {
        guard URLValidator.isValidFlickrMediaURL(url) else { return nil }
        if let exact = memory.object(forKey: MemoryImageCache.key(for: url, maxPixelSize: maxPixelSize)) {
            return exact
        }
        // Native-resolution / full-res decoded copy is stored under the bare URL key.
        if maxPixelSize != nil, let native = memory.object(forKey: url.absoluteString as NSString) {
            return native
        }
        return nil
    }

    /// Fast memory lookup checking native and common downsampled cache keys so progressive
    /// placeholders hit `NSCache` immediately with zero flicker.
    func bestCached(for url: URL) -> NSImage? {
        guard URLValidator.isValidFlickrMediaURL(url) else { return nil }
        let candidateSizes: [Int?] = [nil, 2048, 1280, 320, 160]
        for size in candidateSizes {
            if let hit = memory.object(forKey: MemoryImageCache.key(for: url, maxPixelSize: size)) {
                return hit
            }
        }
        return nil
    }

    func image(for url: URL, maxPixelSize: Int? = nil) async -> NSImage? {
        guard URLValidator.isValidFlickrMediaURL(url) else { return nil }
        if let hit = cached(url, maxPixelSize: maxPixelSize) { return hit }

        guard let decoded = await pipeline.fetchAndDecode(url: url, maxPixelSize: maxPixelSize) else {
            return nil
        }

        return memory.store(
            cgImage: decoded.cgImage,
            for: url,
            maxPixelSize: maxPixelSize,
            isNativeResolution: decoded.isNativeResolution
        )
    }

    /// Warms disk and memory cache in the background with bounded concurrency on a dedicated scope.
    func prefetch(urls: [URL], maxPixelSize: Int? = nil, scope: PrefetchScope = .grid) {
        let missing = urls.filter {
            URLValidator.isValidFlickrMediaURL($0) && cached($0, maxPixelSize: maxPixelSize) == nil
        }
        guard !missing.isEmpty else { return }

        prefetchTasks[scope]?.cancel()
        let pipeline = self.pipeline
        let memory = self.memory
        prefetchTasks[scope] = Task.detached(priority: .utility) {
            _ = await runConcurrent(missing, maxConcurrent: 6) { url in
                let decoded = await pipeline.fetchAndDecode(url: url, maxPixelSize: maxPixelSize)
                return (url, decoded)
            } onResult: { outcome, _, _ in
                guard !Task.isCancelled, let decoded = outcome.1 else { return }
                memory.store(
                    cgImage: decoded.cgImage,
                    for: outcome.0,
                    maxPixelSize: maxPixelSize,
                    isNativeResolution: decoded.isNativeResolution
                )
            }
        }
    }

    /// Cancels an active prefetch lane (or all prefetch lanes when `scope == nil`).
    func cancelPrefetch(scope: PrefetchScope? = nil) {
        if let scope {
            prefetchTasks[scope]?.cancel()
            prefetchTasks[scope] = nil
        } else {
            for task in prefetchTasks.values {
                task.cancel()
            }
            prefetchTasks.removeAll()
        }
    }

    /// Fetches raw encoded image bytes off-main — shared with the AI Vision and visual duplicate pipelines.
    nonisolated func data(for url: URL) async throws -> Data {
        try await pipeline.rawData(for: url)
    }

    func clearDisk() async {
        cancelPrefetch()
        memory.removeAllObjects()
        await pipeline.clearDisk()
    }

    func diskUsageBytes() async -> Int64 {
        await pipeline.diskUsageBytes()
    }
}

/// Thread-safe `NSCache` wrapper allowing background prefetch tasks to populate memory
/// directly without hopping to `@MainActor` on every decoded image.
private final class MemoryImageCache: @unchecked Sendable {
    private let cache = NSCache<NSString, NSImage>()

    /// Skip caching decoded bitmaps larger than 40 MB (e.g. 45 MP Lightbox originals)
    /// so viewing one full-resolution original doesn't evict the thumbnail cache.
    private static let maxCacheableCost = 40 * 1024 * 1024

    init() {
        cache.countLimit = 1500
        cache.totalCostLimit = 180 * 1024 * 1024 // 180 MB decoded bitmap budget
    }

    static func key(for url: URL, maxPixelSize: Int?) -> NSString {
        if let maxPixelSize {
            return "\(url.absoluteString)#\(maxPixelSize)" as NSString
        }
        return url.absoluteString as NSString
    }

    func object(forKey key: NSString) -> NSImage? {
        cache.object(forKey: key)
    }

    @discardableResult
    func store(
        cgImage: CGImage,
        for url: URL,
        maxPixelSize: Int?,
        isNativeResolution: Bool
    ) -> NSImage {
        let size = NSSize(width: cgImage.width, height: cgImage.height)
        let image = NSImage(cgImage: cgImage, size: size)
        let cost = cgImage.bytesPerRow * cgImage.height
        if cost <= Self.maxCacheableCost {
            let cacheKey: NSString = isNativeResolution
                ? (url.absoluteString as NSString)
                : Self.key(for: url, maxPixelSize: maxPixelSize)
            cache.setObject(image, forKey: cacheKey, cost: cost)
        }
        return image
    }

    func removeAllObjects() {
        cache.removeAllObjects()
    }
}

/// Off-main actor coordinating URL-level raw download coalescing, decode coalescing,
/// hardened SHA256 disk caching, and async LRU pruning without blocking on disk/network I/O.
actor ImagePipeline {
    struct DecodedImage: Sendable {
        let cgImage: CGImage
        let isNativeResolution: Bool
    }

    struct RawFetchResult: Sendable {
        let data: Data
        let wroteToDisk: Bool
    }

    private struct RawFetchEntry {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<RawFetchResult, Error>]
    }

    private struct DecodeKey: Hashable, Sendable {
        let url: URL
        let maxPixelSize: Int?
    }

    private struct DecodeFetchEntry {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<DecodedImage?, Never>]
    }

    /// Large enough for the originals of high-resolution cameras.
    private static let maxResponseBytes = 120 * 1024 * 1024
    /// Bigger files are shown but not kept, so a few originals can't push out the thumbnails.
    private static let maxCachedFileBytes = 20 * 1024 * 1024
    private static let bytesBetweenPrunes = 50 * 1024 * 1024
    private static let maxSourceSide = 20_000
    private static let maxSourcePixels: Int64 = 100_000_000 // 100 MP decompression-bomb cap
    private static let mtimeTouchIntervalSeconds: TimeInterval = 86_400 // 1 day

    private let diskDirectory: URL
    private let session: URLSession
    private let maxDiskBytes: Int64 = 500 * 1024 * 1024 // 500 MB

    private var inFlightRaw: [URL: RawFetchEntry] = [:]
    private var inFlightDecode: [DecodeKey: DecodeFetchEntry] = [:]
    private var bytesSinceLastPrune = 0
    private var isPruning = false

    init(diskDirectory: URL, session: URLSession = HardenedSession.media) {
        self.diskDirectory = diskDirectory
        self.session = session
        try? SecureFileIO.ensurePrivateDirectory(diskDirectory)
    }

    func rawData(for url: URL) async throws -> Data {
        try await fetchRaw(for: url).data
    }

    func fetchAndDecode(url: URL, maxPixelSize: Int?) async -> DecodedImage? {
        guard URLValidator.isValidFlickrMediaURL(url), !Task.isCancelled else { return nil }

        let key = DecodeKey(url: url, maxPixelSize: maxPixelSize)
        let waiterID = UUID()
        let token = inFlightDecode[key]?.token ?? UUID()
        let priority = Task.currentPriority

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                if var existing = self.inFlightDecode[key] {
                    existing.waiters[waiterID] = continuation
                    self.inFlightDecode[key] = existing
                    return
                }
                let task = Task.detached(priority: priority) { [weak self] in
                    guard let self else { return }
                    let decoded: DecodedImage?
                    do {
                        let raw = try await self.fetchRaw(for: url)
                        guard !Task.isCancelled else {
                            await self.completeDecode(key: key, token: token, result: nil)
                            return
                        }
                        decoded = Self.decodeImage(from: raw.data, maxPixelSize: maxPixelSize)
                    } catch {
                        decoded = nil
                    }
                    await self.completeDecode(key: key, token: token, result: decoded)
                }
                self.inFlightDecode[key] = DecodeFetchEntry(
                    token: token,
                    task: task,
                    waiters: [waiterID: continuation]
                )
            }
        } onCancel: {
            Task { await self.cancelDecodeWaiter(key: key, token: token, waiterID: waiterID) }
        }
    }

    private func fetchRaw(for url: URL) async throws -> RawFetchResult {
        guard URLValidator.isValidFlickrMediaURL(url) else {
            throw URLError(.unsupportedURL)
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        let token = inFlightRaw[url]?.token ?? UUID()
        let diskURL = diskDirectory.appendingPathComponent(Self.diskFilename(for: url))
        let session = self.session
        let priority = Task.currentPriority

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if var existing = self.inFlightRaw[url] {
                    existing.waiters[waiterID] = continuation
                    self.inFlightRaw[url] = existing
                    return
                }
                let task = Task.detached(priority: priority) { [weak self] in
                    guard let self else { return }
                    let result: Result<RawFetchResult, Error>
                    do {
                        let loaded = try await Self.loadRawData(url: url, diskURL: diskURL, session: session)
                        result = .success(loaded)
                    } catch {
                        result = .failure(error)
                    }
                    await self.completeRaw(url: url, token: token, result: result)
                }
                self.inFlightRaw[url] = RawFetchEntry(
                    token: token,
                    task: task,
                    waiters: [waiterID: continuation]
                )
            }
        } onCancel: {
            Task { await self.cancelRawWaiter(url: url, token: token, waiterID: waiterID) }
        }
    }

    private func cancelRawWaiter(url: URL, token: UUID, waiterID: UUID) {
        guard var entry = inFlightRaw[url], entry.token == token else { return }
        let removed = entry.waiters.removeValue(forKey: waiterID)
        if entry.waiters.isEmpty {
            inFlightRaw[url] = nil
            entry.task.cancel()
        } else {
            inFlightRaw[url] = entry
        }
        removed?.resume(throwing: CancellationError())
    }

    private func completeRaw(url: URL, token: UUID, result: Result<RawFetchResult, Error>) {
        if case let .success(loaded) = result, loaded.wroteToDisk {
            noteDiskWrite(bytes: loaded.data.count)
        }
        guard let entry = inFlightRaw[url], entry.token == token else { return }
        inFlightRaw[url] = nil
        for continuation in entry.waiters.values {
            continuation.resume(with: result)
        }
    }

    private func cancelDecodeWaiter(key: DecodeKey, token: UUID, waiterID: UUID) {
        guard var entry = inFlightDecode[key], entry.token == token else { return }
        let removed = entry.waiters.removeValue(forKey: waiterID)
        if entry.waiters.isEmpty {
            inFlightDecode[key] = nil
            entry.task.cancel()
        } else {
            inFlightDecode[key] = entry
        }
        removed?.resume(returning: nil)
    }

    private func completeDecode(key: DecodeKey, token: UUID, result: DecodedImage?) {
        guard let entry = inFlightDecode[key], entry.token == token else { return }
        inFlightDecode[key] = nil
        for continuation in entry.waiters.values {
            continuation.resume(returning: result)
        }
    }

    func clearDisk() {
        let rawEntries = Array(inFlightRaw.values)
        inFlightRaw.removeAll()
        for entry in rawEntries {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }

        let decodeEntries = Array(inFlightDecode.values)
        inFlightDecode.removeAll()
        for entry in decodeEntries {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(returning: nil)
            }
        }

        bytesSinceLastPrune = 0
        try? FileManager.default.removeItem(at: diskDirectory)
        try? SecureFileIO.ensurePrivateDirectory(diskDirectory)
    }

    nonisolated func diskUsageBytes() async -> Int64 {
        let dir = diskDirectory
        return await Task.detached(priority: .utility) {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
            ) else { return Int64(0) }
            return files.reduce(into: Int64(0)) { total, file in
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true else { return }
                total += Int64(values.fileSize ?? 0)
            }
        }.value
    }

    func pruneDiskCacheIfNeeded() {
        schedulePruneIfNeeded()
    }

    private func noteDiskWrite(bytes: Int) {
        bytesSinceLastPrune += bytes
        if bytesSinceLastPrune >= Self.bytesBetweenPrunes {
            bytesSinceLastPrune = 0
            schedulePruneIfNeeded()
        }
    }

    private func schedulePruneIfNeeded() {
        guard !isPruning else { return }
        isPruning = true
        let dir = diskDirectory
        let limit = maxDiskBytes
        Task.detached(priority: .utility) { [weak self] in
            Self.pruneDiskDirectory(dir, maxDiskBytes: limit)
            await self?.finishPruning()
        }
    }

    private func finishPruning() {
        isPruning = false
    }

    /// Deterministic SHA256-based filename with a fixed `.cache` extension so cache entries
    /// survive app relaunches without trusting arbitrary remote URL path extensions.
    ///
    /// "v2" leaves behind entries from version 1.0.0, which could be Flickr's stand-in for a missing photo.
    static func diskFilename(for url: URL) -> String {
        let digest = SHA256.hash(data: Data("v2 \(url.absoluteString)".utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(hex).cache"
    }

    /// Performs off-actor disk lookup, hardened network download, image validation, and `0o600` persistence.
    private static func loadRawData(
        url: URL,
        diskURL: URL,
        session: URLSession
    ) async throws -> RawFetchResult {
        try Task.checkCancellation()

        // 1. Fast path: read from persistent SHA256 disk cache (strictly regular non-symlink file).
        if SecureFileIO.isRegularNonSymlinkFile(diskURL) {
            if let diskData = try? Data(contentsOf: diskURL),
               isValidImageData(diskData) {
                touchModificationDateIfStale(diskURL)
                return RawFetchResult(data: diskData, wroteToDisk: false)
            } else {
                try? FileManager.default.removeItem(at: diskURL)
            }
        }

        try Task.checkCancellation()

        // 2. Network path: bounded fetch via hardened media session.
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: maxResponseBytes
        )

        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty,
              // Otherwise it would be kept, analyzed, and compared as if it were the photo.
              !(http.url.map(Downloader.isUnavailablePlaceholder) ?? false) else {
            throw VisionError.imageUnreadable
        }

        // Reject obvious non-image Content-Types (e.g. captive-portal HTML 200 responses),
        // and ALWAYS validate actual image magic bytes via ImageIO before touching disk.
        if let rawContentType = http.value(forHTTPHeaderField: "Content-Type") {
            let mime = rawContentType
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            if !mime.isEmpty,
               !mime.hasPrefix("image/"),
               mime != "application/octet-stream",
               mime != "binary/octet-stream" {
                throw VisionError.imageUnreadable
            }
        }

        guard isValidImageData(data) else {
            throw VisionError.imageUnreadable
        }

        try Task.checkCancellation()

        var wroteToDisk = false
        guard data.count <= maxCachedFileBytes else {
            return RawFetchResult(data: data, wroteToDisk: false)
        }
        do {
            try SecureFileIO.writePrivateData(data, to: diskURL)
            wroteToDisk = true
        } catch {
            // Non-fatal: still return valid downloaded bytes if disk cache write fails.
        }
        return RawFetchResult(data: data, wroteToDisk: wroteToDisk)
    }

    private static func isValidImageData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              CGImageSourceGetType(source) != nil,
              CGImageSourceGetCount(source) > 0 else {
            return false
        }
        return true
    }

    /// Throttled mtime bump (at most once per day per entry) so LRU pruning tracks actual reuse
    /// without paying a filesystem write syscall on every cache hit.
    private static func touchModificationDateIfStale(_ diskURL: URL) {
        let now = Date()
        guard let values = try? diskURL.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate,
              now.timeIntervalSince(modified) > mtimeTouchIntervalSeconds else {
            return
        }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: diskURL.path)
    }

    private static func pruneDiskDirectory(_ diskDirectory: URL, maxDiskBytes: Int64) {
        let keys: [URLResourceKey] = [
            .fileSizeKey,
            .contentModificationDateKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
        ]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: keys
        ) else { return }

        var entries: [(url: URL, size: Int64, modified: Date)] = []
        entries.reserveCapacity(files.count)
        var totalBytes: Int64 = 0

        for file in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            totalBytes += size
            entries.append((file, size, modified))
        }

        guard totalBytes > maxDiskBytes else { return }

        // Evict oldest files until we sit comfortably below 80% of the cap.
        let targetBytes = Int64(Double(maxDiskBytes) * 0.8)
        entries.sort { $0.modified < $1.modified }
        for entry in entries where totalBytes > targetBytes {
            try? FileManager.default.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }

    /// Validates dimensions against decompression-bomb limits (<= 20,000 px side, <= 100 MP)
    /// and decodes off-main into a ready-to-render `CGImage`.
    private static func decodeImage(from data: Data, maxPixelSize: Int?) -> DecodedImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              CGImageSourceGetType(source) != nil,
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              max(width, height) <= maxSourceSide else {
            return nil
        }

        let totalPixels = Int64(width) * Int64(height)
        guard totalPixels > 0, totalPixels <= maxSourcePixels else {
            return nil
        }

        let cgImage: CGImage?
        if let maxPixelSize, maxPixelSize > 0 {
            let targetPixelSize = min(maxPixelSize, max(width, height))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: targetPixelSize,
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(
                    source,
                    0,
                    [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                )
        }

        guard let decoded = cgImage else { return nil }
        let isNativeResolution: Bool
        if let maxPixelSize, maxPixelSize > 0 {
            isNativeResolution = max(decoded.width, decoded.height) < maxPixelSize
                || max(width, height) <= maxPixelSize
        } else {
            isNativeResolution = true
        }
        return DecodedImage(cgImage: decoded, isNativeResolution: isNativeResolution)
    }
}

/// Async image view backed by `ImageStore` with zero-flicker memory hits and progressive placeholder upgrades.
struct RemoteImage: View {
    private struct LoadKey: Equatable {
        let url: URL?
        let maxPixelSize: Int?
    }

    let url: URL?
    var placeholderURL: URL? = nil
    var contentMode: ContentMode = .fill
    var maxPixelSize: Int? = nil

    @State private var loadedImage: NSImage?
    @State private var loadedURL: URL?
    @State private var loadedMaxPixelSize: Int?
    @State private var failed = false

    /// Immediately surfaces any in-memory match (or cached lower-res placeholder) on frame 0.
    private var displayedImage: NSImage? {
        if let loadedImage, loadedURL == url, loadedMaxPixelSize == maxPixelSize {
            return loadedImage
        }
        if let url, let hit = ImageStore.shared.cached(url, maxPixelSize: maxPixelSize) {
            return hit
        }
        if let loadedImage, loadedURL == url {
            return loadedImage
        }
        if let url, let fallback = ImageStore.shared.bestCached(for: url) {
            return fallback
        }
        if let placeholderURL, let fallback = ImageStore.shared.bestCached(for: placeholderURL) {
            return fallback
        }
        return nil
    }

    var body: some View {
        ZStack {
            if let image = displayedImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        if failed {
                            Image(systemName: "photo.badge.exclamationmark")
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .task(id: LoadKey(url: url, maxPixelSize: maxPixelSize)) {
            guard let url else {
                loadedImage = nil
                loadedURL = nil
                loadedMaxPixelSize = nil
                failed = true
                return
            }
            if let hit = ImageStore.shared.cached(url, maxPixelSize: maxPixelSize) {
                loadedImage = hit
                loadedURL = url
                loadedMaxPixelSize = maxPixelSize
                failed = false
                return
            }
            failed = false
            let image = await ImageStore.shared.image(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            loadedImage = image
            loadedURL = url
            loadedMaxPixelSize = maxPixelSize
            failed = image == nil
        }
    }
}
