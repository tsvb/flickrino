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

        // Disambiguate duplicate album titles cleanly (`Trip` + `Trip (albumID)`).
        var titleCounts: [String: Int] = [:]
        for album in albums {
            let clean = sanitizedFolderName(album.title, fallback: album.id)
            titleCounts[clean, default: 0] += 1
        }
        func folderName(for album: Album) -> String {
            let clean = sanitizedFolderName(album.title, fallback: album.id)
            if (titleCounts[clean] ?? 0) > 1 {
                return "\(clean)_\(album.id)"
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
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

        var downloaded = 0
        var skipped = 0
        var failures: [BackupFailure] = []
        var bytesDownloaded: Int64 = 0
        let total = plan.count

        _ = await runConcurrent(plan, maxConcurrent: options.maxConcurrent) { [self] item in
            await self.exportOne(
                item: item,
                rootDirectory: rootDirectory,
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
            let dest = rootDirectory.appendingPathComponent("backup-manifest.json")
            if let data = try? Self.encodeManifest(
                total: total,
                downloaded: downloaded,
                skipped: skipped,
                failures: failures,
                bytesDownloaded: bytesDownloaded,
                options: options
            ) {
                try? data.write(to: dest, options: .atomic)
                manifestURL = dest
            }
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

    private func exportOne(
        item: BackupPlanItem,
        rootDirectory: URL,
        options: BackupOptions,
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) async -> ItemOutcome {
        do {
            try Task.checkCancellation()
            let targetDirs = item.folders.map { folder -> URL in
                let dir = folder.isEmpty ? rootDirectory : rootDirectory.appendingPathComponent(folder, isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            }
            guard let primaryDir = targetDirs.first else {
                return .failed(item.photo, "No destination directory")
            }

            // Incremental check: if the photo already exists in primaryDir, reuse it without hitting Flickr!
            if options.skipExisting, let existingFile = Self.existingPhotoFile(photoID: item.photo.id, in: primaryDir) {
                for extraDir in targetDirs.dropFirst() {
                    let mirror = extraDir.appendingPathComponent(existingFile.lastPathComponent)
                    if !FileManager.default.fileExists(atPath: mirror.path) {
                        try? FileManager.default.copyItem(at: existingFile, to: mirror)
                    }
                    if options.writeJSONSidecars {
                        Self.writeSidecarIfNeeded(for: mirror, item: item, exif: exif, vision: vision)
                    }
                }
                if options.writeJSONSidecars {
                    Self.writeSidecarIfNeeded(for: existingFile, item: item, exif: exif, vision: vision)
                }
                return .skipped(name: existingFile.lastPathComponent)
            }

            let url = try await resolveURL(for: item.photo, size: options.size)
            let (temp, response) = try await client.session.download(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: temp)
                return .failed(item.photo, "HTTP \(http.statusCode)")
            }

            let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension.lowercased()
            let filename = Self.canonicalFilename(for: item.photo, extension: ext)
            let primaryDest = primaryDir.appendingPathComponent(filename)

            if FileManager.default.fileExists(atPath: primaryDest.path) {
                try? FileManager.default.removeItem(at: primaryDest)
            }
            try FileManager.default.moveItem(at: temp, to: primaryDest)

            let fileSize = Int64((try? FileManager.default.attributesOfItem(atPath: primaryDest.path)[.size] as? Int64) ?? 0)

            if options.writeJSONSidecars {
                Self.writeSidecarIfNeeded(for: primaryDest, item: item, exif: exif, vision: vision)
            }

            // Copy-on-write clone into any additional album directories this photo belongs to.
            for extraDir in targetDirs.dropFirst() {
                let mirror = extraDir.appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: mirror.path) {
                    try? FileManager.default.removeItem(at: mirror)
                }
                try? FileManager.default.copyItem(at: primaryDest, to: mirror)
                if options.writeJSONSidecars {
                    Self.writeSidecarIfNeeded(for: mirror, item: item, exif: exif, vision: vision)
                }
            }

            return .downloaded(bytes: fileSize, name: filename)
        } catch is CancellationError {
            return .failed(item.photo, "Cancelled")
        } catch {
            return .failed(item.photo, error.localizedDescription)
        }
    }

    private func resolveURL(for photo: Photo, size: PhotoSize) async throws -> URL {
        if let direct = photo.url(size: size) { return direct }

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
            if let match = available.first(where: { $0.label == label }), let url = URL(string: match.url) {
                return url
            }
        }
        guard let fallback = available.last, let url = URL(string: fallback.url) else {
            throw FlickrError.malformedResponse("no downloadable size for photo \(photo.id)")
        }
        return url
    }

    // MARK: - Deterministic Naming, Sidecars & Manifest

    public static func sanitizedFolderName(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(80))
    }

    public static func canonicalFilename(for photo: Photo, extension ext: String) -> String {
        let cleanExt = ext.isEmpty ? "jpg" : ext.lowercased()
        let cleanTitle = sanitizedFolderName(photo.title, fallback: "")
        let base = cleanTitle.isEmpty ? photo.id : "\(cleanTitle)_\(photo.id)"
        return "\(base).\(cleanExt)"
    }

    /// Detects whether `photoID` was already exported to `directory` (ignoring `.json` sidecars).
    public static func existingPhotoFile(photoID: String, in directory: URL) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let suffix = "_\(photoID)"
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard ext != "json" else { continue }
            let stem = file.deletingPathExtension().lastPathComponent
            guard stem == photoID || stem.hasSuffix(suffix) else { continue }
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > 0 { return file }
        }
        return nil
    }

    private static func writeSidecarIfNeeded(
        for photoFile: URL,
        item: BackupPlanItem,
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) {
        let sidecarURL = photoFile.appendingPathExtension("json")
        if let data = try? encodeSidecar(photo: item.photo, albums: item.albumNames, exif: exif, vision: vision) {
            try? data.write(to: sidecarURL, options: .atomic)
        }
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

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(sidecar)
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(manifest)
    }
}
