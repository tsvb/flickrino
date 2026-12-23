import Foundation
import UniformTypeIdentifiers

/// Metadata for a single local photo or video discovered during file/folder import.
public struct ScannedUploadFile: Hashable, Sendable {
    public var url: URL
    public var fileSize: Int64
    public var isVideo: Bool
    /// Subfolder path relative to a dropped directory root, if discovered via folder recursion.
    public var relativeFolder: String?

    public init(url: URL, fileSize: Int64, isVideo: Bool, relativeFolder: String? = nil) {
        self.url = url
        self.fileSize = fileSize
        self.isVideo = isVideo
        self.relativeFolder = relativeFolder
    }
}

/// Recursively discovers Flickr-compatible photos and videos from dropped files or folders.
public enum UploadScanner {
    public static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "tif", "tiff", "heic", "heif", "webp", "bmp",
    ]

    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "avi", "3gp", "wmv", "mpg", "mpeg", "mts", "m2ts",
    ]

    private static let excludedExtensions: Set<String> = [
        "svg", "ico", "icns", "pdf", "psd", "ai", "eps",
    ]

    public static func isVideoFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedVideoExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .movie) || type.conforms(to: .video)
        }
        return false
    }

    public static func isSupportedMediaFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, !excludedExtensions.contains(ext) else { return false }
        if supportedImageExtensions.contains(ext) || supportedVideoExtensions.contains(ext) {
            return true
        }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video)
        }
        return false
    }

    private static func classifyExtension(_ ext: String) -> (supported: Bool, isVideo: Bool) {
        guard !ext.isEmpty, !excludedExtensions.contains(ext) else {
            return (false, false)
        }
        if supportedImageExtensions.contains(ext) {
            return (true, false)
        }
        if supportedVideoExtensions.contains(ext) {
            return (true, true)
        }
        if let type = UTType(filenameExtension: ext) {
            let isVideo = type.conforms(to: .movie) || type.conforms(to: .video)
            let isImage = type.conforms(to: .image)
            return (isImage || isVideo, isVideo)
        }
        return (false, false)
    }

    /// Scans a mix of files and folders, recursing into directories while skipping hidden files,
    /// symbolic links, non-regular files, oversized files, and macOS bundles/packages.
    /// Results are deduplicated on canonical path / file resource identifier and deterministically sorted.
    public static func scan(
        urls: [URL],
        excluding existingURLs: Set<URL> = [],
        maxDepth: Int = 16,
        maxFiles: Int = 50_000,
        maxPhotoBytes: Int64 = 200 * 1024 * 1024,
        maxVideoBytes: Int64 = 1_024 * 1024 * 1024
    ) -> [ScannedUploadFile] {
        let clampedMaxDepth = max(1, maxDepth)
        let clampedMaxFiles = max(0, maxFiles)
        guard clampedMaxFiles > 0 else { return [] }

        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isPackageKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .fileResourceIdentifierKey,
        ]
        let enumKeys = Array(resourceKeys)

        var seenPaths = Set<String>()
        var seenResourceIDs = Set<NSObject>()
        seenPaths.reserveCapacity(existingURLs.count)

        for existing in existingURLs where existing.isFileURL {
            let canonical = existing.resolvingSymlinksInPath().standardizedFileURL
            seenPaths.insert(canonical.path)
            if let resID = (try? existing.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject {
                seenResourceIDs.insert(resID)
            }
        }

        var extCache: [String: (supported: Bool, isVideo: Bool)] = [:]
        func classify(_ url: URL) -> (supported: Bool, isVideo: Bool) {
            let ext = url.pathExtension.lowercased()
            if let cached = extCache[ext] { return cached }
            let result = classifyExtension(ext)
            extCache[ext] = result
            return result
        }

        func recordUnique(canonicalPath: String, resourceID: NSObject?) -> Bool {
            if seenPaths.contains(canonicalPath) { return false }
            if let resourceID, seenResourceIDs.contains(resourceID) { return false }
            seenPaths.insert(canonicalPath)
            if let resourceID { seenResourceIDs.insert(resourceID) }
            return true
        }

        var results: [ScannedUploadFile] = []

        for rawURL in urls {
            if Task.isCancelled || results.count >= clampedMaxFiles { break }
            guard rawURL.isFileURL else { continue }

            // Read resource values BEFORE calling `.standardizedFileURL` to preserve cached stat metadata
            // and inspect whether the leaf entry itself is a symlink.
            guard let values = try? rawURL.resourceValues(forKeys: resourceKeys) else { continue }
            guard values.isSymbolicLink != true else { continue }

            let isDirectory = values.isDirectory ?? false
            let isPackage = values.isPackage ?? false

            if isDirectory && !isPackage {
                let canonicalRoot = rawURL.resolvingSymlinksInPath().standardizedFileURL
                let rootName = canonicalRoot.lastPathComponent
                let rootPath = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"

                guard let enumerator = fm.enumerator(
                    at: canonicalRoot,
                    includingPropertiesForKeys: enumKeys,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { continue }

                var folderMatches: [ScannedUploadFile] = []
                for case let childURL as URL in enumerator {
                    if Task.isCancelled || (results.count + folderMatches.count) >= clampedMaxFiles {
                        break
                    }
                    // Read prefetched resource values BEFORE standardizing or resolving paths.
                    guard let childVals = try? childURL.resourceValues(forKeys: resourceKeys) else { continue }

                    if childVals.isSymbolicLink == true {
                        if childVals.isDirectory == true {
                            enumerator.skipDescendants()
                        }
                        continue
                    }

                    if childVals.isDirectory == true {
                        if childVals.isPackage == true || enumerator.level >= clampedMaxDepth {
                            enumerator.skipDescendants()
                        }
                        continue
                    }

                    guard enumerator.level <= clampedMaxDepth else { continue }
                    guard childVals.isRegularFile == true else { continue }

                    let kind = classify(childURL)
                    guard kind.supported else { continue }

                    let fileSize = Int64(childVals.fileSize ?? 0)
                    let sizeLimit = kind.isVideo ? maxVideoBytes : maxPhotoBytes
                    guard fileSize > 0, fileSize <= sizeLimit else { continue }

                    let canonicalChild = childURL.resolvingSymlinksInPath().standardizedFileURL
                    guard SecureFileIO.isContained(canonicalChild, inside: canonicalRoot) else { continue }

                    let resID = childVals.fileResourceIdentifier as? NSObject
                    guard recordUnique(canonicalPath: canonicalChild.path, resourceID: resID) else { continue }

                    let relDir = relativeFolderLabel(
                        for: canonicalChild,
                        rootPath: rootPath,
                        rootName: rootName
                    )
                    folderMatches.append(ScannedUploadFile(
                        url: canonicalChild,
                        fileSize: fileSize,
                        isVideo: kind.isVideo,
                        relativeFolder: relDir
                    ))
                }
                folderMatches.sort {
                    $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
                }
                results.append(contentsOf: folderMatches)
            } else {
                guard !isDirectory, values.isRegularFile == true else { continue }

                let kind = classify(rawURL)
                guard kind.supported else { continue }

                let fileSize = Int64(values.fileSize ?? 0)
                let sizeLimit = kind.isVideo ? maxVideoBytes : maxPhotoBytes
                guard fileSize > 0, fileSize <= sizeLimit else { continue }

                let canonical = rawURL.resolvingSymlinksInPath().standardizedFileURL
                let resID = values.fileResourceIdentifier as? NSObject
                guard recordUnique(canonicalPath: canonical.path, resourceID: resID) else { continue }

                results.append(ScannedUploadFile(
                    url: canonical,
                    fileSize: fileSize,
                    isVideo: kind.isVideo,
                    relativeFolder: nil
                ))
            }
        }

        return results
    }

    private static func relativeFolderLabel(for fileURL: URL, rootPath: String, rootName: String) -> String {
        let parentPath = fileURL.deletingLastPathComponent().path
        if parentPath == String(rootPath.dropLast()) {
            return rootName
        }
        if parentPath.hasPrefix(rootPath) {
            let suffix = String(parentPath.dropFirst(rootPath.count))
            return suffix.isEmpty ? rootName : "\(rootName)/\(suffix)"
        }
        return rootName
    }
}

/// Pure per-file title and tag resolution for the upload queue.
public enum UploadMetadata {
    /// Resolves the final title for an uploaded file:
    /// 1. Per-file custom title if non-empty
    /// 2. Batch prefix + filename stem if batch prefix is non-empty
    /// 3. Filename stem otherwise
    public static func resolvedTitle(
        fileURL: URL,
        customTitle: String,
        batchPrefix: String
    ) -> String {
        let trimmedCustom = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            return trimmedCustom
        }
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let trimmedPrefix = batchPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedPrefix.isEmpty ? stem : "\(trimmedPrefix) \(stem)"
    }

    /// Merges batch-level tags and per-file tags with case-insensitive deduplication,
    /// preserving insertion order.
    public static func resolvedTags(batchTags: [String], customTags: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in batchTags + customTags {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
