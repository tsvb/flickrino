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

/// What a scan found, and what it left out.
public struct UploadScan: Sendable {
    public enum SkipReason: CaseIterable, Sendable {
        case tooLarge
        case unsupported
        case empty
        case unreadable
        case link
        case tooDeep
        case overLimit

        public var label: String {
            switch self {
            case .tooLarge: "too large"
            case .unsupported: "unsupported"
            case .empty: "empty"
            case .unreadable: "unreadable"
            case .link: "links"
            case .tooDeep: "in folders nested too deep"
            case .overLimit: "over the limit for one scan"
            }
        }
    }

    public var files: [ScannedUploadFile] = []
    /// Counts of what was left out. A folder that couldn't be opened counts as one.
    /// Hidden files and files already in the list are not mentioned.
    public var skipped: [SkipReason: Int] = [:]

    /// For example "12 skipped: 3 too large, 9 unsupported." Nil if nothing was.
    public static func summary(of skipped: [SkipReason: Int]) -> String? {
        let parts = SkipReason.allCases.compactMap { reason in
            skipped[reason].map { "\($0.formatted()) \(reason.label)" }
        }
        guard !parts.isEmpty else { return nil }
        return "\(skipped.values.reduce(0, +).formatted()) skipped: \(parts.joined(separator: ", "))."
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
        scanCountingSkips(
            urls: urls, excluding: existingURLs, maxDepth: maxDepth, maxFiles: maxFiles,
            maxPhotoBytes: maxPhotoBytes, maxVideoBytes: maxVideoBytes
        ).files
    }

    /// The same as `scan`, along with how many files were left out and why.
    public static func scanCountingSkips(
        urls: [URL],
        excluding existingURLs: Set<URL> = [],
        maxDepth: Int = 16,
        maxFiles: Int = 50_000,
        maxPhotoBytes: Int64 = 200 * 1024 * 1024,
        maxVideoBytes: Int64 = 1_024 * 1024 * 1024
    ) -> UploadScan {
        let clampedMaxDepth = max(1, maxDepth)
        let clampedMaxFiles = max(0, maxFiles)
        guard clampedMaxFiles > 0 else { return UploadScan() }

        var skipped: [UploadScan.SkipReason: Int] = [:]
        func skip(_ reason: UploadScan.SkipReason) { skipped[reason, default: 0] += 1 }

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
            if Task.isCancelled { break }
            guard rawURL.isFileURL else { skip(.unsupported); continue }

            // Read resource values BEFORE calling `.standardizedFileURL` to preserve cached stat metadata
            // and inspect whether the leaf entry itself is a symlink.
            guard let values = try? rawURL.resourceValues(forKeys: resourceKeys) else { skip(.unreadable); continue }
            guard values.isSymbolicLink != true else { skip(.link); continue }

            let isDirectory = values.isDirectory ?? false
            let isPackage = values.isPackage ?? false

            if isDirectory && !isPackage {
                let canonicalRoot = rawURL.resolvingSymlinksInPath().standardizedFileURL
                let rootName = canonicalRoot.lastPathComponent
                let rootPath = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"

                guard let enumerator = fm.enumerator(
                    at: canonicalRoot,
                    includingPropertiesForKeys: enumKeys,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, _ in
                        skip(.unreadable)
                        return true
                    }
                ) else { skip(.unreadable); continue }

                var folderMatches: [ScannedUploadFile] = []
                for case let childURL as URL in enumerator {
                    if Task.isCancelled { break }
                    // Read prefetched resource values BEFORE standardizing or resolving paths.
                    guard let childVals = try? childURL.resourceValues(forKeys: resourceKeys) else {
                        skip(.unreadable)
                        continue
                    }

                    if childVals.isSymbolicLink == true {
                        skip(.link)
                        if childVals.isDirectory == true {
                            enumerator.skipDescendants()
                        }
                        continue
                    }

                    if childVals.isDirectory == true {
                        if childVals.isPackage == true {
                            skip(.unsupported)
                            enumerator.skipDescendants()
                        } else if enumerator.level >= clampedMaxDepth {
                            skip(.tooDeep)
                            enumerator.skipDescendants()
                        }
                        continue
                    }

                    guard enumerator.level <= clampedMaxDepth else { skip(.tooDeep); continue }
                    guard childVals.isRegularFile == true else { skip(.unsupported); continue }

                    let kind = classify(childURL)
                    guard kind.supported else { skip(.unsupported); continue }

                    let fileSize = Int64(childVals.fileSize ?? 0)
                    let sizeLimit = kind.isVideo ? maxVideoBytes : maxPhotoBytes
                    guard fileSize > 0 else { skip(.empty); continue }
                    guard fileSize <= sizeLimit else { skip(.tooLarge); continue }

                    let canonicalChild = childURL.resolvingSymlinksInPath().standardizedFileURL
                    guard SecureFileIO.isContained(canonicalChild, inside: canonicalRoot) else { skip(.link); continue }

                    let resID = childVals.fileResourceIdentifier as? NSObject
                    guard (results.count + folderMatches.count) < clampedMaxFiles else { skip(.overLimit); continue }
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
                guard !isDirectory, values.isRegularFile == true else { skip(.unsupported); continue }

                let kind = classify(rawURL)
                guard kind.supported else { skip(.unsupported); continue }

                let fileSize = Int64(values.fileSize ?? 0)
                let sizeLimit = kind.isVideo ? maxVideoBytes : maxPhotoBytes
                guard fileSize > 0 else { skip(.empty); continue }
                guard fileSize <= sizeLimit else { skip(.tooLarge); continue }

                let canonical = rawURL.resolvingSymlinksInPath().standardizedFileURL
                let resID = values.fileResourceIdentifier as? NSObject
                guard results.count < clampedMaxFiles else { skip(.overLimit); continue }
                guard recordUnique(canonicalPath: canonical.path, resourceID: resID) else { continue }

                results.append(ScannedUploadFile(
                    url: canonical,
                    fileSize: fileSize,
                    isVideo: kind.isVideo,
                    relativeFolder: nil
                ))
            }
        }

        return UploadScan(files: results, skipped: skipped)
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
