import Foundation

public struct DownloadResult: Sendable {
    public var photo: Photo
    public var fileURL: URL?
    public var error: String?

    public var succeeded: Bool { fileURL != nil }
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
            let isVideo = photo.media.lowercased() == "video"
            let url = try await resolveURL(for: photo, size: size, isVideo: isVideo)
            guard Self.isAllowedDownloadURL(url, isVideo: isVideo) else {
                return DownloadResult(photo: photo, fileURL: nil, error: "Untrusted download URL")
            }

            let (temp, response) = try await client.session.download(from: url)
            do {
                if let finalURL = response.url, !Self.isAllowedDownloadURL(finalURL, isVideo: isVideo) {
                    try? FileManager.default.removeItem(at: temp)
                    return DownloadResult(photo: photo, fileURL: nil, error: "Blocked redirect to untrusted host")
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: temp)
                    return DownloadResult(photo: photo, fileURL: nil, error: "HTTP \(http.statusCode)")
                }

                let destination = try uniqueDestination(for: photo, url: url, in: directory)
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
            return DownloadResult(photo: photo, fileURL: nil, error: "Cancelled")
        } catch {
            return DownloadResult(photo: photo, fileURL: nil, error: error.localizedDescription)
        }
    }

    private static func isAllowedDownloadURL(_ url: URL, isVideo: Bool) -> Bool {
        isVideo ? URLValidator.isValidFlickrVideoURL(url) : URLValidator.isValidFlickrMediaURL(url)
    }

    private static func isSymlink(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType
        else { return false }
        return type == .typeSymbolicLink
    }

    /// `getSizes` is the reliable path to originals — the constructed URL needs an
    /// original secret that `extras` only sometimes provides.
    private func resolveURL(for photo: Photo, size: PhotoSize, isVideo: Bool) async throws -> URL {
        if let direct = photo.url(size: size), Self.isAllowedDownloadURL(direct, isVideo: isVideo) {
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
               Self.isAllowedDownloadURL(url, isVideo: isVideo) {
                return url
            }
        }
        if let fallback = available.reversed().compactMap({ URL(string: $0.url) }).first(where: {
            Self.isAllowedDownloadURL($0, isVideo: isVideo)
        }) {
            return fallback
        }
        throw FlickrError.malformedResponse("no valid downloadable size for photo \(photo.id)")
    }

    /// Names files by title where possible, falling back to the sanitized photo ID, and never
    /// clobbers an existing file or follows a symlink outside `directory`.
    private func uniqueDestination(for photo: Photo, url: URL, in directory: URL) throws -> URL {
        let ext = SecureFileIO.sanitizedExtension(url.pathExtension, fallback: "jpg")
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
