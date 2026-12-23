import AppKit
import CoreGraphics
import CryptoKit
import FlickrKit
import ImageIO
import SwiftUI

/// High-performance image loader and two-tier cache (in-memory `NSCache` + persistent SHA256 disk cache).
///
/// Key optimizations for instant photo browsing:
/// - **Deterministic SHA256 disk keys** (survives across app launches instead of process-salted `hashValue`).
/// - **Off-main disk I/O and eager `CGImageSource` downsampled decoding** so JPEG decompression never
///   blocks the UI thread during scrolling.
/// - **In-flight request coalescing** and **dedicated HTTP/2 URLSession** (12 connections per host).
/// - **Background prefetching** for upcoming grid thumbnails and adjacent inspector previews.
/// - **Bounded memory (`totalCostLimit`) and disk (500 MB LRU) eviction.**
@MainActor
final class ImageStore {
    static let shared = ImageStore()

    private let memory = NSCache<NSString, NSImage>()
    private let pipeline: ImagePipeline
    private var prefetchTask: Task<Void, Never>?

    private init() {
        memory.countLimit = 1500
        memory.totalCostLimit = 180 * 1024 * 1024 // 180 MB decoded bitmap budget

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let diskDirectory = caches.appendingPathComponent("Flickrino/thumbnails", isDirectory: true)
        pipeline = ImagePipeline(diskDirectory: diskDirectory)

        // Opportunistically enforce the 500 MB LRU cap in the background after launch.
        Task.detached(priority: .background) { [pipeline] in
            await pipeline.pruneDiskCacheIfNeeded()
        }
    }

    private func memoryKey(for url: URL, maxPixelSize: Int?) -> NSString {
        if let maxPixelSize {
            return "\(url.absoluteString)#\(maxPixelSize)" as NSString
        }
        return url.absoluteString as NSString
    }

    /// Synchronous zero-latency memory lookup for frame-0 rendering.
    func cached(_ url: URL, maxPixelSize: Int? = nil) -> NSImage? {
        if let exact = memory.object(forKey: memoryKey(for: url, maxPixelSize: maxPixelSize)) {
            return exact
        }
        // If a full-res decoded copy is already in memory, reuse it immediately for smaller requests.
        if maxPixelSize != nil, let full = memory.object(forKey: url.absoluteString as NSString) {
            return full
        }
        return nil
    }

    func image(for url: URL, maxPixelSize: Int? = nil) async -> NSImage? {
        if let hit = cached(url, maxPixelSize: maxPixelSize) { return hit }

        guard let cgImage = await pipeline.fetchAndDecode(url: url, maxPixelSize: maxPixelSize) else {
            return nil
        }

        let size = NSSize(width: cgImage.width, height: cgImage.height)
        let image = NSImage(cgImage: cgImage, size: size)
        let cost = cgImage.bytesPerRow * cgImage.height
        memory.setObject(image, forKey: memoryKey(for: url, maxPixelSize: maxPixelSize), cost: cost)
        return image
    }

    /// Warms disk and memory cache in the background with bounded concurrency.
    func prefetch(urls: [URL], maxPixelSize: Int? = nil) {
        let missing = urls.filter { cached($0, maxPixelSize: maxPixelSize) == nil }
        guard !missing.isEmpty else { return }

        prefetchTask?.cancel()
        let pipeline = self.pipeline
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            _ = await runConcurrent(missing, maxConcurrent: 6) { url in
                (url, await pipeline.fetchAndDecode(url: url, maxPixelSize: maxPixelSize))
            } onResult: { outcome, _, _ in
                guard !Task.isCancelled, let cgImage = outcome.1 else { return }
                let url = outcome.0
                await MainActor.run {
                    guard let self else { return }
                    let size = NSSize(width: cgImage.width, height: cgImage.height)
                    let image = NSImage(cgImage: cgImage, size: size)
                    let cost = cgImage.bytesPerRow * cgImage.height
                    self.memory.setObject(
                        image,
                        forKey: self.memoryKey(for: url, maxPixelSize: maxPixelSize),
                        cost: cost
                    )
                }
            }
        }
    }

    /// Fetches raw encoded image bytes off-main — used by the Claude Vision pipeline.
    nonisolated func data(for url: URL) async throws -> Data {
        try await pipeline.rawData(for: url)
    }

    func clearDisk() async {
        prefetchTask?.cancel()
        memory.removeAllObjects()
        await pipeline.clearDisk()
    }

    func diskUsageBytes() async -> Int64 {
        await pipeline.diskUsageBytes()
    }
}

