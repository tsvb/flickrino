import Foundation
import ImageIO
import Synchronization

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
    /// What is being backed up, such as "Entire Library", for the manifest.
    public var scopeName: String
    /// When the library this backup was planned from was last checked against Flickr.
    public var libraryAsOf: Date?

    public init(
        size: PhotoSize = .original,
        skipExisting: Bool = true,
        writeJSONSidecars: Bool = true,
        writeManifest: Bool = true,
        organizeIntoAlbumFolders: Bool = true,
        maxConcurrent: Int = 4,
        scopeName: String = "",
        libraryAsOf: Date? = nil
    ) {
        self.size = size
        self.skipExisting = skipExisting
        self.writeJSONSidecars = writeJSONSidecars
        self.writeManifest = writeManifest
        self.organizeIntoAlbumFolders = organizeIntoAlbumFolders
        self.maxConcurrent = maxConcurrent
        self.scopeName = scopeName
        self.libraryAsOf = libraryAsOf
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
    /// How many originals had to be saved as a smaller copy, because that is all Flickr offers.
    /// They are also counted as downloaded or skipped.
    public var savedReduced: Int
    /// Why the export ended early, unless it was stopped by the person running it.
    public var stopReason: TransferProblem?
    /// Set when the photos were saved but the manifest or the backup's own record was not.
    public var recordError: String?

    public var succeededCount: Int { downloaded + skipped }

    /// How many photos were dealt with, successfully or not. Less than `total` if the export was stopped.
    public var attemptedCount: Int { succeededCount + failures.count }

    public init(
        total: Int,
        downloaded: Int,
        skipped: Int,
        failures: [BackupFailure],
        bytesDownloaded: Int64,
        manifestURL: URL?,
        savedReduced: Int = 0,
        stopReason: TransferProblem? = nil,
        recordError: String? = nil
    ) {
        self.total = total
        self.downloaded = downloaded
        self.skipped = skipped
        self.failures = failures
        self.bytesDownloaded = bytesDownloaded
        self.manifestURL = manifestURL
        self.savedReduced = savedReduced
        self.stopReason = stopReason
        self.recordError = recordError
    }

    /// The two runs as one, where this one retried only what failed in `earlier`.
    public func continuing(_ earlier: BackupSummary) -> BackupSummary {
        var whole = self
        whole.total = earlier.total
        whole.downloaded += earlier.downloaded
        whole.skipped += earlier.skipped
        whole.savedReduced += earlier.savedReduced
        whole.bytesDownloaded += earlier.bytesDownloaded
        return whole
    }
}

/// One planned export entry (a photo plus the destination folder(s) it belongs in).
public struct BackupPlanItem: Sendable {
    public var photo: Photo
    public var folders: [String] // Relative subfolder names; empty string = root destination
    public var albumNames: [String]
    /// False when the photo may be in more albums than `albumNames` says.
    public var hasAllAlbums: Bool

    public init(photo: Photo, folders: [String], albumNames: [String], hasAllAlbums: Bool = true) {
        self.photo = photo
        self.folders = folders
        self.albumNames = albumNames
        self.hasAllAlbums = hasAllAlbums
    }
}

