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

    /// Scans a mix of files and folders, recursing into directories while skipping hidden files
    /// and macOS bundles/packages. Results are deduplicated and deterministically sorted.
    public static func scan(
        urls: [URL],
        excluding existingURLs: Set<URL> = []
    ) -> [ScannedUploadFile] {
        let fm = FileManager.default
        var seen = Set(existingURLs.map { $0.standardizedFileURL })
        var results: [ScannedUploadFile] = []

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey])
            let isDirectory = values?.isDirectory ?? false
            let isPackage = values?.isPackage ?? false

            if isDirectory && !isPackage {
                let rootName = url.lastPathComponent
                let rootPath = url.path.hasSuffix("/") ? url.path : url.path + "/"

                guard let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { continue }

                var folderMatches: [ScannedUploadFile] = []
                for case let childURL as URL in enumerator {
                    let standardized = childURL.standardizedFileURL
                    guard let childVals = try? standardized.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                          childVals.isRegularFile == true,
                          isSupportedMediaFile(standardized),
                          seen.insert(standardized).inserted
                    else { continue }

                    let relDir = relativeFolderLabel(
                        for: standardized,
                        rootPath: rootPath,
                        rootName: rootName
                    )
                    folderMatches.append(ScannedUploadFile(
                        url: standardized,
                        fileSize: Int64(childVals.fileSize ?? 0),
                        isVideo: isVideoFile(standardized),
                        relativeFolder: relDir
                    ))
                }
                folderMatches.sort {
                    $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
                }
                results.append(contentsOf: folderMatches)
            } else {
                guard isSupportedMediaFile(url), seen.insert(url).inserted else { continue }
                results.append(ScannedUploadFile(
                    url: url,
                    fileSize: Int64(values?.fileSize ?? 0),
                    isVideo: isVideoFile(url),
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
