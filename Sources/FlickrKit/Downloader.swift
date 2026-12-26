import Foundation

public struct DownloadResult: Sendable {
    public var photo: Photo
    public var fileURL: URL?
    public var error: String?

    public var succeeded: Bool { fileURL != nil }
}

/// Where a photo or video's bytes come from, and how to name what arrives.
///
/// Every still URL Flickr returns for a video, `url_o` included, is only its poster frame, so videos
/// must resolve through `getSizes`. Saving the poster as if it were the video would silently lose it.
struct DownloadSource: Sendable, Equatable {
    let url: URL
    /// True when `url` is a video stream rather than a still image.
    let isVideoStream: Bool
    /// True when the original was asked for but Flickr only offers a smaller or converted copy.
    var isReduced = false

    private static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "avi", "mpg", "mpeg", "wmv", "3gp", "webm", "mkv"]

    /// True when an export of `photo` at `size` should be a video file. The two small sizes
    /// are previews, for which the poster frame is what was asked for.
    static func expectsVideo(_ photo: Photo, size: PhotoSize) -> Bool {
        guard photo.media.lowercased() == "video" else { return false }
        switch size {
        case .original, .large, .medium: return true
        case .small, .thumbnail: return false
        }
    }

    static func isVideoFile(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    static func resolve(client: FlickrClient, photo: Photo, size: PhotoSize) async throws -> DownloadSource {
        if expectsVideo(photo, size: size) {
            let entries = try await client.sizeEntries(for: photo.id)
            guard let url = FlickrClient.selectVideoDownloadURL(from: entries, original: size == .original) else {
                throw FlickrError.malformedResponse("no downloadable video stream for \(photo.id)")
            }
            let isOriginal = entries.contains {
                $0.source == url.absoluteString && $0.label.caseInsensitiveCompare("Video Original") == .orderedSame
            }
            return DownloadSource(url: url, isVideoStream: true, isReduced: size == .original && !isOriginal)
        }

        let direct = switch size {
        case .original, .thumbnail: photo.url(size: size)
        case .large, .medium, .small: photo.listedURL(size: size) ?? photo.originalIfNoLarger(than: size)
        }
        if let direct { return DownloadSource(url: direct, isVideoStream: false) }

        // `getSizes` is the reliable path to originals: the constructed URL needs an
        // original secret that `extras` only sometimes provides. It also tells which smaller sizes exist.
        let entries: [PhotoSizeInfo]
        do {
            entries = try await client.sizeEntries(for: photo.id)
        } catch {
            guard !(error is CancellationError), let guess = photo.url(size: size) else { throw error }
            return DownloadSource(url: guess, isVideoStream: false)
        }
        let stills = entries.compactMap { entry -> (label: String, url: URL)? in
            guard entry.media.lowercased() != "video",
                  let url = URL(string: entry.source),
                  URLValidator.isValidFlickrMediaURL(url) else { return nil }
            return (entry.label, url)
        }
        let preferred: [String]
        switch size {
        case .original: preferred = ["Original", "Large 2048", "Large 1600", "Large"]
        case .large: preferred = ["Large", "Original", "Large 1600", "Medium 800", "Medium 640", "Medium"]
        case .medium: preferred = ["Medium 640", "Original", "Medium 800", "Medium", "Small 320"]
        case .small: preferred = ["Small 320", "Small", "Thumbnail"]
        case .thumbnail: preferred = ["Large Square", "Square", "Thumbnail"]
        }
        for label in preferred {
            if let match = stills.first(where: { $0.label == label }) {
                return DownloadSource(url: match.url, isVideoStream: false, isReduced: size == .original && label != "Original")
            }
        }
        guard let largest = stills.last else {
            throw FlickrError.malformedResponse("no valid downloadable size for photo \(photo.id)")
        }
        return DownloadSource(url: largest.url, isVideoStream: false, isReduced: size == .original)
    }

    /// Whether a redirect target may supply the bytes.
    func allows(_ finalURL: URL) -> Bool {
        isVideoStream ? URLValidator.isValidFlickrVideoURL(finalURL) : URLValidator.isValidFlickrMediaURL(finalURL)
    }

    /// Flickr's video URLs (`…/play/orig/<secret>/`) carry no extension, so the type has to come
    /// from the redirect target or the response headers.
    func fileExtension(for response: URLResponse) -> String {
        guard isVideoStream else {
            return SecureFileIO.sanitizedExtension(url.pathExtension, fallback: "jpg")
        }
        let suggested = response.suggestedFilename.map { ($0 as NSString).pathExtension }
        for candidate in [response.url?.pathExtension, suggested, url.pathExtension].compactMap({ $0?.lowercased() })
        where Self.videoExtensions.contains(candidate) {
            return candidate
        }
        return response.mimeType?.lowercased() == "video/quicktime" ? "mov" : "mp4"
    }
}

/// A download that reached the server but did not produce the photo or video.
struct DownloadError: LocalizedError, Equatable {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

extension DownloadSource {
    private static let maxAttempts = 3