/// Incremental, sidecar-aware Flickr library and album backup exporter.
///
/// - Uses deterministic `<cleanTitle>_<photoID>.<ext>` filenames so re-running against
///   the same folder skips files already on disk. A file does not count if it is cut off, if it is
///   smaller than what is asked for now, or if the photo has been replaced on Flickr since; see
///   `BackupRecord`. A photo already saved at a larger size than asked for is left alone.
/// - On macOS APFS, photos belonging to multiple albums are downloaded once and cloned
///   (copy-on-write) into any additional album folders so every album directory is complete.
///   A photo that is anywhere in the backup, such as in a renamed album's old folder, is copied from there.
/// - Every file is put in place in one step, so a full disk or unplugged drive never leaves half a
///   photo or costs an older copy. Nothing else is ever deleted.
/// - Optionally writes `.json` metadata sidecars (title, description, tags, albums, EXIF,
///   and AI Vision analysis) alongside every photo plus a root `backup-manifest.json`.
public actor BackupExporter {
    private let client: FlickrClient
    private let reconnectPatience: Duration

    /// How many downloads in a row must fail to connect before the connection itself is suspected.
    private static let maxConnectionFailures = 5
    private static let recordSaveInterval: Duration = .seconds(30)

    /// - Parameter reconnectPatience: how long to wait for a lost connection before giving up.
    public init(client: FlickrClient, reconnectPatience: Duration = .seconds(60)) {
        self.client = client
        self.reconnectPatience = reconnectPatience
    }

    private static let unfiledFolder = "Not in an Album"

    /// Builds a structured backup plan for a full library, single album, or flat selection.
    /// - Parameters:
    ///   - albums: every album, even for a backup of one, since folder names depend on the others' titles.
    ///   - onlyAlbumID: puts photos into this album's folder alone.
    ///   - membershipsAreComplete: false if `albumMemberships` doesn't cover every album.
    public static func buildPlan(
        photos: [Photo],
        albums: [Album] = [],
        albumMemberships: [String: [String]] = [:],
        organizeIntoAlbumFolders: Bool,
        onlyAlbumID: String? = nil,
        membershipsAreComplete: Bool = true
    ) -> [BackupPlanItem] {

        // Map photoID -> ordered list of albums it belongs to
        var photoAlbums: [String: [Album]] = [:]
        for album in albums {
            for photoID in albumMemberships[album.id] ?? [] {
                photoAlbums[photoID, default: []].append(album)
            }
        }

        // Disambiguate duplicate album titles cleanly (`Trip_<albumID>`). Mac volumes usually ignore
        // case, so "Trip" and "trip" would otherwise share a folder.
        var titleCounts: [String: Int] = [unfiledFolder.lowercased(): 1]
        for album in albums {
            let safeAlbumID = SecureFileIO.sanitizedIdentifier(album.id, fallback: "album")
            let clean = sanitizedFolderName(album.title, fallback: safeAlbumID)
            titleCounts[clean.lowercased(), default: 0] += 1
        }
        func folderName(for album: Album) -> String {
            let safeAlbumID = SecureFileIO.sanitizedIdentifier(album.id, fallback: "album")
            let clean = sanitizedFolderName(album.title, fallback: safeAlbumID)
            if (titleCounts[clean.lowercased()] ?? 0) > 1 {
                return "\(clean)_\(safeAlbumID)"
            }
            return clean
        }

        return photos.map { photo in
            let memberAlbums = photoAlbums[photo.id] ?? []
            var folders = [""]
            if organizeIntoAlbumFolders, !albums.isEmpty {
                folders = memberAlbums.filter { onlyAlbumID == nil || $0.id == onlyAlbumID }.map(folderName(for:))
                if folders.isEmpty { folders = [unfiledFolder] }
            }
            return BackupPlanItem(
                photo: photo,
                folders: folders,
                albumNames: memberAlbums.map(\.title),
                hasAllAlbums: membershipsAreComplete
            )
        }
    }

    /// - Parameter earlier: the run whose failures this one retries, so that the manifest covers both.
    public func export(
        plan: [BackupPlanItem],
        into rootDirectory: URL,
        options: BackupOptions,
        exifByPhotoID: [String: [ExifEntry]] = [:],
        visionByPhotoID: [String: VisionResult] = [:],
        continuing earlier: BackupSummary? = nil,
        onProgress: @Sendable @escaping (BackupProgress) -> Void
    ) async -> BackupSummary {
        // The chosen folder may be a link, such as a Downloads folder that lives on another drive.
        let rootDirectory = FileManager.default.fileExists(atPath: rootDirectory.path)
            ? rootDirectory.resolvingSymlinksInPath() : rootDirectory
        // Pre-create unique directories and build a single-pass O(N) directory index once.
        let prepared = Self.prepareDirectories(plan: plan, rootDirectory: rootDirectory)
        var summary = BackupSummary(
            total: plan.count, downloaded: 0, skipped: 0, failures: [], bytesDownloaded: 0, manifestURL: nil
        )
        guard Self.isWritableFolder(rootDirectory) else {
            summary.stopReason = .backupFolderUnavailable
            return summary
        }

        var record = BackupRecord.read(from: rootDirectory)
        var isRecordSaved = true
        var lastRecordSave = ContinuousClock.now
        let run = Run(
            client: client,
            rootDirectory: rootDirectory,
            dirByFolder: prepared,
            copiesByID: options.skipExisting
                ? Self.indexExistingFiles(plan: plan, dirByFolder: prepared, rootDirectory: rootDirectory, recorded: record.photos)
                : [:],
            recorded: record.photos,
            options: options
        )
        let stopReason = Mutex<TransferProblem?>(nil)
        // Failures to connect, held back until it is clear whether they are about the photo or the connection.
        var unreachable: [BackupFailure] = []
        var failuresInARow = 0

        _ = await runConcurrent(plan, maxConcurrent: options.maxConcurrent) { item in
            guard stopReason.withLock({ $0 }) == nil else { return ItemResult(photo: item.photo, outcome: .canceled) }
            return await Self.exportOne(
                item, in: run, exif: exifByPhotoID[item.photo.id], vision: visionByPhotoID[item.photo.id]
            )
        } onResult: { result, _, _ in
            if let entry = result.entry, record.photos[result.photo.id] != entry {
                record.photos[result.photo.id] = entry
                isRecordSaved = false
            }
            var name = result.photo.title.isEmpty ? result.photo.id : result.photo.title
            switch result.outcome {
            case let .downloaded(bytes, file):
                failuresInARow = 0
                summary.downloaded += 1
                summary.bytesDownloaded += bytes
                name = file
            case let .skipped(file):
                summary.skipped += 1
                name = file
            case let .failed(message, problem):
                let failure = BackupFailure(photo: result.photo, error: message)
                switch problem {
                case nil:
                    failuresInARow = 0
                    summary.failures.append(failure)
                case .unreachable:
                    unreachable.append(failure)
                    failuresInARow += 1
                    guard failuresInARow >= Self.maxConnectionFailures, stopReason.withLock({ $0 }) == nil else { break }
                    onProgress(Self.progress(summary, unreachable: unreachable.count, "Waiting for the connection to come back\u{2026}"))
                    if await client.isReachable(within: reconnectPatience) {
                        summary.failures += unreachable
                        unreachable = []
                        failuresInARow = 0
                    } else if !Task.isCancelled {
                        stopReason.withLock { $0 = .unreachable }
                    }
                case let problem?:
                    stopReason.withLock { $0 = $0 ?? problem }
                }
            case .canceled:
                return
            }
            if options.size == .original, result.isReduced { summary.savedReduced += 1 }
            onProgress(Self.progress(summary, unreachable: unreachable.count, name))

            // Saved now and then, so that quitting or a crash loses little of it.
            if !isRecordSaved, ContinuousClock.now - lastRecordSave > Self.recordSaveInterval {
                isRecordSaved = (try? record.write(to: rootDirectory)) != nil
                lastRecordSave = .now
            }
        }

        summary.stopReason = stopReason.withLock { $0 }
        // Once the connection is known to be down, those photos were simply not reached.
        if summary.stopReason == nil { summary.failures += unreachable }

        if !isRecordSaved, summary.stopReason != .backupFolderUnavailable {
            do {
                try record.write(to: rootDirectory)
            } catch {
                summary.recordError = "The backup\u{2019}s record of saved photos couldn\u{2019}t be written: \(error.localizedDescription)"
            }
        }
        if options.writeManifest, !Task.isCancelled, summary.stopReason == nil {
            do {
                summary.manifestURL = try Self.writeManifest(
                    earlier.map(summary.continuing) ?? summary, options: options, rootDirectory: rootDirectory
                )
            } catch {
                summary.recordError = "\(Self.manifestName) couldn\u{2019}t be written: \(error.localizedDescription)"
            }
        }
        return summary
    }

    private nonisolated static func progress(
        _ summary: BackupSummary,
        unreachable: Int,
        _ currentFile: String
    ) -> BackupProgress {
        BackupProgress(
            completed: summary.attemptedCount + unreachable, total: summary.total,
            downloaded: summary.downloaded, skipped: summary.skipped, failed: summary.failures.count + unreachable,
            bytesDownloaded: summary.bytesDownloaded, currentFile: currentFile
        )
    }

    /// What every photo in one export shares.
    private struct Run: Sendable {
        let client: FlickrClient
        let rootDirectory: URL
        let dirByFolder: [String: URL]
        let copiesByID: [String: [SavedCopy]]
        let recorded: [String: BackupRecord.Entry]
        let options: BackupOptions
    }

    /// A file already in the backup.
    private struct SavedCopy: Sendable {
        let folder: String
        let url: URL
        let bytes: Int64
        let isVideo: Bool
    }

    private struct ItemResult: Sendable {
        enum Outcome {
            case downloaded(bytes: Int64, name: String)
            case skipped(name: String)
            case failed(String, TransferProblem?)
            case canceled
        }

        let photo: Photo
        var outcome: Outcome
        /// What to remember about the photo. Set even after a failure, if the photo itself was saved.
        var entry: BackupRecord.Entry?

        var isReduced: Bool {
            switch outcome {
            case .downloaded, .skipped: entry?.size == .original && entry?.reducedCopy != nil
            case .failed, .canceled: false
            }
        }
    }

    private nonisolated static func isWritableFolder(_ folder: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
            && FileManager.default.isWritableFile(atPath: folder.path)
    }

    private nonisolated static func prepareDirectories(plan: [BackupPlanItem], rootDirectory: URL) -> [String: URL] {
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

        for dir in dirByFolder.values {
            removeAbandonedPartialFiles(in: dir)
        }
        return dirByFolder
    }

    /// Removes staging files left behind when the app quit or the drive was unplugged mid-export.
    /// Only names this exporter creates, and only after a day, so a running export is never touched.
    nonisolated static func removeAbandonedPartialFiles(in directory: URL, olderThan age: TimeInterval = 24 * 60 * 60) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for name in names where name.hasPrefix(partialPrefix) && name.hasSuffix(partialSuffix) {
            let id = name.dropFirst(partialPrefix.count).dropLast(partialSuffix.count)
            guard UUID(uuidString: String(id)) != nil else { continue }
            let file = directory.appendingPathComponent(name)
            guard SecureFileIO.isRegularNonSymlinkFile(file),
                  let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified < cutoff else { continue }
            try? fm.removeItem(at: file)
        }
    }

    private static let partialPrefix = ".flickrino-"
    private static let partialSuffix = ".partial"

    /// Finds the plan's photos anywhere in the backup: its top folder and every folder directly inside,
    /// including those of albums that have since been renamed.
    private nonisolated static func indexExistingFiles(
        plan: [BackupPlanItem],
        dirByFolder: [String: URL],
        rootDirectory: URL,
        recorded: [String: BackupRecord.Entry]
    ) -> [String: [SavedCopy]] {
        var wanted = Set<String>(minimumCapacity: plan.count)
        for item in plan {
            wanted.insert(item.photo.id)
            wanted.insert(SecureFileIO.sanitizedIdentifier(item.photo.id, fallback: "photo"))
        }

        var folders = dirByFolder
        // Compared without case, because "Trip" and "trip" are usually the same folder.
        var seen = Set(folders.keys.map { $0.lowercased() })
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: rootDirectory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isPackage != true, values.isSymbolicLink != true,
                  seen.insert(entry.lastPathComponent.lowercased()).inserted else { continue }
            folders[entry.lastPathComponent] = entry
        }
        if seen.insert("").inserted, !isSymlink(rootDirectory) { folders[""] = rootDirectory }

        var copiesByID: [String: [SavedCopy]] = [:]
        copiesByID.reserveCapacity(plan.count)
        for (folder, dir) in folders.sorted(by: { $0.key < $1.key }) {
            for (id, copy) in indexExistingFiles(in: dir, folder: folder, wanted: wanted, recorded: recorded) {
                copiesByID[id, default: []].append(copy)
            }
        }
        return copiesByID
    }

    /// The best file for each wanted photo directly inside `directory`.
    private nonisolated static func indexExistingFiles(
        in directory: URL,
        folder: String,
        wanted: Set<String>,
        recorded: [String: BackupRecord.Entry]
    ) -> [String: SavedCopy] {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [:] }

        var index: [String: SavedCopy] = [:]
        for file in files where isMediaFile(file) {
            guard let vals = try? file.resourceValues(forKeys: Set(keys)),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize, size > 0
            else { continue }

            let copy = SavedCopy(folder: folder, url: file, bytes: Int64(size), isVideo: DownloadSource.isVideoFile(file))
            // A video can sit beside the poster frame an earlier version saved, and an original beside
            // a smaller copy with another name. The file last saved wins, then the video, then the larger file.
            func record(_ key: String) {
                guard wanted.contains(key) else { return }
                if let known = index[key] {
                    let savedBytes = recorded[key]?.bytes
                    func rank(_ copy: SavedCopy) -> (Int, Int, Int64) {
                        (copy.bytes == savedBytes ? 1 : 0, copy.isVideo ? 1 : 0, copy.bytes)
                    }
                    guard rank(copy) > rank(known) else { return }
                }
                index[key] = copy
            }
            let stem = file.deletingPathExtension().lastPathComponent
            record(stem)
            var searchStart = stem.startIndex
            while let underscore = stem[searchStart...].firstIndex(of: "_") {
                let next = stem.index(after: underscore)
                if next < stem.endIndex {
                    record(String(stem[next...]))
                }
                searchStart = next
            }
        }
        return index
    }

    /// Keeps files that other apps leave beside a photo, such as `Lake_777.xmp`, from passing for it.
    private nonisolated static func isMediaFile(_ file: URL) -> Bool {
        DownloadSource.isVideoFile(file) || UploadScanner.isSupportedMediaFile(file)
    }

    /// The largest file that could still be one of Flickr's resized copies (2048 px at most).
    private static let maxResizedCopyBytes = 4 * 1024 * 1024

    /// True when originals were asked for but `file` is clearly a resized copy from an earlier export.
    ///
    /// Only answers true if Flickr has given us the original's address. Otherwise the best available
    /// download may be a resized copy too, and every run would fetch it again.
    nonisolated static func isResizedCopy(_ file: URL, of photo: Photo, requested size: PhotoSize) -> Bool {
        guard size == .original, !DownloadSource.expectsVideo(photo, size: size),
              let width = photo.originalWidth, let height = photo.originalHeight, width > 0, height > 0,
              photo.url(size: .original) != nil,
              let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, bytes < maxResizedCopyBytes,
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let savedWidth = props[kCGImagePropertyPixelWidth] as? Int,
              let savedHeight = props[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        // Long edges, because a rotated original swaps width and height.
        return Double(max(savedWidth, savedHeight)) < 0.9 * Double(max(width, height))
    }

    /// Whether a picture has exactly the dimensions of one of Flickr's resized copies of `photo`.
    private nonisolated static func hasFlickrDimensions(_ file: URL, of photo: Photo) -> Bool {
        guard let width = photo.originalWidth, let height = photo.originalHeight, width > 0, height > 0,
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let savedWidth = props[kCGImagePropertyPixelWidth] as? Int,
              let savedHeight = props[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        let long = max(savedWidth, savedHeight), short = min(savedWidth, savedHeight)
        if long == short, [75, 150].contains(long) { return true }
        guard [100, 240, 320, 400, 500, 640, 800, 1024, 1600, 2048].contains(long) else { return false }
        let expected = Double(long) * Double(min(width, height)) / Double(max(width, height))
        return abs(Double(short) - expected) <= 1.5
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
        _ item: BackupPlanItem,
        in run: Run,
        exif: [ExifEntry]?,
        vision: VisionResult?
    ) async -> ItemResult {
        let photo = item.photo
        let root = run.rootDirectory
        var result = ItemResult(photo: photo, outcome: .canceled)
        var isSaving = false
        do {
            try Task.checkCancellation()
            let folders = try item.folders.map { folder -> (name: String, dir: URL) in
                guard let dir = run.dirByFolder[folder] else {
                    throw FlickrError.malformedResponse("destination folder escapes backup root directory")
                }
                return (folder, dir)
            }
            guard !folders.isEmpty else { throw DownloadError("No destination directory") }

            let safeID = SecureFileIO.sanitizedIdentifier(photo.id, fallback: "photo")
            let copies = run.copiesByID[photo.id] ?? run.copiesByID[safeID] ?? []
            let recorded = run.recorded[photo.id]
            let expectedBytes = recorded?.bytes ?? copies.map(\.bytes).max() ?? 0
            let good = copies.filter {
                isUsable($0, for: photo, recorded: recorded, requested: run.options.size, expectedBytes: expectedBytes)
            }
            let isOutdated = recorded?.isOutdated(for: photo) == true
            var source: DownloadSource?

            let planned = Set(item.folders)
            let best = good.first { $0.bytes == recorded?.bytes }
                ?? good.filter { planned.contains($0.folder) }.max { $0.bytes < $1.bytes }
                ?? good.max { $0.bytes < $1.bytes }
            if let best, !isOutdated, (recorded?.size ?? .original).rank >= run.options.size.rank {
                if run.options.size == .original, let reducedCopy = recorded?.reducedCopy {
                    // One small request tells whether Flickr has something better by now.
                    let offered = try? await DownloadSource.resolve(client: run.client, photo: photo, size: .original)
                    if let offered, offered.url.path != reducedCopy { source = offered }
                }
                if source == nil {
                    isSaving = true
                    result.entry = recorded ?? BackupRecord.Entry(photo: photo, bytes: best.bytes, size: nil)
                    result.entry?.noteAddress(of: photo)
                    let files = try folders.map { folder -> URL in
                        if let copy = good.first(where: { $0.folder == folder.name }) { return copy.url }
                        let copy = folder.dir.appendingPathComponent(best.url.lastPathComponent)
                        try setAsideIfEdited(copy, of: photo, recorded: recorded, replacementBytes: best.bytes, in: run)
                        try copyFile(best.url, to: copy, bytes: best.bytes, inside: root)
                        return copy
                    }
                    if run.options.writeJSONSidecars {
                        try writeSidecars(for: files, copies: copies, item: item, exif: exif, vision: vision, inside: root)
                    }
                    result.outcome = .skipped(name: best.url.lastPathComponent)
                    return result
                }
            }

            // A photo that is backed up as an original stays one, whatever size is asked for this time.
            let size = [run.options.size, copies.isEmpty ? nil : recorded?.size].compactMap { $0 }.max { $0.rank < $1.rank }!
            let download: DownloadSource
            if let source { download = source } else {
                download = try await DownloadSource.resolve(client: run.client, photo: photo, size: size)
            }
            let (temp, response) = try await download.fetch(session: run.client.downloadSession)
            defer { try? FileManager.default.removeItem(at: temp) }

            isSaving = true
            let filename = canonicalFilename(for: photo, extension: download.fileExtension(for: response))
            // An old version left in any folder would pass for the current photo from now on.
            let oldVersions = copies.filter { $0.bytes == recorded?.bytes }
            func destination(in folder: String, _ dir: URL) -> URL {
                let old = oldVersions.first { $0.folder == folder }?.url
                let canKeepName = old?.pathExtension.lowercased() == (filename as NSString).pathExtension
                return canKeepName ? old! : dir.appendingPathComponent(filename)
            }
            let files = folders.map { destination(in: $0.name, $0.dir) }
                + oldVersions.filter { !planned.contains($0.folder) }
                    .map { destination(in: $0.folder, $0.url.deletingLastPathComponent()) }

            let bytes = Int64(try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            for file in files {
                try setAsideIfEdited(file, of: photo, recorded: recorded, replacementBytes: bytes, in: run)
            }
            try place(at: files[0], bytes: bytes, inside: root) { try FileManager.default.moveItem(at: temp, to: $0) }
            let entry = BackupRecord.Entry(
                photo: photo, bytes: bytes, size: size, reducedCopy: download.isReduced ? download.url.path : nil
            )
            // If there may be older copies, it counts only once all of them are replaced. Otherwise the
            // next run would take one that is left for a file its owner edited, and keep it.
            if copies.isEmpty, run.options.skipExisting { result.entry = entry }
            // Copy-on-write clone into any additional album directories this photo belongs to.
            for file in files.dropFirst() {
                try copyFile(files[0], to: file, bytes: bytes, inside: root)
            }
            result.entry = entry
            if run.options.writeJSONSidecars {
                try writeSidecars(for: files, copies: copies, item: item, exif: exif, vision: vision, inside: root)
            }
            result.outcome = .downloaded(bytes: bytes, name: files[0].lastPathComponent)
        } catch where error is CancellationError || Task.isCancelled {
            result.outcome = .canceled
        } catch {
            let cause = (error as? SaveError)?.cause ?? error
            let problem: TransferProblem? = if !isWritableFolder(root) || TransferProblem.isVolumeGone(cause) {
                .backupFolderUnavailable
            } else if isSaving, TransferProblem.isOutOfSpace(cause) {
                .backupDiskFull
            } else {
                TransferProblem(cause)
            }
            result.outcome = .failed(error.localizedDescription, problem)
        }
        return result
    }

    /// Whether a file already in the backup can stand for `photo`, going by the file alone.
    private nonisolated static func isUsable(
        _ copy: SavedCopy,
        for photo: Photo,
        recorded: BackupRecord.Entry?,
        requested: PhotoSize,
        expectedBytes: Int64
    ) -> Bool {
        // Earlier versions saved a video's poster frame; that must not count as backed up.
        guard !isSymlink(copy.url), copy.isVideo || !DownloadSource.expectsVideo(photo, size: requested) else { return false }
        if let recorded, recorded.size != nil, copy.bytes == recorded.bytes { return true }
        if isResizedCopy(copy.url, of: photo, requested: requested) { return false }
        // Shorter than it should be means cut off, or edited by its owner. An edited file is still
        // whole, and not ours to replace.
        return copy.bytes >= expectedBytes || MediaFile.condition(of: copy.url) == .whole
    }

    /// A photo that arrived but could not be fully stored.
    private struct SaveError: LocalizedError {
        let message: String
        let cause: any Error

        var errorDescription: String? { "\(message): \(cause.localizedDescription)" }
    }

    /// Renames a file that its owner edited in the backup folder, before a newer or larger version from
    /// Flickr takes its place. The new name still ends in the photo's ID.
    ///
    /// A file from 1.0.0, which kept no record, may have been edited before it was first seen. It is kept as "(earlier)",
    /// unless it's plainly one of Flickr's own copies or the user asked to download everything again.
    private nonisolated static func setAsideIfEdited(
        _ file: URL,
        of photo: Photo,
        recorded: BackupRecord.Entry?,
        replacementBytes: Int64,
        in run: Run
    ) throws {
        guard SecureFileIO.isRegularNonSymlinkFile(file),
              let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64,
              size != replacementBytes,
              [.whole, .unverifiable].contains(MediaFile.condition(of: file)) else { return }
        let word: String
        if let recorded, size != recorded.bytes {
            word = "edited"
        } else if recorded?.size != nil {
            return
        } else {
            guard run.options.skipExisting, !hasFlickrDimensions(file, of: photo) else { return }
            word = "earlier"
        }
        let id = SecureFileIO.sanitizedIdentifier(photo.id, fallback: "photo")
        let stem = file.deletingPathExtension().lastPathComponent
        let title = stem == id ? "" : stem.hasSuffix("_\(id)") ? String(stem.dropLast(id.count + 1)) : stem
        let folder = file.deletingLastPathComponent()
        var count = 1
        var kept: URL
        repeat {
            let label = count == 1 ? "(\(word))" : "(\(word) \(count))"
            kept = folder.appendingPathComponent("\(title.isEmpty ? "" : title + " ")\(label)_\(id).\(file.pathExtension)")
            count += 1
        } while FileManager.default.fileExists(atPath: kept.path)
        try validateDestination(kept, inside: run.rootDirectory)
        do {
            try FileManager.default.moveItem(at: file, to: kept)
        } catch {
            throw SaveError(message: "Couldn\u{2019}t keep your edited copy", cause: error)
        }
    }

    private nonisolated static func copyFile(_ file: URL, to destination: URL, bytes: Int64, inside root: URL) throws {
        do {
            try place(at: destination, bytes: bytes, inside: root) { try FileManager.default.copyItem(at: file, to: $0) }
        } catch {
            let folder = destination.deletingLastPathComponent().lastPathComponent
            throw SaveError(message: "Couldn\u{2019}t copy it into \u{201C}\(folder)\u{201D}", cause: error)
        }
    }

    /// Stages a file on the destination volume, then renames it over the old one in one step, so a full
    /// disk or an unplugged drive can't leave half a file or cost the backup its older copy.
    private nonisolated static func place(
        at destination: URL,
        bytes: Int64,
        inside root: URL,
        by stage: (URL) throws -> Void
    ) throws {
        try validateDestination(destination, inside: root)
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent("\(partialPrefix)\(UUID().uuidString)\(partialSuffix)")
        do {
            try stage(staged)
            let written = try FileManager.default.attributesOfItem(atPath: staged.path)[.size] as? Int64
            guard written == bytes else { throw DownloadError("The file was not written completely") }
            guard rename(staged.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    /// Writes the same details beside each of a photo's files, leaving those that are already right alone.
    private nonisolated static func writeSidecars(
        for files: [URL],
        copies: [SavedCopy],
        item: BackupPlanItem,
        exif: [ExifEntry]?,
        vision: VisionResult?,
        inside root: URL
    ) throws {
        do {
            // EXIF and AI results may be known only to an earlier backup, made before the library was
            // indexed again or on another Mac. The file on disk can be the last place they exist.
            var earlier: [Sidecar.Earlier] = []
            if exif?.isEmpty != false || vision?.analysis == nil || !item.hasAllAlbums {
                var seen = Set<URL>()
                earlier = (files + copies.map(\.url)).filter { seen.insert($0).inserted }.compactMap { file in
                    let sidecar = file.appendingPathExtension("json")
                    guard SecureFileIO.isRegularNonSymlinkFile(sidecar), let data = try? Data(contentsOf: sidecar) else { return nil }
                    return try? JSONDecoder().decode(Sidecar.Earlier.self, from: data)
                }
            }
            var albums = item.albumNames
            if !item.hasAllAlbums {
                for name in earlier.flatMap({ $0.albums ?? [] }) where !albums.contains(name) { albums.append(name) }
            }
            var sidecar = Sidecar(photo: item.photo, albums: albums, exif: exif, vision: vision)
            sidecar.exif = sidecar.exif ?? earlier.lazy.compactMap(\.exif).first
            sidecar.aiVision = sidecar.aiVision ?? earlier.lazy.compactMap(\.aiVision).first
            let data = try makeJSONEncoder().encode(sidecar)

            for file in files {
                let destination = file.appendingPathExtension("json")
                try validateDestination(destination, inside: root)
                if (try? Data(contentsOf: destination)) == data { continue }
                try data.write(to: destination, options: .atomic)
            }
        } catch {
            throw SaveError(message: "Saved the file, but not its JSON details", cause: error)
        }
    }

    // MARK: - Deterministic Naming, Sidecars & Manifest

    private nonisolated static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    /// Mac file systems allow 255 UTF-16 units in a name. These leave room for what gets appended:
    /// an ID, a counter, an extension and `.json`.
    private static let maxFolderNameLength = 190
    private static let maxTitleLength = 160

    public static func sanitizedFolderName(_ raw: String, fallback: String) -> String {
        let cleaned = sanitizedComponent(raw, maxLength: maxFolderNameLength)
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// A photo title made safe for use at the start of a file name. Empty if nothing usable is left.
    static func sanitizedTitle(_ raw: String) -> String {
        sanitizedComponent(raw, maxLength: maxTitleLength)
    }

    /// Works on Unicode scalars, since a combining mark after "/" makes a different character.
    private static func sanitizedComponent(_ raw: String, maxLength: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "/", ":", "\\": scalars.append("-")
            case "\0": continue
            default: scalars.append(scalar)
            }
        }
        let cleaned = String(scalars)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))

        // Emoji can take a dozen or more units each, so counting characters alone is not enough.
        var result = ""
        var length = 0
        for character in cleaned.prefix(80) {
            length += character.utf16.count
            guard length <= maxLength else { break }
            result.append(character)
        }
        return result
    }

    public static func canonicalFilename(for photo: Photo, extension ext: String) -> String {
        let cleanExt = SecureFileIO.sanitizedExtension(ext, fallback: "jpg")
        let safeID = SecureFileIO.sanitizedIdentifier(photo.id, fallback: "photo")
        let cleanTitle = sanitizedTitle(photo.title)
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
        try makeJSONEncoder().encode(Sidecar(photo: photo, albums: albums, exif: exif, vision: vision))
    }

    private struct Sidecar: Encodable {
        struct VisionSummary: Codable {
            let model: String
            let summary: String
            let suggestedTitle: String
            let suggestedTags: [String]
            let subjects: [String]
            let quality: String
            let notes: String
        }

        /// The parts of an existing sidecar that a new one may have to carry over.
        struct Earlier: Decodable {
            let albums: [String]?
            let exif: [String: String]?
            let aiVision: VisionSummary?
        }

        let id: String
        let ownerID: String
        let title: String
        let description: String
        let tags: [String]
        let albums: [String]
        let visibility: String
        let media: String
        /// The camera's clock, written the way Flickr does: `2024-05-01 10:20:30`.
        /// Version 1.0.0 wrote it in the Mac's language and without seconds.
        let dateTaken: String?
        /// `month`, `year`, or `approximate` if the rest of `dateTaken` is only filled in.
        let dateTakenPrecision: String?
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
        var exif: [String: String]?
        var aiVision: VisionSummary?

        init(photo: Photo, albums: [String], exif: [ExifEntry]?, vision: VisionResult?) {
            id = photo.id
            ownerID = photo.ownerID
            title = photo.title
            description = photo.description
            tags = photo.tags
            self.albums = albums
            visibility = photo.visibility.label
            media = photo.media
            dateTaken = photo.dateTaken.map(Photo.formatDateTaken)
            dateTakenPrecision = photo.dateTaken == nil ? nil : photo.dateTakenPrecision?.rawValue
            dateUploaded = photo.dateUploaded?.ISO8601Format()
            views = photo.views
            faves = photo.faves
            comments = photo.comments
            license = photo.license
            originalWidth = photo.originalWidth
            originalHeight = photo.originalHeight
            latitude = photo.latitude
            longitude = photo.longitude
            flickrURL = photo.webURL?.absoluteString

            var map: [String: String] = [:]
            for e in exif ?? [] where !e.displayValue.isEmpty {
                let key = e.label.isEmpty ? e.tag : e.label
                if map[key] == nil { map[key] = e.displayValue }
            }
            self.exif = map.isEmpty ? nil : map

            aiVision = vision?.analysis.map { a in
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
        }
    }

    private static let manifestName = "backup-manifest.json"

    /// Describes the latest backup made into a folder, with a line for each different one before it, so
    /// that backing up one album doesn't erase what is known about the library backup beside it.
    private struct Manifest: Codable {
        struct FailedEntry: Codable { let photoID: String; let title: String; let error: String }
        struct Earlier: Codable {
            let scope: String
            let exportedAt: String
            let size: String
            let totalPhotos: Int
            let downloaded: Int
            let skippedExisting: Int
            let savedAtReducedSize: Int?
            let failedCount: Int
        }

        // Missing from manifests written by 1.0.0.
        let scope: String?
        let libraryAsOf: String?
        let savedAtReducedSize: Int?
        let earlierBackups: [Earlier]?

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

        /// This manifest's own backup and the ones it lists, leaving out `scope`, which is being replaced.
        func history(without scope: String) -> [Earlier] {
            let latest = Earlier(
                scope: self.scope ?? "Backup by version 1.0.0", exportedAt: exportedAt, size: size,
                totalPhotos: totalPhotos, downloaded: downloaded, skippedExisting: skippedExisting,
                savedAtReducedSize: savedAtReducedSize, failedCount: failedCount
            )
            return Array(([latest] + (earlierBackups ?? [])).filter { $0.scope != scope }.prefix(100))
        }
    }

    private nonisolated static func writeManifest(
        _ summary: BackupSummary,
        options: BackupOptions,
        rootDirectory: URL
    ) throws -> URL {
        let destination = rootDirectory.appendingPathComponent(manifestName)
        try validateDestination(destination, inside: rootDirectory)
        let previous = (try? Data(contentsOf: destination)).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
        let manifest = Manifest(
            scope: options.scopeName,
            libraryAsOf: options.libraryAsOf?.ISO8601Format(),
            savedAtReducedSize: summary.savedReduced,
            earlierBackups: previous?.history(without: options.scopeName) ?? [],
            exportedAt: Date().ISO8601Format(),
            size: options.size.rawValue,
            totalPhotos: summary.total,
            downloaded: summary.downloaded,
            skippedExisting: summary.skipped,
            failedCount: summary.failures.count,
            bytesDownloaded: summary.bytesDownloaded,
            wroteJSONSidecars: options.writeJSONSidecars,
            organizedIntoAlbums: options.organizeIntoAlbumFolders,
            failures: summary.failures.map { .init(photoID: $0.photo.id, title: $0.photo.title, error: $0.error) }
        )
        try makeJSONEncoder().encode(manifest).write(to: destination, options: .atomic)
        return destination
    }
}
