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
            return DownloadSource(url: url, isVideoStream: true)
        }

        if let direct = photo.url(size: size), URLValidator.isValidFlickrMediaURL(direct) {
            return DownloadSource(url: direct, isVideoStream: false)
        }

        // `getSizes` is the reliable path to originals: the constructed URL needs an
        // original secret that `extras` only sometimes provides.
        let stills = try await client.sizeEntries(for: photo.id).compactMap { entry -> (label: String, url: URL)? in
            guard entry.media.lowercased() != "video",
                  let url = URL(string: entry.source),
                  URLValidator.isValidFlickrMediaURL(url) else { return nil }
            return (entry.label, url)
        }
        let preferred: [String]
        switch size {
        case .original: preferred = ["Original", "Large 2048", "Large 1600", "Large"]
        case .large: preferred = ["Large", "Large 1600", "Medium 800", "Medium"]
        case .medium: preferred = ["Medium 640", "Medium", "Small 320"]
        case .small: preferred = ["Small 320", "Small", "Thumbnail"]
        case .thumbnail: preferred = ["Large Square", "Square", "Thumbnail"]
        }
        for label in preferred {
            if let match = stills.first(where: { $0.label == label }) {
                return DownloadSource(url: match.url, isVideoStream: false)
            }
        }
        guard let largest = stills.last else {
            throw FlickrError.malformedResponse("no valid downloadable size for photo \(photo.id)")
        }
        return DownloadSource(url: largest.url, isVideoStream: false)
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

public actor Downloader {
    private let client: FlickrClient

    public init(client: FlickrClient) {
        self.client = client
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

            let (temp, response) = try await client.downloadSession.download(from: source.url)
            do {
                if let finalURL = response.url, !source.allows(finalURL) {
                    try? FileManager.default.removeItem(at: temp)
                    return DownloadResult(photo: photo, fileURL: nil, error: "Blocked redirect to untrusted host")
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: temp)
                    return DownloadResult(photo: photo, fileURL: nil, error: "HTTP \(http.statusCode)")
                }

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
        let sanitized = photo.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let base = sanitized.isEmpty ? safeID : "\(sanitized.prefix(80))_\(safeID)"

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
