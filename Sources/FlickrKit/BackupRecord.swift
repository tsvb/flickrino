import Foundation

/// What a backup folder remembers about each photo it holds, kept in a hidden file at its top.
///
/// File names carry only the photo's ID, which can't show that a photo was replaced or rotated on
/// Flickr, that a file was cut off later, or that a smaller copy had to stand in for the original.
/// Backups made by version 1.0.0 have no record; their files count as good until something says otherwise.
struct BackupRecord: Codable, Sendable {
    static let filename = ".flickrino-backup.json"

    struct Entry: Codable, Equatable, Sendable {
        /// The original's file name on Flickr, which includes a secret that changes with the file.
        var original: String?
        /// The secret used by every smaller size, for photos whose original address isn't known.
        var secret: String?
        var bytes: Int64
        /// The size that was asked for. Nil for a file from 1.0.0, which didn't write it down.
        var size: PhotoSize?
        /// The address of the smaller copy that was saved because Flickr didn't offer the original.
        var reducedCopy: String?

        init(photo: Photo, bytes: Int64, size: PhotoSize?, reducedCopy: String? = nil) {
            self.bytes = bytes
            self.size = size
            self.reducedCopy = reducedCopy
            noteAddress(of: photo)
        }

        /// True if the file on Flickr is no longer the one that was saved.
        func isOutdated(for photo: Photo) -> Bool {
            if let original, let current = Self.originalName(of: photo) { return original != current }
            if let secret, !photo.secret.isEmpty { return secret != photo.secret }
            return false
        }

        /// Changing who can see a photo can change `secret` without touching the file, so it is
        /// brought up to date whenever the photo turns out to be the same.
        mutating func noteAddress(of photo: Photo) {
            original = Self.originalName(of: photo) ?? original
            secret = photo.secret.isEmpty ? secret : photo.secret
        }

        private static func originalName(of photo: Photo) -> String? {
            photo.url(size: .original)?.deletingPathExtension().lastPathComponent
        }
    }

    private(set) var version = 1
    var photos: [String: Entry] = [:]

    static func read(from folder: URL) -> BackupRecord {
        let file = folder.appendingPathComponent(filename)
        guard SecureFileIO.isRegularNonSymlinkFile(file),
              let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(BackupRecord.self, from: data),
              record.version == 1 else { return BackupRecord() }
        return record
    }

    func write(to folder: URL) throws {
        let file = folder.appendingPathComponent(Self.filename)
        // A link here was not made by this app, and writing through it could reach any file.
        guard !FileManager.default.fileExists(atPath: file.path) || SecureFileIO.isRegularNonSymlinkFile(file) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: file.path])
        }
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}

extension PhotoSize: Codable {
    /// Smallest to largest.
    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}
