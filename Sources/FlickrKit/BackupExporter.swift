import Foundation

/// Pure ordering helper for intra-album drag-and-drop reordering.
public enum AlbumOrdering {
    /// Moves `movingIDs` (preserving their relative order in `allIDs`) immediately before `targetID`.
    /// Returns `nil` when the move produces no order change.
    public static func reordered(
        allIDs: [String],
        moving movingIDs: [String],
        before targetID: String
    ) -> [String]? {
        let moveSet = Set(movingIDs)
        guard !moveSet.isEmpty, !moveSet.contains(targetID) else { return nil }

        let orderedMoved = allIDs.filter { moveSet.contains($0) }
        guard !orderedMoved.isEmpty else { return nil }

        var remaining = allIDs.filter { !moveSet.contains($0) }
        guard let targetIndex = remaining.firstIndex(of: targetID) else { return nil }
        remaining.insert(contentsOf: orderedMoved, at: targetIndex)

        return remaining == allIDs ? nil : remaining
    }
}

/// Configuration for incremental local archive / backup exports.
public struct BackupOptions: Sendable, Equatable {
    public var size: PhotoSize
    public var skipExisting: Bool
    public var writeJSONSidecars: Bool
    public var writeManifest: Bool
    public var organizeIntoAlbumFolders: Bool
    public var maxConcurrent: Int

    public init(
        size: PhotoSize = .original,
        skipExisting: Bool = true,
        writeJSONSidecars: Bool = true,
        writeManifest: Bool = true,
        organizeIntoAlbumFolders: Bool = true,
        maxConcurrent: Int = 4
    ) {
        self.size = size
        self.skipExisting = skipExisting
        self.writeJSONSidecars = writeJSONSidecars
        self.writeManifest = writeManifest
        self.organizeIntoAlbumFolders = organizeIntoAlbumFolders
        self.maxConcurrent = maxConcurrent
    }
}

public struct BackupProgress: Sendable {
    public var completed: Int
    public var total: Int
    public var downloaded: Int
    public var skipped: Int
    public var failed: Int
    public var bytesDownloaded: Int64
    public var currentFile: String

    public init(
        completed: Int,
        total: Int,
        downloaded: Int,
        skipped: Int,
        failed: Int,
        bytesDownloaded: Int64,
        currentFile: String
    ) {
        self.completed = completed
        self.total = total
        self.downloaded = downloaded
        self.skipped = skipped
        self.failed = failed
        self.bytesDownloaded = bytesDownloaded
        self.currentFile = currentFile
    }
}

public struct BackupFailure: Sendable, Identifiable {
    public var photo: Photo
    public var error: String
    public var id: String { photo.id }

    public init(photo: Photo, error: String) {
        self.photo = photo
        self.error = error
    }
}

public struct BackupSummary: Sendable {
    public var total: Int
    public var downloaded: Int
    public var skipped: Int
    public var failures: [BackupFailure]
    public var bytesDownloaded: Int64
    public var manifestURL: URL?

    public var succeededCount: Int { downloaded + skipped }

    public init(
        total: Int,
        downloaded: Int,
        skipped: Int,
        failures: [BackupFailure],
        bytesDownloaded: Int64,
        manifestURL: URL?
    ) {
        self.total = total
        self.downloaded = downloaded
        self.skipped = skipped
        self.failures = failures
        self.bytesDownloaded = bytesDownloaded
        self.manifestURL = manifestURL
    }
}

/// One planned export entry (a photo plus the destination folder(s) it belongs in).
public struct BackupPlanItem: Sendable {
    public var photo: Photo
    public var folders: [String] // Relative subfolder names; empty string = root destination
    public var albumNames: [String]

    public init(photo: Photo, folders: [String], albumNames: [String]) {
        self.photo = photo
        self.folders = folders
        self.albumNames = albumNames
    }
}