/// Off-main actor owning network fetching, SHA256 disk caching, eager CGImage decoding, and LRU pruning.
private actor ImagePipeline {
    private let diskDirectory: URL
    private let session: URLSession
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private let maxDiskBytes: Int64 = 500 * 1024 * 1024 // 500 MB
    private var writesSinceLastPrune = 0

    init(diskDirectory: URL) {
        self.diskDirectory = diskDirectory
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 12
        config.urlCache = nil // Avoid double-caching alongside our SHA256 disk store.
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config)
    }

    func fetchAndDecode(url: URL, maxPixelSize: Int?) async -> CGImage? {
        let key = "\(url.absoluteString)#\(maxPixelSize.map(String.init) ?? "full")"
        if let existing = inFlight[key] {
            return await existing.value
        }

        let diskURL = diskDirectory.appendingPathComponent(Self.diskFilename(for: url))
        let session = self.session

        let task = Task<CGImage?, Never> {
            // 1. Fast path: read from persistent SHA256 disk cache and decode off-main.
            if let diskData = try? Data(contentsOf: diskURL),
               let decoded = Self.decodeImage(from: diskData, maxPixelSize: maxPixelSize) {
                return decoded
            }

            // 2. Network path: fetch via dedicated session, decode off-main, persist to disk.
            guard let (data, response) = try? await session.data(from: url),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let decoded = Self.decodeImage(from: data, maxPixelSize: maxPixelSize)
            else { return nil }

            try? data.write(to: diskURL, options: .atomic)
            return decoded
        }

        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil

        if result != nil {
            writesSinceLastPrune += 1
            if writesSinceLastPrune >= 200 {
                writesSinceLastPrune = 0
                pruneDiskCacheIfNeeded()
            }
        }
        return result
    }

    func rawData(for url: URL) async throws -> Data {
        let diskURL = diskDirectory.appendingPathComponent(Self.diskFilename(for: url))
        if let cached = try? Data(contentsOf: diskURL), !cached.isEmpty {
            return cached
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw VisionError.imageUnreadable
        }
        try? data.write(to: diskURL, options: .atomic)
        return data
    }

    func clearDisk() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    func diskUsageBytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return files.reduce(into: Int64(0)) { total, file in
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    func pruneDiskCacheIfNeeded() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: keys
        ) else { return }

        var entries: [(url: URL, size: Int64, modified: Date)] = []
        entries.reserveCapacity(files.count)
        var totalBytes: Int64 = 0

        for file in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { continue }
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

    /// Deterministic SHA256-based filename so cache entries survive app relaunches.
    static func diskFilename(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let ext = url.pathExtension.isEmpty ? "img" : url.pathExtension.lowercased()
        return "\(hex).\(ext)"
    }

    /// Decodes and optionally downsamples into a ready-to-render `CGImage` off the main thread.
    private static func decodeImage(from data: Data, maxPixelSize: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }
}

/// Async image view backed by `ImageStore` with zero-flicker memory hits and progressive placeholder upgrades.
struct RemoteImage: View {
    let url: URL?
    var placeholderURL: URL? = nil
    var contentMode: ContentMode = .fill
    var maxPixelSize: Int? = nil

    @State private var loadedImage: NSImage?
    @State private var loadedURL: URL?
    @State private var failed = false

    /// Immediately surfaces any in-memory match (or cached lower-res placeholder) on frame 0.
    private var displayedImage: NSImage? {
        if let loadedImage, loadedURL == url {
            return loadedImage
        }
        if let url, let hit = ImageStore.shared.cached(url, maxPixelSize: maxPixelSize) {
            return hit
        }
        if let placeholderURL, let fallback = ImageStore.shared.cached(placeholderURL) {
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
        .task(id: url) {
            guard let url else {
                loadedImage = nil
                loadedURL = nil
                failed = true
                return
            }
            if let hit = ImageStore.shared.cached(url, maxPixelSize: maxPixelSize) {
                loadedImage = hit
                loadedURL = url
                failed = false
                return
            }
            failed = false
            let image = await ImageStore.shared.image(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            loadedImage = image
            loadedURL = url
            failed = image == nil
        }
    }
}
