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
            let url = try await resolveURL(for: photo, size: size)
            let (temp, response) = try await client.session.download(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: temp)
                return DownloadResult(photo: photo, fileURL: nil, error: "HTTP \(http.statusCode)")
            }

            let destination = uniqueDestination(for: photo, url: url, in: directory)
            try FileManager.default.moveItem(at: temp, to: destination)
            return DownloadResult(photo: photo, fileURL: destination, error: nil)
        } catch is CancellationError {
            return DownloadResult(photo: photo, fileURL: nil, error: "Cancelled")
        } catch {
            return DownloadResult(photo: photo, fileURL: nil, error: error.localizedDescription)
        }
    }

    /// `getSizes` is the reliable path to originals — the constructed URL needs an
    /// original secret that `extras` only sometimes provides.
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

    /// Names files by title where possible, falling back to the photo ID, and never
    /// clobbers an existing file.
    private func uniqueDestination(for photo: Photo, url: URL, in directory: URL) -> URL {
        let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
        let sanitized = photo.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let base = sanitized.isEmpty ? photo.id : "\(sanitized.prefix(80))_\(photo.id)"

        var candidate = directory.appendingPathComponent("\(base).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)-\(counter).\(ext)")
            counter += 1
        }
        return candidate
    }
}