    /// Downloads to a temporary file, which the caller must move or delete.
    ///
    /// Busy-server answers and dropped connections are retried. Everything else that is not the media
    /// itself is an error, since a saved error page would count as backed up from then on.
    func fetch(session: URLSession) async throws -> (file: URL, response: URLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let canRetry = attempt + 1 < Self.maxAttempts
            let retryDelay: Duration
            do {
                let (temp, response) = try await session.download(from: url)
                let http = response as? HTTPURLResponse
                if canRetry, let http, http.statusCode == 429 || (500...504).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: temp)
                    retryDelay = RetryPolicy.delay(for: http, attempt: attempt)
                } else {
                    do {
                        try validate(response)
                        try checkContents(of: temp, response: response)
                    } catch {
                        try? FileManager.default.removeItem(at: temp)
                        throw error
                    }
                    return (temp, response)
                }
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError where canRetry && Self.isTransient(error) {
                retryDelay = RetryPolicy.backoffDelay(attempt: attempt)
            }
            try await Task.sleep(for: retryDelay)
            attempt += 1
        }
    }

    private func validate(_ response: URLResponse) throws {
        if let finalURL = response.url, !allows(finalURL) {
            throw DownloadError("Blocked redirect to untrusted host")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError("HTTP \(http.statusCode)")
        }
        if let finalURL = response.url, Downloader.isUnavailablePlaceholder(finalURL) {
            throw DownloadError("Flickr says this photo is unavailable")
        }
        let type = response.mimeType?.lowercased() ?? ""
        if ["text/html", "text/xml", "application/xml", "application/xhtml+xml", "application/json"].contains(type) {
            throw DownloadError("Flickr sent a web page instead of the \(isVideoStream ? "video" : "photo")")
        }
    }

    /// The system reports a download that ends early only when the server said how long it would be.
    private func checkContents(of file: URL, response: URLResponse) throws {
        let kind = isVideoStream ? "video" : "photo"
        let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard size > 0 else { throw DownloadError("Flickr sent an empty file") }
        if response.expectedContentLength > 0 {
            guard size >= response.expectedContentLength else { throw DownloadError("The \(kind) arrived incomplete") }
            return
        }
        switch MediaFile.condition(of: file) {
        case .whole, .unverifiable: return
        case .truncated: throw DownloadError("The \(kind) arrived incomplete")
        case .unrecognized: throw DownloadError("Flickr sent something other than the \(kind)")
        }
    }

    private static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed: return true
        default: return false
        }
    }
}

public actor Downloader {
    private let client: FlickrClient

    public init(client: FlickrClient) {
        self.client = client
    }

    /// Flickr can answer for a missing photo by redirecting to a stock "unavailable" picture.
    public static func isUnavailablePlaceholder(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().hasPrefix("photo_unavailable")
    }

    /// Downloads a batch, reporting after each file. Runs a handful at a time —
    /// Flickr tolerates parallel fetches but there's no reason to hammer it.
    public func download(
        photos: [Photo],
        size: PhotoSize,
        into directory: URL,
        maxConcurrent: Int = 4,
        progress: @Sendable @escaping (DownloadResult, Int, Int) -> Void
    ) async -> [DownloadResult] {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        return await runConcurrent(photos, maxConcurrent: maxConcurrent) { [self] photo in
            await self.downloadOne(photo, size: size, into: directory)
        } onResult: { result, completed, total in
            progress(result, completed, total)
        }
    }

    private func downloadOne(_ photo: Photo, size: PhotoSize, into directory: URL) async -> DownloadResult {
        do {
            try Task.checkCancellation()
            let source = try await DownloadSource.resolve(client: client, photo: photo, size: size)

            let (temp, response) = try await source.fetch(session: client.downloadSession)
            do {
                let destination = try uniqueDestination(
                    for: photo,
                    extension: source.fileExtension(for: response),
                    in: directory
                )
                guard !Self.isSymlink(destination), SecureFileIO.isContained(destination, inside: directory) else {
                    try? FileManager.default.removeItem(at: temp)
                    return DownloadResult(photo: photo, fileURL: nil, error: "Unsafe destination path")
                }
                try FileManager.default.moveItem(at: temp, to: destination)
                return DownloadResult(photo: photo, fileURL: destination, error: nil)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
        } catch is CancellationError {
            return DownloadResult(photo: photo, fileURL: nil, error: "Canceled")
        } catch {
            return DownloadResult(photo: photo, fileURL: nil, error: error.localizedDescription)
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType
        else { return false }
        return type == .typeSymbolicLink
    }

    /// Names files by title where possible, falling back to the sanitized photo ID, and never
    /// clobbers an existing file or follows a symlink outside `directory`.
    private func uniqueDestination(for photo: Photo, extension ext: String, in directory: URL) throws -> URL {
        let safeID = SecureFileIO.sanitizedIdentifier(photo.id, fallback: "photo")
        let title = BackupExporter.sanitizedTitle(photo.title)
        let base = title.isEmpty ? safeID : "\(title)_\(safeID)"

        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(base).\(ext)")
        var counter = 2
        while fm.fileExists(atPath: candidate.path) || Self.isSymlink(candidate) {
            candidate = directory.appendingPathComponent("\(base)-\(counter).\(ext)")
            counter += 1
        }
        guard SecureFileIO.isContained(candidate, inside: directory) else {
            throw FlickrError.malformedResponse("destination path escapes download directory")
        }
        return candidate
    }
}