/// Incremental, sidecar-aware Flickr library and album backup exporter.
///
/// - Uses deterministic `<cleanTitle>_<photoID>.<ext>` filenames so re-running against
///   the same folder skips files already on disk.
/// - On macOS APFS, photos belonging to multiple albums are downloaded once and cloned
///   (copy-on-write) into any additional album folders so every album directory is complete.
/// - Optionally writes `.json` metadata sidecars (title, description, tags, albums, EXIF,
///   and AI Vision analysis) alongside every photo plus a root `backup-manifest.json`.
public actor BackupExporter {
    private let client: FlickrClient

    public init(client: FlickrClient) {
        self.client = client
    }

    /// Builds a structured backup plan for a full library, single album, or flat selection.
    public static func buildPlan(
        photos: [Photo],
        albums: [Album] = [],
        albumMemberships: [String: [String]] = [:],
        organizeIntoAlbumFolders: Bool
    ) -> [BackupPlanItem] {
        guard organizeIntoAlbumFolders, !albums.isEmpty else {
            return photos.map { BackupPlanItem(photo: $0, folders: [""], albumNames: []) }
        }

        // Map photoID -> ordered list of albums it belongs to
        let albumByID = Dictionary(uniqueKeysWithValues: albums.map { ($0.id, $0) })
        var photoAlbums: [String: [Album]] = [:]
        for album in albums {
            for photoID in albumMemberships[album.id] ?? [] {
                photoAlbums[photoID, default: []].append(album)
            }
        }

        // Disambiguate duplicate album titles cleanly (`Trip` + `Trip_<albumID>`).
        var titleCounts: [String: Int] = [:]
        for album in albums {
            let safeAlbumID = SecureFileIO.sanitizedIdentifier(album.id, fallback: "album")
            let clean = sanitizedFolderName(album.title, fallback: safeAlbumID)
            titleCounts[clean, default: 0] += 1
        }
        func folderName(for album: Album) -> String {
            let safeAlbumID = SecureFileIO.sanitizedIdentifier(album.id, fallback: "album")
            let clean = sanitizedFolderName(album.title, fallback: safeAlbumID)
            if (titleCounts[clean] ?? 0) > 1 {
                return "\(clean)_\(safeAlbumID)"
            }
            return clean
        }

        return photos.map { photo in
            let memberAlbums = (photoAlbums[photo.id] ?? []).compactMap { albumByID[$0.id] }
            if memberAlbums.isEmpty {
                return BackupPlanItem(photo: photo, folders: ["Not in an Album"], albumNames: [])
            }
            let folders = memberAlbums.map(folderName(for:))
            let names = memberAlbums.map(\.title)
            return BackupPlanItem(photo: photo, folders: folders, albumNames: names)
        }
    }

    public func export(
        plan: [BackupPlanItem],
        into rootDirectory: URL,
        options: BackupOptions,
        exifByPhotoID: [String: [ExifEntry]] = [:],
        visionByPhotoID: [String: VisionResult] = [:],
        onProgress: @Sendable @escaping (BackupProgress) -> Void
    ) async -> BackupSummary {
        // Pre-create unique directories and build a single-pass O(N) directory index once.
        let prepared = Self.prepareDirectoriesAndIndex(
            plan: plan,
            rootDirectory: rootDirectory,
            skipExisting: options.skipExisting
        )

        var downloaded = 0
        var skipped = 0
        var failures: [BackupFailure] = []
        var bytesDownloaded: Int64 = 0
        let total = plan.count
        let client = self.client

        _ = await runConcurrent(plan, maxConcurrent: options.maxConcurrent) { item in
            await Self.exportOne(
                client: client,
                item: item,
                rootDirectory: rootDirectory,
                dirByFolder: prepared.dirByFolder,
                existingByDir: prepared.existingByDir,
                options: options,
                exif: exifByPhotoID[item.photo.id],
                vision: visionByPhotoID[item.photo.id]
            )
        } onResult: { outcome, completed, _ in
            switch outcome {
            case let .downloaded(bytes, name):
                downloaded += 1
                bytesDownloaded += bytes
                onProgress(BackupProgress(
                    completed: completed, total: total,
                    downloaded: downloaded, skipped: skipped, failed: failures.count,
                    bytesDownloaded: bytesDownloaded, currentFile: name
                ))
            case let .skipped(name):
                skipped += 1
                onProgress(BackupProgress(
                    completed: completed, total: total,
                    downloaded: downloaded, skipped: skipped, failed: failures.count,
                    bytesDownloaded: bytesDownloaded, currentFile: name
                ))
            case let .failed(photo, message):
                failures.append(BackupFailure(photo: photo, error: message))
                onProgress(BackupProgress(
                    completed: completed, total: total,
                    downloaded: downloaded, skipped: skipped, failed: failures.count,
                    bytesDownloaded: bytesDownloaded, currentFile: photo.title.isEmpty ? photo.id : photo.title
                ))
            }
        }

        var manifestURL: URL?
        if options.writeManifest, !Task.isCancelled {
            manifestURL = Self.writeManifestIfSafe(
                rootDirectory: rootDirectory,
                total: total,
                downloaded: downloaded,
                skipped: skipped,
                failures: failures,
                bytesDownloaded: bytesDownloaded,
                options: options
            )
        }

        return BackupSummary(
            total: total,
            downloaded: downloaded,
            skipped: skipped,
            failures: failures,
            bytesDownloaded: bytesDownloaded,
            manifestURL: manifestURL
        )
    }

    private enum ItemOutcome: Sendable {
        case downloaded(bytes: Int64, name: String)
        case skipped(name: String)
        case failed(Photo, String)
    }

    private struct PreparedDirectories: Sendable {
        let dirByFolder: [String: URL]
        let existingByDir: [URL: [String: URL]]
    }

    private nonisolated static func prepareDirectoriesAndIndex(
        plan: [BackupPlanItem],
        rootDirectory: URL,
        skipExisting: Bool
    ) -> PreparedDirectories {
        let fm = FileManager.default
        if !isSymlink(rootDirectory) {
            try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        }

        var dirByFolder: [String: URL] = [:]
        for item in plan {
            for folder in item.folders where dirByFolder[folder] == nil {
                let dir = folder.isEmpty
                    ? rootDirectory
                    : rootDirectory.appendingPathComponent(folder, isDirectory: true)
                guard !isSymlink(dir), SecureFileIO.isContained(dir, inside: rootDirectory) else {
                    continue
                }
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                if !isSymlink(dir), SecureFileIO.isContained(dir, inside: rootDirectory) {
                    dirByFolder[folder] = dir
                }
            }
        }

        var existingByDir: [URL: [String: URL]] = [:]
        if skipExisting {
            let uniqueDirs = Set(dirByFolder.values)
            existingByDir.reserveCapacity(uniqueDirs.count)
            for dir in uniqueDirs {
                existingByDir[dir] = indexExistingPhotoFiles(in: dir, rootDirectory: rootDirectory)
            }
        }
        return PreparedDirectories(dirByFolder: dirByFolder, existingByDir: existingByDir)
    }

    private nonisolated static func indexExistingPhotoFiles(
        in directory: URL,
        rootDirectory: URL
    ) -> [String: URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        var index: [String: URL] = [:]
        index.reserveCapacity(files.count)
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard ext != "json" else { continue }
            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  (vals.fileSize ?? 0) > 0,
                  SecureFileIO.isContained(file, inside: rootDirectory)
            else { continue }

            let stem = file.deletingPathExtension().lastPathComponent
            if index[stem] == nil {
                index[stem] = file
            }
            var searchStart = stem.startIndex
            while let underscore = stem[searchStart...].firstIndex(of: "_") {
                let next = stem.index(after: underscore)
                if next < stem.endIndex {
                    let suffix = String(stem[next...])
                    if index[suffix] == nil {
                        index[suffix] = file
                    }
                }
                searchStart = next
            }
        }
        return index
    }

    private nonisolated static func isAllowedDownloadURL(_ url: URL, isVideo: Bool) -> Bool {
        isVideo ? URLValidator.isValidFlickrVideoURL(url) : URLValidator.isValidFlickrMediaURL(url)
    }

    private nonisolated static func isSymlink(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType
        else { return false }
        return type == .typeSymbolicLink
    }

    private nonisolated static func validateDestination(_ dest: URL, inside rootDirectory: URL) throws {
        guard !isSymlink(dest) else {
            throw FlickrError.malformedResponse("refusing to overwrite symbolic link at \(dest.lastPathComponent)")
        }
        guard SecureFileIO.isContained(dest, inside: rootDirectory) else {
            throw FlickrError.malformedResponse("destination path escapes backup root directory")
        }
    }

    private nonisolated static func exportOne(
        client: FlickrClient,
        item: BackupPlanItem,
        rootDirectory: URL,
        dirByFolder: [String: URL],
        existingByDir: [URL: [String: URL]],
        options: BackupOptions,
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) async -> ItemOutcome {
        do {
            try Task.checkCancellation()
            let targetDirs = try item.folders.map { folder -> URL in
                guard let dir = dirByFolder[folder] else {
                    throw FlickrError.malformedResponse("destination folder escapes backup root directory")
                }
                return dir
            }
            guard let primaryDir = targetDirs.first else {
                return .failed(item.photo, "No destination directory")
            }

            let safePhotoID = SecureFileIO.sanitizedIdentifier(item.photo.id, fallback: "photo")

            // Incremental check using pre-scanned O(1) directory index (zero per-photo directory re-scans).
            if options.skipExisting,
               let dirIndex = existingByDir[primaryDir],
               let existingFile = dirIndex[item.photo.id] ?? dirIndex[safePhotoID],
               !isSymlink(existingFile),
               SecureFileIO.isContained(existingFile, inside: rootDirectory) {
                try mirrorExistingFileAndSidecars(
                    existingFile: existingFile,
                    extraDirs: Array(targetDirs.dropFirst()),
                    rootDirectory: rootDirectory,
                    item: item,
                    writeSidecars: options.writeJSONSidecars,
                    exif: exif,
                    vision: vision
                )
                return .skipped(name: existingFile.lastPathComponent)
            }

            let isVideo = item.photo.media.lowercased() == "video"
            let url = try await resolveURL(client: client, for: item.photo, size: options.size, isVideo: isVideo)
            guard isAllowedDownloadURL(url, isVideo: isVideo) else {
                return .failed(item.photo, "Untrusted download URL")
            }

            let (temp, response) = try await client.session.download(from: url)
            do {
                if let finalURL = response.url, !isAllowedDownloadURL(finalURL, isVideo: isVideo) {
                    try? FileManager.default.removeItem(at: temp)
                    return .failed(item.photo, "Blocked redirect to untrusted host")
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: temp)
                    return .failed(item.photo, "HTTP \(http.statusCode)")
                }

                let ext = SecureFileIO.sanitizedExtension(url.pathExtension, fallback: "jpg")
                let filename = canonicalFilename(for: item.photo, extension: ext)
                let fileSize = try finalizeDownloadedFile(
                    tempFile: temp,
                    filename: filename,
                    primaryDir: primaryDir,
                    extraDirs: Array(targetDirs.dropFirst()),
                    rootDirectory: rootDirectory,
                    item: item,
                    writeSidecars: options.writeJSONSidecars,
                    exif: exif,
                    vision: vision
                )
                return .downloaded(bytes: fileSize, name: filename)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
        } catch is CancellationError {
            return .failed(item.photo, "Cancelled")
        } catch {
            return .failed(item.photo, error.localizedDescription)
        }
    }

    private nonisolated static func mirrorExistingFileAndSidecars(
        existingFile: URL,
        extraDirs: [URL],
        rootDirectory: URL,
        item: BackupPlanItem,
        writeSidecars: Bool,
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) throws {
        let sidecarData: Data? = writeSidecars
            ? (try? encodeSidecar(photo: item.photo, albums: item.albumNames, exif: exif, vision: vision))
            : nil

        let fm = FileManager.default
        for extraDir in extraDirs {
            let mirror = extraDir.appendingPathComponent(existingFile.lastPathComponent)
            guard !isSymlink(mirror), SecureFileIO.isContained(mirror, inside: rootDirectory) else { continue }
            if !fm.fileExists(atPath: mirror.path) {
                try? fm.copyItem(at: existingFile, to: mirror)
            }
            if let sidecarData {
                writeSidecarData(sidecarData, for: mirror, inside: rootDirectory)
            }
        }
        if let sidecarData {
            writeSidecarData(sidecarData, for: existingFile, inside: rootDirectory)
        }
    }

    private nonisolated static func finalizeDownloadedFile(
        tempFile: URL,
        filename: String,
        primaryDir: URL,
        extraDirs: [URL],
        rootDirectory: URL,
        item: BackupPlanItem,
        writeSidecars: Bool,
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) throws -> Int64 {
        let fm = FileManager.default
        let primaryDest = primaryDir.appendingPathComponent(filename)
        try validateDestination(primaryDest, inside: rootDirectory)

        if fm.fileExists(atPath: primaryDest.path) {
            try fm.removeItem(at: primaryDest)
        }
        try fm.moveItem(at: tempFile, to: primaryDest)

        let fileSize = Int64((try? fm.attributesOfItem(atPath: primaryDest.path)[.size] as? Int64) ?? 0)

        let sidecarData: Data? = writeSidecars
            ? (try? encodeSidecar(photo: item.photo, albums: item.albumNames, exif: exif, vision: vision))
            : nil

        if let sidecarData {
            writeSidecarData(sidecarData, for: primaryDest, inside: rootDirectory)
        }

        // Copy-on-write clone into any additional album directories this photo belongs to.
        for extraDir in extraDirs {
            let mirror = extraDir.appendingPathComponent(filename)
            guard !isSymlink(mirror), SecureFileIO.isContained(mirror, inside: rootDirectory) else { continue }
            if fm.fileExists(atPath: mirror.path) {
                try? fm.removeItem(at: mirror)
            }
            try? fm.copyItem(at: primaryDest, to: mirror)
            if let sidecarData {
                writeSidecarData(sidecarData, for: mirror, inside: rootDirectory)
            }
        }

        return fileSize
    }

    private nonisolated static func writeSidecarData(_ data: Data, for photoFile: URL, inside rootDirectory: URL) {
        let sidecarURL = photoFile.appendingPathExtension("json")
        guard !isSymlink(sidecarURL), SecureFileIO.isContained(sidecarURL, inside: rootDirectory) else { return }
        try? data.write(to: sidecarURL, options: .atomic)
    }

    private nonisolated static func writeManifestIfSafe(
        rootDirectory: URL,
        total: Int,
        downloaded: Int,
        skipped: Int,
        failures: [BackupFailure],
        bytesDownloaded: Int64,
        options: BackupOptions
    ) -> URL? {
        let dest = rootDirectory.appendingPathComponent("backup-manifest.json")
        guard !isSymlink(dest), SecureFileIO.isContained(dest, inside: rootDirectory) else { return nil }
        guard let data = try? encodeManifest(
            total: total,
            downloaded: downloaded,
            skipped: skipped,
            failures: failures,
            bytesDownloaded: bytesDownloaded,
            options: options
        ) else { return nil }
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch {
            return nil
        }
    }

    private nonisolated static func resolveURL(
        client: FlickrClient,
        for photo: Photo,
        size: PhotoSize,
        isVideo: Bool
    ) async throws -> URL {
        if let direct = photo.url(size: size), isAllowedDownloadURL(direct, isVideo: isVideo) {
            return direct
        }

        let available = try await client.sizes(for: photo.id)
        let preferred: [String]
        switch size {
        case .original: preferred = ["Original", "Large 2048", "Large 1600", "Large"]
        case .large: preferred = ["Large", "Large 1600", "Medium 800", "Medium"]
        case .medium: preferred = ["Medium 640", "Medium", "Small 320"]
        case .small: preferred = ["Small 320", "Small", "Thumbnail"]
        case .thumbnail: preferred = ["Large Square", "Square", "Thumbnail"]
        }
        for label in preferred {
            if let match = available.first(where: { $0.label == label }),
               let url = URL(string: match.url),
               isAllowedDownloadURL(url, isVideo: isVideo) {
                return url
            }
        }
        if let fallback = available.reversed().compactMap({ URL(string: $0.url) }).first(where: {
            isAllowedDownloadURL($0, isVideo: isVideo)
        }) {
            return fallback
        }
        throw FlickrError.malformedResponse("no valid downloadable size for photo \(photo.id)")
    }

    // MARK: - Deterministic Naming, Sidecars & Manifest

    private nonisolated static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    public static func sanitizedFolderName(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallback
        }
        return String(cleaned.prefix(80))
    }

    public static func canonicalFilename(for photo: Photo, extension ext: String) -> String {
        let cleanExt = SecureFileIO.sanitizedExtension(ext, fallback: "jpg")
        let safeID = SecureFileIO.sanitizedIdentifier(photo.id, fallback: "photo")
        let cleanTitle = sanitizedFolderName(photo.title, fallback: "")
        let base = cleanTitle.isEmpty ? safeID : "\(cleanTitle)_\(safeID)"
        return "\(base).\(cleanExt)"
    }

    /// Detects whether `photoID` was already exported to `directory` (ignoring `.json` sidecars and symlinks).
    public static func existingPhotoFile(photoID: String, in directory: URL) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let safeID = SecureFileIO.sanitizedIdentifier(photoID, fallback: "photo")
        let suffixRaw = "_\(photoID)"
        let suffixSafe = "_\(safeID)"
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard ext != "json" else { continue }
            let stem = file.deletingPathExtension().lastPathComponent
            let matches = stem == photoID || stem.hasSuffix(suffixRaw)
                || stem == safeID || stem.hasSuffix(suffixSafe)
            guard matches else { continue }
            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  (vals.fileSize ?? 0) > 0,
                  SecureFileIO.isContained(file, inside: directory)
            else { continue }
            return file
        }
        return nil
    }

    public static func encodeSidecar(
        photo: Photo,
        albums: [String],
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) throws -> Data {
        struct Sidecar: Encodable {
            struct VisionSummary: Encodable {
                let model: String
                let summary: String
                let suggestedTitle: String
                let suggestedTags: [String]
                let subjects: [String]
                let quality: String
                let notes: String
            }
            let id: String
            let ownerID: String
            let title: String
            let description: String
            let tags: [String]
            let albums: [String]
            let visibility: String
            let media: String
            let dateTaken: String?
            let dateUploaded: String?
            let views: Int
            let faves: Int
            let comments: Int
            let license: String
            let originalWidth: Int?
            let originalHeight: Int?
            let latitude: Double?
            let longitude: Double?
            let flickrURL: String?
            let exif: [String: String]?
            let aiVision: VisionSummary?
        }

        let exifMap: [String: String]? = exif.flatMap { entries in
            guard !entries.isEmpty else { return nil }
            var map: [String: String] = [:]
            for e in entries where !e.displayValue.isEmpty {
                let key = e.label.isEmpty ? e.tag : e.label
                if map[key] == nil { map[key] = e.displayValue }
            }
            return map.isEmpty ? nil : map
        }

        let visionBlock: Sidecar.VisionSummary? = vision?.analysis.map { a in
            .init(
                model: vision?.model ?? "",
                summary: a.summary,
                suggestedTitle: a.suggestedTitle,
                suggestedTags: a.suggestedTags,
                subjects: a.subjects,
                quality: a.quality,
                notes: a.notes
            )
        }

        let sidecar = Sidecar(
            id: photo.id,
            ownerID: photo.ownerID,
            title: photo.title,
            description: photo.description,
            tags: photo.tags,
            albums: albums,
            visibility: photo.visibility.label,
            media: photo.media,
            dateTaken: photo.formattedDateTaken,
            dateUploaded: photo.dateUploaded?.ISO8601Format(),
            views: photo.views,
            faves: photo.faves,
            comments: photo.comments,
            license: photo.license,
            originalWidth: photo.originalWidth,
            originalHeight: photo.originalHeight,
            latitude: photo.latitude,
            longitude: photo.longitude,
            flickrURL: photo.webURL?.absoluteString,
            exif: exifMap,
            aiVision: visionBlock
        )

        return try makeJSONEncoder().encode(sidecar)
    }

    private static func encodeManifest(
        total: Int,
        downloaded: Int,
        skipped: Int,
        failures: [BackupFailure],
        bytesDownloaded: Int64,
        options: BackupOptions
    ) throws -> Data {
        struct Manifest: Encodable {
            struct FailedEntry: Encodable { let photoID: String; let title: String; let error: String }
            let exportedAt: String
            let size: String
            let totalPhotos: Int
            let downloaded: Int
            let skippedExisting: Int
            let failedCount: Int
            let bytesDownloaded: Int64
            let wroteJSONSidecars: Bool
            let organizedIntoAlbums: Bool
            let failures: [FailedEntry]
        }

        let manifest = Manifest(
            exportedAt: Date().ISO8601Format(),
            size: options.size.rawValue,
            totalPhotos: total,
            downloaded: downloaded,
            skippedExisting: skipped,
            failedCount: failures.count,
            bytesDownloaded: bytesDownloaded,
            wroteJSONSidecars: options.writeJSONSidecars,
            organizedIntoAlbums: options.organizeIntoAlbumFolders,
            failures: failures.map { .init(photoID: $0.photo.id, title: $0.photo.title, error: $0.error) }
        )
        return try makeJSONEncoder().encode(manifest)
    }
}
