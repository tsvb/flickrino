import Foundation
import SQLite3

/// Scope for a local SQLite search query.
public enum IndexScope: Sendable, Hashable {
    case all
    case notInAlbum
    case album(String)
}

/// Summary statistics for the local SQLite library index.
public struct IndexStats: Sendable, Equatable {
    public var photoCount: Int = 0
    public var albumCount: Int = 0
    public var geotaggedCount: Int = 0
    public var placeIndexedCount: Int = 0
    public var embeddingIndexedCount: Int = 0
    public var exifIndexedCount: Int = 0
    public var visionIndexedCount: Int = 0
    public var lastFullSync: Date?
    public var lastIncrementalSync: Date?
    public var userID: String?
    public var databaseBytes: Int64 = 0

    public var isPopulated: Bool { photoCount > 0 || lastFullSync != nil }

    public init() {}
}

public struct LocalSearchResult: Sendable {
    public var photos: [Photo]
    public var total: Int
    public var durationMs: Double
}

public struct TagCount: Identifiable, Sendable, Hashable {
    public var tag: String
    public var count: Int
    public var id: String { tag }

    public init(tag: String, count: Int) {
        self.tag = tag
        self.count = count
    }
}

/// Reverse-geocoded human-readable location metadata cached in SQLite for a geotagged photo.
public struct PlaceInfo: Codable, Hashable, Sendable {
    public var name: String
    public var city: String
    public var region: String
    public var country: String

    public init(name: String = "", city: String = "", region: String = "", country: String = "") {
        self.name = name
        self.city = city
        self.region = region
        self.country = country
    }

    public var isEmpty: Bool {
        name.isEmpty && city.isEmpty && region.isEmpty && country.isEmpty
    }

    /// Best concise display label such as `"Kyoto, Japan"` or `"San Francisco, CA"`.
    public var displayLabel: String {
        let primary = !city.isEmpty ? city : (!name.isEmpty ? name : region)
        if !primary.isEmpty && !country.isEmpty && primary.caseInsensitiveCompare(country) != .orderedSame {
            return "\(primary), \(country)"
        }
        return !primary.isEmpty ? primary : country
    }
}

/// Aggregated place summary returned by `LibraryIndex.placeCounts()` for browsing Places by city/country.
public struct PlaceCount: Identifiable, Hashable, Sendable {
    public var id: String { "\(city)|\(country)" }
    public var city: String
    public var country: String
    public var count: Int
    public var sampleCoordinate: GeoCoordinate

    public var displayLabel: String {
        if !city.isEmpty && !country.isEmpty && city.caseInsensitiveCompare(country) != .orderedSame {
            return "\(city), \(country)"
        }
        return !city.isEmpty ? city : country
    }

    public var searchToken: String {
        let raw = !city.isEmpty ? city : country
        let key = !city.isEmpty ? "city" : "country"
        let escaped = raw.contains(where: \.isWhitespace) ? "\"\(raw)\"" : raw
        return "\(key):\(escaped)"
    }

    public init(city: String, country: String, count: Int, sampleCoordinate: GeoCoordinate) {
        self.city = city
        self.country = country
        self.count = count
        self.sampleCoordinate = sampleCoordinate
    }
}

public enum LibraryIndexError: LocalizedError {
    case sqlite(code: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case let .sqlite(code, message):
            return "Local index error (\(code)): \(message)"
        }
    }
}

/// Zero-dependency SQLite + FTS5 local catalog of the user's Flickr library.
///
/// Mirrors photo metadata, album memberships, EXIF fields, and Claude Vision analyses so
/// searching, sorting, and filtering run in milliseconds across the entire library — even
/// in Albums and "Not in an album", where Flickr's API drops most filter parameters.
public actor LibraryIndex {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let schemaVersion: Int32 = 3

    private final class ConnectionBox: @unchecked Sendable {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close(handle) }
    }

    private let fileURL: URL?
    private var connectionBox: ConnectionBox?

    /// Pass `fileURL: nil` to use `~/Library/Application Support/Flickrino/library.sqlite`,
    /// or a specific URL (or in-memory test DB via `inMemory: true`).
    public init(fileURL: URL? = nil, inMemory: Bool = false) {
        if inMemory {
            self.fileURL = nil
        } else if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Flickrino", isDirectory: true)
            self.fileURL = support.appendingPathComponent("library.sqlite")
        }
    }

    // MARK: - Connection & Schema

    private func connection() throws -> OpaquePointer {
        if let connectionBox { return connectionBox.handle }

        let path: String
        if let fileURL {
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            path = fileURL.path
        } else {
            path = ":memory:"
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "failed to open SQLite"
            if let handle { sqlite3_close(handle) }
            throw LibraryIndexError.sqlite(code: rc, message: message)
        }
        let box = ConnectionBox(handle)
        try configureAndMigrate(handle)
        connectionBox = box
        return handle
    }

    private func configureAndMigrate(_ db: OpaquePointer) throws {
        try exec(db, """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;
            PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -16000;
            PRAGMA busy_timeout = 5000;
        """)

        let currentVersion = try querySingleInt(db, "PRAGMA user_version;")
        guard currentVersion < Self.schemaVersion else { return }

        if currentVersion < 1 {
            try exec(db, """
                CREATE TABLE IF NOT EXISTS sync_meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS photos (
                    id TEXT PRIMARY KEY,
                    owner_id TEXT NOT NULL DEFAULT '',
                    secret TEXT NOT NULL DEFAULT '',
                    server TEXT NOT NULL DEFAULT '',
                    farm INTEGER NOT NULL DEFAULT 0,
                    title TEXT NOT NULL DEFAULT '',
                    description TEXT NOT NULL DEFAULT '',
                    is_public INTEGER NOT NULL DEFAULT 1,
                    is_friend INTEGER NOT NULL DEFAULT 0,
                    is_family INTEGER NOT NULL DEFAULT 0,
                    tags_json TEXT NOT NULL DEFAULT '[]',
                    tags_text TEXT NOT NULL DEFAULT '',
                    tag_count INTEGER NOT NULL DEFAULT 0,
                    views INTEGER NOT NULL DEFAULT 0,
                    faves INTEGER NOT NULL DEFAULT 0,
                    comments INTEGER NOT NULL DEFAULT 0,
                    license TEXT NOT NULL DEFAULT '',
                    media TEXT NOT NULL DEFAULT 'photo',
                    date_taken REAL,
                    date_taken_year INTEGER,
                    date_uploaded REAL,
                    latitude REAL,
                    longitude REAL,
                    has_geo INTEGER NOT NULL DEFAULT 0,
                    original_secret TEXT,
                    original_format TEXT,
                    original_width INTEGER,
                    original_height INTEGER,
                    urls_json TEXT NOT NULL DEFAULT '{}',
                    exif_camera TEXT NOT NULL DEFAULT '',
                    exif_lens TEXT NOT NULL DEFAULT '',
                    exif_focal REAL,
                    exif_aperture REAL,
                    exif_iso INTEGER,
                    exif_has INTEGER NOT NULL DEFAULT 0,
                    vision_summary TEXT NOT NULL DEFAULT '',
                    vision_title TEXT NOT NULL DEFAULT '',
                    vision_tags_json TEXT NOT NULL DEFAULT '[]',
                    vision_subjects_json TEXT NOT NULL DEFAULT '[]',
                    vision_quality TEXT NOT NULL DEFAULT '',
                    vision_notes TEXT NOT NULL DEFAULT '',
                    vision_model TEXT NOT NULL DEFAULT '',
                    vision_input_tokens INTEGER NOT NULL DEFAULT 0,
                    vision_output_tokens INTEGER NOT NULL DEFAULT 0,
                    vision_has INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL DEFAULT 0
                );

                CREATE TABLE IF NOT EXISTS albums (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL DEFAULT '',
                    description TEXT NOT NULL DEFAULT '',
                    photo_count INTEGER NOT NULL DEFAULT 0,
                    video_count INTEGER NOT NULL DEFAULT 0,
                    primary_photo_id TEXT NOT NULL DEFAULT '',
                    secret TEXT NOT NULL DEFAULT '',
                    server TEXT NOT NULL DEFAULT '',
                    sort_order INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE IF NOT EXISTS album_photos (
                    album_id TEXT NOT NULL,
                    photo_id TEXT NOT NULL,
                    position INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (album_id, photo_id),
                    FOREIGN KEY (album_id) REFERENCES albums(id) ON DELETE CASCADE
                );

                CREATE VIRTUAL TABLE IF NOT EXISTS photos_fts USING fts5(
                    photo_id UNINDEXED,
                    title,
                    description,
                    tags,
                    exif_camera,
                    exif_lens,
                    vision_text,
                    tokenize='unicode61 remove_diacritics 2'
                );

                CREATE INDEX IF NOT EXISTS idx_photos_taken ON photos(date_taken DESC);
                CREATE INDEX IF NOT EXISTS idx_photos_uploaded ON photos(date_uploaded DESC);
                CREATE INDEX IF NOT EXISTS idx_photos_views ON photos(views DESC);
                CREATE INDEX IF NOT EXISTS idx_photos_tag_count ON photos(tag_count);
                CREATE INDEX IF NOT EXISTS idx_photos_geo ON photos(has_geo);
                CREATE INDEX IF NOT EXISTS idx_photos_public ON photos(is_public);
                CREATE INDEX IF NOT EXISTS idx_photos_media ON photos(media);
                CREATE INDEX IF NOT EXISTS idx_photos_year ON photos(date_taken_year);
                CREATE INDEX IF NOT EXISTS idx_photos_exif_iso ON photos(exif_iso);
                CREATE INDEX IF NOT EXISTS idx_photos_exif_focal ON photos(exif_focal);
                CREATE INDEX IF NOT EXISTS idx_photos_exif_aperture ON photos(exif_aperture);
                CREATE INDEX IF NOT EXISTS idx_album_photos_photo ON album_photos(photo_id);
                CREATE INDEX IF NOT EXISTS idx_album_photos_album_pos ON album_photos(album_id, position);

                PRAGMA user_version = 1;
            """)
        }

        if currentVersion < 2 {
            try exec(db, """
                ALTER TABLE photos ADD COLUMN place_name TEXT NOT NULL DEFAULT '';
                ALTER TABLE photos ADD COLUMN place_city TEXT NOT NULL DEFAULT '';
                ALTER TABLE photos ADD COLUMN place_region TEXT NOT NULL DEFAULT '';
                ALTER TABLE photos ADD COLUMN place_country TEXT NOT NULL DEFAULT '';
                CREATE INDEX IF NOT EXISTS idx_photos_place_country ON photos(place_country);
                CREATE INDEX IF NOT EXISTS idx_photos_place_city ON photos(place_city);
                PRAGMA user_version = 2;
            """)
        }

        if currentVersion < 3 {
            try exec(db, """
                CREATE TABLE IF NOT EXISTS photo_embeddings (
                    photo_id TEXT PRIMARY KEY,
                    revision INTEGER NOT NULL DEFAULT 2,
                    dims INTEGER NOT NULL,
                    vector BLOB NOT NULL,
                    updated_at REAL NOT NULL DEFAULT 0
                );
                PRAGMA user_version = 3;
            """)
        }
    }

    // MARK: - Metadata & Stats

    public func metaValue(for key: String) throws -> String? {
        let db = try connection()
        let stmt = try prepare(db, "SELECT value FROM sync_meta WHERE key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    public func setMetaValue(_ value: String?, for key: String) throws {
        let db = try connection()
        if let value {
            let stmt = try prepare(db, "INSERT OR REPLACE INTO sync_meta (key, value) VALUES (?, ?);")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            try stepDone(db, stmt)
        } else {
            let stmt = try prepare(db, "DELETE FROM sync_meta WHERE key = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            try stepDone(db, stmt)
        }
    }

    public func stats() throws -> IndexStats {
        let db = try connection()
        var s = IndexStats()
        s.photoCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM photos;"))
        s.albumCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM albums;"))
        s.geotaggedCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM photos WHERE has_geo = 1;"))
        s.placeIndexedCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM photos WHERE has_geo = 1 AND (place_name != '' OR place_city != '' OR place_country != '');"))
        s.embeddingIndexedCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM photo_embeddings;"))
        s.exifIndexedCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM photos WHERE exif_has = 1;"))
        s.visionIndexedCount = Int(try querySingleInt(db, "SELECT COUNT(*) FROM photos WHERE vision_has = 1;"))
        s.userID = try metaValue(for: "user_id")
        if let raw = try metaValue(for: "last_full_sync"), let ts = Double(raw) {
            s.lastFullSync = Date(timeIntervalSince1970: ts)
        }
        if let raw = try metaValue(for: "last_incremental_sync"), let ts = Double(raw) {
            s.lastIncrementalSync = Date(timeIntervalSince1970: ts)
        }
        if let fileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? Int64 {
            s.databaseBytes = size
        }
        return s
    }

    public func clear() throws {
        let db = try connection()
        try transaction(db) {
            try exec(db, """
                DELETE FROM album_photos;
                DELETE FROM albums;
                DELETE FROM photo_embeddings;
                DELETE FROM photos;
                DELETE FROM photos_fts;
                DELETE FROM sync_meta;
            """)
        }
        try? exec(db, "VACUUM;")
    }

    // MARK: - Upserts & Write-Through Mutations

    /// Inserts or updates a batch of photos inside one transaction, preserving any
    /// previously indexed EXIF and AI Vision columns for existing photo IDs.
    public func upsertPhotos(_ photos: [Photo]) throws {
        guard !photos.isEmpty else { return }
        let db = try connection()
        let encoder = JSONEncoder()
        let now = Date().timeIntervalSince1970
        var gmtCalendar = Calendar(identifier: .gregorian)
        gmtCalendar.timeZone = .gmt

        try transaction(db) {
            let upsertSQL = """
                INSERT INTO photos (
                    id, owner_id, secret, server, farm, title, description,
                    is_public, is_friend, is_family,
                    tags_json, tags_text, tag_count,
                    views, faves, comments, license, media,
                    date_taken, date_taken_year, date_uploaded,
                    latitude, longitude, has_geo,
                    original_secret, original_format, original_width, original_height,
                    urls_json, updated_at
                ) VALUES (
                    ?, ?, ?, ?, ?, ?, ?,
                    ?, ?, ?,
                    ?, ?, ?,
                    ?, ?, ?, ?, ?,
                    ?, ?, ?,
                    ?, ?, ?,
                    ?, ?, ?, ?,
                    ?, ?
                )
                ON CONFLICT(id) DO UPDATE SET
                    owner_id = excluded.owner_id,
                    secret = excluded.secret,
                    server = excluded.server,
                    farm = excluded.farm,
                    title = excluded.title,
                    description = excluded.description,
                    is_public = excluded.is_public,
                    is_friend = excluded.is_friend,
                    is_family = excluded.is_family,
                    tags_json = excluded.tags_json,
                    tags_text = excluded.tags_text,
                    tag_count = excluded.tag_count,
                    views = excluded.views,
                    faves = excluded.faves,
                    comments = excluded.comments,
                    license = excluded.license,
                    media = excluded.media,
                    date_taken = excluded.date_taken,
                    date_taken_year = excluded.date_taken_year,
                    date_uploaded = excluded.date_uploaded,
                    latitude = excluded.latitude,
                    longitude = excluded.longitude,
                    has_geo = excluded.has_geo,
                    place_name = CASE
                        WHEN excluded.has_geo = 0 THEN ''
                        WHEN photos.latitude IS NULL OR photos.longitude IS NULL THEN photos.place_name
                        WHEN ABS(photos.latitude - excluded.latitude) > 0.005 OR ABS(photos.longitude - excluded.longitude) > 0.005 THEN ''
                        ELSE photos.place_name
                    END,
                    place_city = CASE
                        WHEN excluded.has_geo = 0 THEN ''
                        WHEN photos.latitude IS NULL OR photos.longitude IS NULL THEN photos.place_city
                        WHEN ABS(photos.latitude - excluded.latitude) > 0.005 OR ABS(photos.longitude - excluded.longitude) > 0.005 THEN ''
                        ELSE photos.place_city
                    END,
                    place_region = CASE
                        WHEN excluded.has_geo = 0 THEN ''
                        WHEN photos.latitude IS NULL OR photos.longitude IS NULL THEN photos.place_region
                        WHEN ABS(photos.latitude - excluded.latitude) > 0.005 OR ABS(photos.longitude - excluded.longitude) > 0.005 THEN ''
                        ELSE photos.place_region
                    END,
                    place_country = CASE
                        WHEN excluded.has_geo = 0 THEN ''
                        WHEN photos.latitude IS NULL OR photos.longitude IS NULL THEN photos.place_country
                        WHEN ABS(photos.latitude - excluded.latitude) > 0.005 OR ABS(photos.longitude - excluded.longitude) > 0.005 THEN ''
                        ELSE photos.place_country
                    END,
                    original_secret = COALESCE(excluded.original_secret, photos.original_secret),
                    original_format = COALESCE(excluded.original_format, photos.original_format),
                    original_width = COALESCE(excluded.original_width, photos.original_width),
                    original_height = COALESCE(excluded.original_height, photos.original_height),
                    urls_json = excluded.urls_json,
                    updated_at = excluded.updated_at;
            """
            let stmt = try prepare(db, upsertSQL)
            defer { sqlite3_finalize(stmt) }

            let deleteFTS = try prepare(db, "DELETE FROM photos_fts WHERE photo_id = ?;")
            defer { sqlite3_finalize(deleteFTS) }

            let insertFTS = try prepare(db, """
                INSERT INTO photos_fts (photo_id, title, description, tags, exif_camera, exif_lens, vision_text)
                SELECT id, title, description, tags_text, exif_camera, exif_lens,
                       trim(vision_summary || ' ' || vision_title || ' ' || vision_quality || ' ' || vision_notes || ' ' || vision_tags_json || ' ' || vision_subjects_json)
                FROM photos WHERE id = ?;
            """)
            defer { sqlite3_finalize(insertFTS) }

            for photo in photos {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                let tagsJSON = (try? encoder.encode(photo.tags)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                let tagsText = photo.tags.joined(separator: " ")
                let urlsJSON = (try? encoder.encode(photo.urls)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                let takenYear = photo.dateTaken.map { gmtCalendar.component(.year, from: $0) }

                bindText(stmt, 1, photo.id)
                bindText(stmt, 2, photo.ownerID)
                bindText(stmt, 3, photo.secret)
                bindText(stmt, 4, photo.server)
                sqlite3_bind_int64(stmt, 5, Int64(photo.farm))
                bindText(stmt, 6, photo.title)
                bindText(stmt, 7, photo.description)
                sqlite3_bind_int64(stmt, 8, photo.isPublic ? 1 : 0)
                sqlite3_bind_int64(stmt, 9, photo.isFriend ? 1 : 0)
                sqlite3_bind_int64(stmt, 10, photo.isFamily ? 1 : 0)
                bindText(stmt, 11, tagsJSON)
                bindText(stmt, 12, tagsText)
                sqlite3_bind_int64(stmt, 13, Int64(photo.tags.count))
                sqlite3_bind_int64(stmt, 14, Int64(photo.views))
                sqlite3_bind_int64(stmt, 15, Int64(photo.faves))
                sqlite3_bind_int64(stmt, 16, Int64(photo.comments))
                bindText(stmt, 17, photo.license)
                bindText(stmt, 18, photo.media)
                bindOptionalDouble(stmt, 19, photo.dateTaken?.timeIntervalSince1970)
                bindOptionalInt(stmt, 20, takenYear)
                bindOptionalDouble(stmt, 21, photo.dateUploaded?.timeIntervalSince1970)
                bindOptionalDouble(stmt, 22, photo.latitude)
                bindOptionalDouble(stmt, 23, photo.longitude)
                sqlite3_bind_int64(stmt, 24, photo.hasLocation ? 1 : 0)
                bindOptionalText(stmt, 25, photo.originalSecret)
                bindOptionalText(stmt, 26, photo.originalFormat)
                bindOptionalInt(stmt, 27, photo.originalWidth)
                bindOptionalInt(stmt, 28, photo.originalHeight)
                bindText(stmt, 29, urlsJSON)
                sqlite3_bind_double(stmt, 30, now)
                try stepDone(db, stmt)

                sqlite3_reset(deleteFTS)
                bindText(deleteFTS, 1, photo.id)
                try stepDone(db, deleteFTS)

                sqlite3_reset(insertFTS)
                bindText(insertFTS, 1, photo.id)
                try stepDone(db, insertFTS)
            }
        }
    }

    public func deletePhotos(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            let delPhoto = try prepare(db, "DELETE FROM photos WHERE id = ?;")
            let delFTS = try prepare(db, "DELETE FROM photos_fts WHERE photo_id = ?;")
            let delMem = try prepare(db, "DELETE FROM album_photos WHERE photo_id = ?;")
            let delEmb = try prepare(db, "DELETE FROM photo_embeddings WHERE photo_id = ?;")
            defer {
                sqlite3_finalize(delPhoto)
                sqlite3_finalize(delFTS)
                sqlite3_finalize(delMem)
                sqlite3_finalize(delEmb)
            }
            for id in ids {
                sqlite3_reset(delPhoto); bindText(delPhoto, 1, id); try stepDone(db, delPhoto)
                sqlite3_reset(delFTS); bindText(delFTS, 1, id); try stepDone(db, delFTS)
                sqlite3_reset(delMem); bindText(delMem, 1, id); try stepDone(db, delMem)
                sqlite3_reset(delEmb); bindText(delEmb, 1, id); try stepDone(db, delEmb)
            }
        }
    }

    /// Prunes photos that are no longer present in Flickr after a full sync.
    public func deletePhotosNotIn(_ validIDs: Set<String>) throws {
        let db = try connection()
        let existing = try allPhotoIDs(db)
        let stale = existing.filter { !validIDs.contains($0) }
        if !stale.isEmpty {
            try deletePhotos(stale)
        }
    }

    public func replaceAlbums(_ albums: [Album]) throws {
        let db = try connection()
        let validIDs = Set(albums.map(\.id))

        try transaction(db) {
            // Remove deleted albums (cascades to album_photos).
            let existingStmt = try prepare(db, "SELECT id FROM albums;")
            var existingIDs: [String] = []
            while sqlite3_step(existingStmt) == SQLITE_ROW {
                existingIDs.append(columnText(existingStmt, 0))
            }
            sqlite3_finalize(existingStmt)

            let deleteStmt = try prepare(db, "DELETE FROM albums WHERE id = ?;")
            defer { sqlite3_finalize(deleteStmt) }
            for id in existingIDs where !validIDs.contains(id) {
                sqlite3_reset(deleteStmt)
                bindText(deleteStmt, 1, id)
                try stepDone(db, deleteStmt)
            }

            let upsertStmt = try prepare(db, """
                INSERT INTO albums (id, title, description, photo_count, video_count, primary_photo_id, secret, server, sort_order)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    description = excluded.description,
                    photo_count = excluded.photo_count,
                    video_count = excluded.video_count,
                    primary_photo_id = excluded.primary_photo_id,
                    secret = excluded.secret,
                    server = excluded.server,
                    sort_order = excluded.sort_order;
            """)
            defer { sqlite3_finalize(upsertStmt) }

            for (index, album) in albums.enumerated() {
                sqlite3_reset(upsertStmt)
                bindText(upsertStmt, 1, album.id)
                bindText(upsertStmt, 2, album.title)
                bindText(upsertStmt, 3, album.description)
                sqlite3_bind_int64(upsertStmt, 4, Int64(album.photoCount))
                sqlite3_bind_int64(upsertStmt, 5, Int64(album.videoCount))
                bindText(upsertStmt, 6, album.primaryPhotoID)
                bindText(upsertStmt, 7, album.secret)
                bindText(upsertStmt, 8, album.server)
                sqlite3_bind_int64(upsertStmt, 9, Int64(index))
                try stepDone(db, upsertStmt)
            }
        }
    }

    public func loadAlbums() throws -> [Album] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT id, title, description, photo_count, video_count, primary_photo_id, secret, server
            FROM albums ORDER BY sort_order ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        var result: [Album] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let json = JSONValue([
                "id": columnText(stmt, 0),
                "title": columnText(stmt, 1),
                "description": columnText(stmt, 2),
                "photos": Int(sqlite3_column_int64(stmt, 3)),
                "videos": Int(sqlite3_column_int64(stmt, 4)),
                "primary": columnText(stmt, 5),
                "secret": columnText(stmt, 6),
                "server": columnText(stmt, 7),
            ] as [String: Any])
            result.append(Album(json: json))
        }
        return result
    }

    public func replaceAlbumMembership(albumID: String, photoIDs: [String]) throws {
        let db = try connection()
        try transaction(db) {
            let del = try prepare(db, "DELETE FROM album_photos WHERE album_id = ?;")
            defer { sqlite3_finalize(del) }
            bindText(del, 1, albumID)
            try stepDone(db, del)

            let ins = try prepare(db, "INSERT OR IGNORE INTO album_photos (album_id, photo_id, position) VALUES (?, ?, ?);")
            defer { sqlite3_finalize(ins) }
            for (pos, photoID) in photoIDs.enumerated() {
                sqlite3_reset(ins)
                bindText(ins, 1, albumID)
                bindText(ins, 2, photoID)
                sqlite3_bind_int64(ins, 3, Int64(pos))
                try stepDone(db, ins)
            }
        }
    }

    public func addPhoto(_ photoID: String, toAlbum albumID: String) throws {
        let db = try connection()
        let nextPos = try querySingleInt(db, "SELECT COALESCE(MAX(position) + 1, 0) FROM album_photos WHERE album_id = '\(albumID.replacingOccurrences(of: "'", with: "''"))';")
        let stmt = try prepare(db, "INSERT OR IGNORE INTO album_photos (album_id, photo_id, position) VALUES (?, ?, ?);")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, albumID)
        bindText(stmt, 2, photoID)
        sqlite3_bind_int64(stmt, 3, nextPos)
        try stepDone(db, stmt)
    }

    public func removePhotos(_ photoIDs: [String], fromAlbum albumID: String) throws {
        guard !photoIDs.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            let stmt = try prepare(db, "DELETE FROM album_photos WHERE album_id = ? AND photo_id = ?;")
            defer { sqlite3_finalize(stmt) }
            for id in photoIDs {
                sqlite3_reset(stmt)
                bindText(stmt, 1, albumID)
                bindText(stmt, 2, id)
                try stepDone(db, stmt)
            }
        }
    }

    public func albumsContaining(photoID: String) throws -> [Album] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT a.id, a.title, a.description, a.photo_count, a.video_count, a.primary_photo_id, a.secret, a.server
            FROM albums a
            INNER JOIN album_photos ap ON ap.album_id = a.id
            WHERE ap.photo_id = ?
            ORDER BY a.sort_order ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, photoID)
        var result: [Album] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let json = JSONValue([
                "id": columnText(stmt, 0),
                "title": columnText(stmt, 1),
                "description": columnText(stmt, 2),
                "photos": Int(sqlite3_column_int64(stmt, 3)),
                "videos": Int(sqlite3_column_int64(stmt, 4)),
                "primary": columnText(stmt, 5),
                "secret": columnText(stmt, 6),
                "server": columnText(stmt, 7),
            ] as [String: Any])
            result.append(Album(json: json))
        }
        return result
    }

    /// Returns stored album item counts so incremental sync only re-fetches albums whose counts changed.
    public func indexedAlbumCounts() throws -> [String: Int] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT album_id, COUNT(*) FROM album_photos GROUP BY album_id;")
        defer { sqlite3_finalize(stmt) }
        var counts: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            counts[columnText(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return counts
    }

    /// Returns ordered photo IDs for a single album (for complete album reordering).
    public func photoIDs(inAlbum albumID: String) throws -> [String] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT photo_id FROM album_photos WHERE album_id = ? ORDER BY position ASC;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, albumID)
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(columnText(stmt, 0))
        }
        return ids
    }

    /// Returns every album's ordered photo IDs (`albumID -> [photoID]`) for full-library backup export.
    public func allAlbumMemberships() throws -> [String: [String]] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT album_id, photo_id FROM album_photos ORDER BY album_id ASC, position ASC;")
        defer { sqlite3_finalize(stmt) }
        var map: [String: [String]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            map[columnText(stmt, 0), default: []].append(columnText(stmt, 1))
        }
        return map
    }

    // MARK: - EXIF & Vision Enrichment

    /// Indexes parsed EXIF attributes (camera, lens, focal length, aperture, ISO) into SQLite + FTS5.
    public func updateExif(_ entriesByPhotoID: [String: [ExifEntry]]) throws {
        guard !entriesByPhotoID.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            let updateStmt = try prepare(db, """
                UPDATE photos
                SET exif_camera = ?, exif_lens = ?, exif_focal = ?, exif_aperture = ?, exif_iso = ?, exif_has = ?
                WHERE id = ?;
            """)
            let delFTS = try prepare(db, "DELETE FROM photos_fts WHERE photo_id = ?;")
            let insFTS = try prepare(db, """
                INSERT INTO photos_fts (photo_id, title, description, tags, exif_camera, exif_lens, vision_text)
                SELECT id, title, description, tags_text, exif_camera, exif_lens,
                       trim(vision_summary || ' ' || vision_title || ' ' || vision_quality || ' ' || vision_notes || ' ' || vision_tags_json || ' ' || vision_subjects_json)
                FROM photos WHERE id = ?;
            """)
            defer {
                sqlite3_finalize(updateStmt)
                sqlite3_finalize(delFTS)
                sqlite3_finalize(insFTS)
            }

            for (photoID, entries) in entriesByPhotoID {
                let extracted = Self.extractExifFields(entries)
                sqlite3_reset(updateStmt)
                sqlite3_clear_bindings(updateStmt)
                bindText(updateStmt, 1, extracted.camera)
                bindText(updateStmt, 2, extracted.lens)
                bindOptionalDouble(updateStmt, 3, extracted.focal)
                bindOptionalDouble(updateStmt, 4, extracted.aperture)
                bindOptionalInt(updateStmt, 5, extracted.iso)
                sqlite3_bind_int64(updateStmt, 6, entries.isEmpty ? 0 : 1)
                bindText(updateStmt, 7, photoID)
                try stepDone(db, updateStmt)

                if sqlite3_changes(db) > 0 {
                    sqlite3_reset(delFTS); bindText(delFTS, 1, photoID); try stepDone(db, delFTS)
                    sqlite3_reset(insFTS); bindText(insFTS, 1, photoID); try stepDone(db, insFTS)
                }
            }
        }
    }

    /// Persists a Claude Vision analysis into SQLite + FTS5 so it survives restarts and is searchable.
    public func saveVisionResult(_ result: VisionResult) throws {
        guard let analysis = result.analysis else { return }
        let db = try connection()
        let encoder = JSONEncoder()
        let tagsJSON = (try? encoder.encode(analysis.suggestedTags)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let subjectsJSON = (try? encoder.encode(analysis.subjects)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"

        try transaction(db) {
            let stmt = try prepare(db, """
                UPDATE photos SET
                    vision_summary = ?, vision_title = ?, vision_tags_json = ?,
                    vision_subjects_json = ?, vision_quality = ?, vision_notes = ?,
                    vision_model = ?, vision_input_tokens = ?, vision_output_tokens = ?,
                    vision_has = 1
                WHERE id = ?;
            """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, analysis.summary)
            bindText(stmt, 2, analysis.suggestedTitle)
            bindText(stmt, 3, tagsJSON)
            bindText(stmt, 4, subjectsJSON)
            bindText(stmt, 5, analysis.quality)
            bindText(stmt, 6, analysis.notes)
            bindText(stmt, 7, result.model)
            sqlite3_bind_int64(stmt, 8, Int64(result.inputTokens))
            sqlite3_bind_int64(stmt, 9, Int64(result.outputTokens))
            bindText(stmt, 10, result.photo.id)
            try stepDone(db, stmt)

            if sqlite3_changes(db) > 0 {
                let delFTS = try prepare(db, "DELETE FROM photos_fts WHERE photo_id = ?;")
                let insFTS = try prepare(db, """
                    INSERT INTO photos_fts (photo_id, title, description, tags, exif_camera, exif_lens, vision_text)
                    SELECT id, title, description, tags_text, exif_camera, exif_lens,
                           trim(vision_summary || ' ' || vision_title || ' ' || vision_quality || ' ' || vision_notes || ' ' || vision_tags_json || ' ' || vision_subjects_json)
                    FROM photos WHERE id = ?;
                """)
                defer {
                    sqlite3_finalize(delFTS)
                    sqlite3_finalize(insFTS)
                }
                bindText(delFTS, 1, result.photo.id); try stepDone(db, delFTS)
                bindText(insFTS, 1, result.photo.id); try stepDone(db, insFTS)
            }
        }
    }

    /// Loads all persisted AI Vision analyses from the local database.
    public func loadVisionResults() throws -> [String: VisionResult] {
        let db = try connection()
        let decoder = JSONDecoder()
        let stmt = try prepare(db, """
            SELECT \(Self.photoColumns),
                   vision_summary, vision_title, vision_tags_json, vision_subjects_json,
                   vision_quality, vision_notes, vision_model, vision_input_tokens, vision_output_tokens
            FROM photos
            WHERE vision_has = 1;
        """)
        defer { sqlite3_finalize(stmt) }

        var results: [String: VisionResult] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let photo = decodePhoto(from: stmt, decoder: decoder)
            let base = Self.photoColumnCount
            let tagsData = Data(columnText(stmt, base + 2).utf8)
            let subjectsData = Data(columnText(stmt, base + 3).utf8)
            let analysis = VisionAnalysis(
                summary: columnText(stmt, base + 0),
                suggestedTitle: columnText(stmt, base + 1),
                suggestedTags: (try? decoder.decode([String].self, from: tagsData)) ?? [],
                subjects: (try? decoder.decode([String].self, from: subjectsData)) ?? [],
                quality: columnText(stmt, base + 4),
                notes: columnText(stmt, base + 5)
            )
            results[photo.id] = VisionResult(
                photo: photo,
                analysis: analysis,
                error: nil,
                model: columnText(stmt, base + 6),
                inputTokens: Int(sqlite3_column_int64(stmt, base + 7)),
                outputTokens: Int(sqlite3_column_int64(stmt, base + 8))
            )
        }
        return results
    }

    /// Returns every tag in the indexed library sorted by popularity (count descending, then name).
    public func tagCounts() throws -> [TagCount] {
        let db = try connection()
        let decoder = JSONDecoder()
        let stmt = try prepare(db, "SELECT tags_json FROM photos WHERE tag_count > 0;")
        defer { sqlite3_finalize(stmt) }
        var counts: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let raw = columnText(stmt, 0)
            if let tags = try? decoder.decode([String].self, from: Data(raw.utf8)) {
                for tag in tags { counts[tag, default: 0] += 1 }
            }
        }
        return counts
            .map { TagCount(tag: $0.key, count: $0.value) }
            .sorted { $0.count == $1.count ? $0.tag < $1.tag : $0.count > $1.count }
    }

    /// Returns every photo in SQLite carrying at least one tag in `tags` (exact case-insensitive
    /// match against each photo's `tags_json`, supporting multi-word and Unicode tags cleanly).
    public func photos(withAnyTag tags: [String], limit: Int = 100_000) throws -> [Photo] {
        let targetLower = Set(
            tags
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !targetLower.isEmpty else { return [] }

        let db = try connection()
        let allASCII = targetLower.allSatisfy { $0.allSatisfy(\.isASCII) }
        let sql: String
        var bindings: [SQLBinding] = []

        if allASCII {
            let sorted = targetLower.sorted()
            let likeClauses = sorted.map { _ in "LOWER(tags_json) LIKE ? ESCAPE '\\'" }
            sql = """
                SELECT \(Self.photoColumns)
                FROM photos
                WHERE tag_count > 0 AND (\(likeClauses.joined(separator: " OR ")))
                ORDER BY (date_taken IS NULL), date_taken DESC, id DESC
                LIMIT ?;
            """
            bindings = sorted.map { .text("%\"\(Self.escapeLike($0))\"%") }
            bindings.append(.int(Int64(limit)))
        } else {
            sql = """
                SELECT \(Self.photoColumns)
                FROM photos
                WHERE tag_count > 0
                ORDER BY (date_taken IS NULL), date_taken DESC, id DESC;
            """
        }

        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt, bindings)

        let decoder = JSONDecoder()
        var matches: [Photo] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let photo = decodePhoto(from: stmt, decoder: decoder)
            if photo.tags.contains(where: { targetLower.contains($0.lowercased()) }) {
                matches.append(photo)
                if matches.count >= limit { break }
            }
        }
        return matches
    }

    /// Returns all geotagged photos stored in SQLite (optionally narrowed by `filter`),
    /// ordered newest capture date first for the interactive Places map workspace.
    public func geotaggedPhotos(
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = 50_000
    ) throws -> [Photo] {
        var geoFilter = filter
        geoFilter.geo = .tagged
        if geoFilter.sort == nil {
            geoFilter.sort = .dateTakenDesc
        }
        return try search(scope: .all, filter: geoFilter, limit: limit, offset: 0).photos
            .filter(\.hasLocation)
    }

    /// Returns ungeotagged photos stored in SQLite (optionally narrowed by `filter`) for the
    /// Places drag-to-geotag tray.
    public func ungeotaggedPhotos(
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = 500
    ) throws -> [Photo] {
        var noGeoFilter = filter
        noGeoFilter.geo = .untagged
        if noGeoFilter.sort == nil {
            noGeoFilter.sort = .dateTakenDesc
        }
        return try search(scope: .all, filter: noGeoFilter, limit: limit, offset: 0).photos
            .filter { !$0.hasLocation }
    }

    /// Persists reverse-geocoded place names (city/region/country) for photo IDs.
    public func updatePlaces(_ placesByPhotoID: [String: PlaceInfo]) throws {
        guard !placesByPhotoID.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            let stmt = try prepare(db, """
                UPDATE photos
                SET place_name = ?, place_city = ?, place_region = ?, place_country = ?
                WHERE id = ?;
            """)
            defer { sqlite3_finalize(stmt) }
            for (photoID, place) in placesByPhotoID {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, place.name)
                bindText(stmt, 2, place.city)
                bindText(stmt, 3, place.region)
                bindText(stmt, 4, place.country)
                bindText(stmt, 5, photoID)
                try stepDone(db, stmt)
            }
        }
    }

    /// Looks up cached reverse-geocoded place info for a single photo.
    public func placeInfo(for photoID: String) throws -> PlaceInfo? {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT place_name, place_city, place_region, place_country
            FROM photos WHERE id = ?;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, photoID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let info = PlaceInfo(
            name: columnText(stmt, 0),
            city: columnText(stmt, 1),
            region: columnText(stmt, 2),
            country: columnText(stmt, 3)
        )
        return info.isEmpty ? nil : info
    }

    /// Returns cached human-readable place display labels (`photoID -> "City, Country"`) for a set of photos.
    public func placeLabels(for photoIDs: Set<String>) throws -> [String: String] {
        guard !photoIDs.isEmpty else { return [:] }
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT id, place_name, place_city, place_region, place_country
            FROM photos
            WHERE has_geo = 1 AND (place_name != '' OR place_city != '' OR place_country != '');
        """)
        defer { sqlite3_finalize(stmt) }
        var map: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = columnText(stmt, 0)
            guard photoIDs.contains(id) else { continue }
            let info = PlaceInfo(
                name: columnText(stmt, 1),
                city: columnText(stmt, 2),
                region: columnText(stmt, 3),
                country: columnText(stmt, 4)
            )
            let label = info.displayLabel
            if !label.isEmpty {
                map[id] = label
            }
        }
        return map
    }

    /// Returns geotagged photos that have not yet been reverse-geocoded into place columns.
    public func photosNeedingReverseGeocode(limit: Int = 5_000) throws -> [Photo] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE has_geo = 1 AND place_name = '' AND place_city = '' AND place_country = ''
            ORDER BY (date_taken IS NULL), date_taken DESC
            LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(limit))
        let decoder = JSONDecoder()
        var results: [Photo] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let photo = decodePhoto(from: stmt, decoder: decoder)
            if photo.hasLocation { results.append(photo) }
        }
        return results
    }

    /// Aggregates reverse-geocoded places (city + country) by photo count for the Places browser.
    public func placeCounts() throws -> [PlaceCount] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT
                CASE WHEN place_city != '' THEN place_city ELSE place_name END AS city_label,
                place_country,
                COUNT(*) AS cnt,
                AVG(latitude),
                AVG(longitude)
            FROM photos
            WHERE has_geo = 1 AND (place_city != '' OR place_name != '' OR place_country != '')
            GROUP BY city_label, place_country
            ORDER BY cnt DESC, place_country ASC, city_label ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        var results: [PlaceCount] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let city = columnText(stmt, 0)
            let country = columnText(stmt, 1)
            let count = Int(sqlite3_column_int64(stmt, 2))
            let lat = sqlite3_column_double(stmt, 3)
            let lon = sqlite3_column_double(stmt, 4)
            guard !city.isEmpty || !country.isEmpty else { continue }
            results.append(PlaceCount(
                city: city,
                country: country,
                count: count,
                sampleCoordinate: GeoCoordinate(latitude: lat, longitude: lon)
            ))
        }
        return results
    }

    // MARK: - Visual Feature Embeddings & Pre-Upload Duplicate Checks

    /// Persists Vision feature-print embeddings in SQLite so visual duplicate scans run instantly on re-open.
    public func saveEmbeddings(_ embeddings: [String: VisualFeatureExtractor.Embedding]) throws {
        guard !embeddings.isEmpty else { return }
        let db = try connection()
        let now = Date().timeIntervalSince1970

        try transaction(db) {
            let stmt = try prepare(db, """
                INSERT INTO photo_embeddings (photo_id, revision, dims, vector, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(photo_id) DO UPDATE SET
                    revision = excluded.revision,
                    dims = excluded.dims,
                    vector = excluded.vector,
                    updated_at = excluded.updated_at;
            """)
            defer { sqlite3_finalize(stmt) }

            for (photoID, emb) in embeddings where !emb.vector.isEmpty {
                let blob = VisualFeatureExtractor.encodeVector(emb.vector)
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, photoID)
                sqlite3_bind_int64(stmt, 2, Int64(emb.revision))
                sqlite3_bind_int64(stmt, 3, Int64(emb.vector.count))
                blob.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(blob.count), Self.transient)
                }
                sqlite3_bind_double(stmt, 5, now)
                try stepDone(db, stmt)
            }
        }
    }

    /// Loads cached visual feature embeddings (filtered to `photoIDs` if supplied).
    public func loadEmbeddings(for photoIDs: Set<String>? = nil) throws -> [String: [Float]] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT photo_id, vector FROM photo_embeddings;")
        defer { sqlite3_finalize(stmt) }

        var result: [String: [Float]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = columnText(stmt, 0)
            if let photoIDs, !photoIDs.contains(id) { continue }
            guard let ptr = sqlite3_column_blob(stmt, 1) else { continue }
            let length = Int(sqlite3_column_bytes(stmt, 1))
            guard length > 0 else { continue }
            let data = Data(bytes: ptr, count: length)
            let vector = VisualFeatureExtractor.decodeVector(data)
            if !vector.isEmpty {
                result[id] = vector
            }
        }
        return result
    }

    /// Returns a map of `photoID -> albumCount` across the library for keeper ranking.
    public func photoAlbumCounts() throws -> [String: Int] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT photo_id, COUNT(*) FROM album_photos GROUP BY photo_id;")
        defer { sqlite3_finalize(stmt) }
        var map: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            map[columnText(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return map
    }

    /// Checks a batch of staged local upload fingerprints against SQLite by capture timestamp
    /// and normalized title to warn before accidental re-uploads.
    public func findPotentialUploadDuplicates(
        for fingerprints: [LocalUploadFingerprint]
    ) throws -> [URL: [UploadDuplicateMatch]] {
        guard !fingerprints.isEmpty else { return [:] }
        let db = try connection()
        let decoder = JSONDecoder()

        let byTimeStmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE date_taken BETWEEN ? AND ?
            LIMIT 12;
        """)
        let byTitleStmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE LOWER(TRIM(title)) LIKE ? ESCAPE '\\'
            LIMIT 12;
        """)
        defer {
            sqlite3_finalize(byTimeStmt)
            sqlite3_finalize(byTitleStmt)
        }

        var results: [URL: [UploadDuplicateMatch]] = [:]

        for fp in fingerprints {
            var candidates: [String: Photo] = [:]

            if let taken = fp.dateTaken {
                let ts = taken.timeIntervalSince1970
                sqlite3_reset(byTimeStmt)
                sqlite3_clear_bindings(byTimeStmt)
                sqlite3_bind_double(byTimeStmt, 1, ts - 2.5)
                sqlite3_bind_double(byTimeStmt, 2, ts + 2.5)
                while sqlite3_step(byTimeStmt) == SQLITE_ROW {
                    let photo = decodePhoto(from: byTimeStmt, decoder: decoder)
                    candidates[photo.id] = photo
                }
            }

            let normStem = DuplicateFinder.normalizeTitle(fp.titleStem)
            if !normStem.isEmpty {
                sqlite3_reset(byTitleStmt)
                sqlite3_clear_bindings(byTitleStmt)
                bindText(byTitleStmt, 1, "\(Self.escapeLike(normStem))%")
                while sqlite3_step(byTitleStmt) == SQLITE_ROW {
                    let photo = decodePhoto(from: byTitleStmt, decoder: decoder)
                    candidates[photo.id] = photo
                }
            }

            if !candidates.isEmpty {
                let matches = UploadDuplicateChecker.match(
                    fingerprint: fp,
                    against: Array(candidates.values)
                )
                if !matches.isEmpty {
                    results[fp.url] = matches
                }
            }
        }

        return results
    }

    // MARK: - Search

    /// Executes an instant local SQLite + FTS5 query honoring every filter and structured token,
    /// regardless of whether the scope is Photostream, an Album, or "Not in an album".
    public func search(
        scope: IndexScope = .all,
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = 200,
        offset: Int = 0
    ) throws -> LocalSearchResult {
        let start = CFAbsoluteTimeGetCurrent()
        let db = try connection()
        let parsed = ParsedSearchQuery.parse(filter.text)

        var joins: [String] = []
        var clauses: [String] = []
        var bindings: [SQLBinding] = []

        // 1. Scope
        switch scope {
        case .all:
            break
        case .notInAlbum:
            clauses.append("NOT EXISTS (SELECT 1 FROM album_photos ap WHERE ap.photo_id = p.id)")
        case let .album(albumID):
            joins.append("INNER JOIN album_photos ap_scope ON ap_scope.photo_id = p.id AND ap_scope.album_id = ?")
            bindings.append(.text(albumID))
        }

        // 2. FTS5 full-text inclusion terms (supports prefix matching + diacritic folding)
        var usedFTS = false
        if !parsed.includeTerms.isEmpty {
            let ftsExpr = Self.buildFTSMatchExpression(parsed.includeTerms)
            if !ftsExpr.isEmpty {
                usedFTS = true
                joins.append("INNER JOIN photos_fts fts ON fts.photo_id = p.id")
                clauses.append("photos_fts MATCH ?")
                bindings.append(.text(ftsExpr))
            }
        }

        // 3. Excluded text terms (`-wedding`)
        for term in parsed.excludeTerms {
            let subExpr = Self.buildFTSMatchExpression([term])
            if !subExpr.isEmpty {
                clauses.append("p.id NOT IN (SELECT photo_id FROM photos_fts WHERE photos_fts MATCH ?)")
                bindings.append(.text(subExpr))
            }
        }

        // 4. Tags from FilterBar (supports `-excluded` tags!) + `tag:` tokens from search box
        var filterIncludeTags: [String] = []
        var filterExcludeTags: [String] = []
        for rawTag in filter.tags {
            if rawTag.hasPrefix("-"), rawTag.count > 1 {
                filterExcludeTags.append(String(rawTag.dropFirst()).lowercased())
            } else if !rawTag.isEmpty {
                filterIncludeTags.append(rawTag.lowercased())
            }
        }

        if !filterIncludeTags.isEmpty {
            let perTag = filterIncludeTags.map { _ in "(' ' || LOWER(p.tags_text) || ' ') LIKE ? ESCAPE '\\'" }
            let joiner = filter.tagMode == .all ? " AND " : " OR "
            clauses.append("(" + perTag.joined(separator: joiner) + ")")
            for tag in filterIncludeTags {
                bindings.append(.text("% \(Self.escapeLike(tag)) %"))
            }
        }
        for tag in parsed.includeTags {
            clauses.append("(' ' || LOWER(p.tags_text) || ' ') LIKE ? ESCAPE '\\'")
            bindings.append(.text("% \(Self.escapeLike(tag)) %"))
        }
        for tag in filterExcludeTags + parsed.excludeTags {
            clauses.append("(' ' || LOWER(p.tags_text) || ' ') NOT LIKE ? ESCAPE '\\'")
            bindings.append(.text("% \(Self.escapeLike(tag)) %"))
        }

        // 5. Album tokens (`album:"Japan"`, `-album:Archive`)
        for albumName in parsed.includeAlbums {
            clauses.append("""
                EXISTS (
                    SELECT 1 FROM album_photos ap_inc
                    INNER JOIN albums a_inc ON a_inc.id = ap_inc.album_id
                    WHERE ap_inc.photo_id = p.id AND LOWER(a_inc.title) LIKE ? ESCAPE '\\'
                )
            """)
            bindings.append(.text("%\(Self.escapeLike(albumName.lowercased()))%"))
        }
        for albumName in parsed.excludeAlbums {
            clauses.append("""
                NOT EXISTS (
                    SELECT 1 FROM album_photos ap_exc
                    INNER JOIN albums a_exc ON a_exc.id = ap_exc.album_id
                    WHERE ap_exc.photo_id = p.id AND LOWER(a_exc.title) LIKE ? ESCAPE '\\'
                )
            """)
            bindings.append(.text("%\(Self.escapeLike(albumName.lowercased()))%"))
        }

        // 5b. Place tokens (`place:kyoto`, `city:paris`, `country:japan`)
        for place in parsed.includePlaces {
            let pattern = "%\(Self.escapeLike(place.lowercased()))%"
            clauses.append("(LOWER(p.place_name) LIKE ? ESCAPE '\\' OR LOWER(p.place_city) LIKE ? ESCAPE '\\' OR LOWER(p.place_region) LIKE ? ESCAPE '\\' OR LOWER(p.place_country) LIKE ? ESCAPE '\\')")
            bindings.append(contentsOf: [.text(pattern), .text(pattern), .text(pattern), .text(pattern)])
        }
        for place in parsed.excludePlaces {
            let pattern = "%\(Self.escapeLike(place.lowercased()))%"
            clauses.append("NOT (LOWER(p.place_name) LIKE ? ESCAPE '\\' OR LOWER(p.place_city) LIKE ? ESCAPE '\\' OR LOWER(p.place_region) LIKE ? ESCAPE '\\' OR LOWER(p.place_country) LIKE ? ESCAPE '\\')")
            bindings.append(contentsOf: [.text(pattern), .text(pattern), .text(pattern), .text(pattern)])
        }
        for city in parsed.includeCities {
            let pattern = "%\(Self.escapeLike(city.lowercased()))%"
            clauses.append("(LOWER(p.place_city) LIKE ? ESCAPE '\\' OR LOWER(p.place_name) LIKE ? ESCAPE '\\')")
            bindings.append(contentsOf: [.text(pattern), .text(pattern)])
        }
        for city in parsed.excludeCities {
            let pattern = "%\(Self.escapeLike(city.lowercased()))%"
            clauses.append("NOT (LOWER(p.place_city) LIKE ? ESCAPE '\\' OR LOWER(p.place_name) LIKE ? ESCAPE '\\')")
            bindings.append(contentsOf: [.text(pattern), .text(pattern)])
        }
        for country in parsed.includeCountries {
            let pattern = "%\(Self.escapeLike(country.lowercased()))%"
            clauses.append("LOWER(p.place_country) LIKE ? ESCAPE '\\'")
            bindings.append(.text(pattern))
        }
        for country in parsed.excludeCountries {
            let pattern = "%\(Self.escapeLike(country.lowercased()))%"
            clauses.append("LOWER(p.place_country) NOT LIKE ? ESCAPE '\\'")
            bindings.append(.text(pattern))
        }

        // 6. Standard FilterBar facets
        let effectiveMedia = parsed.media ?? filter.media
        switch effectiveMedia {
        case .all: break
        case .photos: clauses.append("p.media = 'photo'")
        case .videos: clauses.append("p.media = 'video'")
        }

        let effectiveGeo: Bool? = parsed.hasGeo ?? {
            switch filter.geo {
            case .any: return nil
            case .tagged: return true
            case .untagged: return false
            }
        }()
        if let effectiveGeo {
            clauses.append("p.has_geo = ?")
            bindings.append(.int(effectiveGeo ? 1 : 0))
        }

        switch filter.privacy {
        case .any: break
        case .publicOnly: clauses.append("p.is_public = 1")
        case .friends: clauses.append("p.is_public = 0 AND p.is_friend = 1 AND p.is_family = 0")
        case .family: clauses.append("p.is_public = 0 AND p.is_friend = 0 AND p.is_family = 1")
        case .friendsAndFamily: clauses.append("p.is_public = 0 AND p.is_friend = 1 AND p.is_family = 1")
        case .privateOnly: clauses.append("p.is_public = 0 AND p.is_friend = 0 AND p.is_family = 0")
        }

        // Date bounds: taken dates are stored as GMT wall-clock timestamps; convert DatePicker local day bounds.
        if let takenFrom = filter.takenFrom {
            let gmtStart = Self.localDayToGMT(takenFrom, endOfDay: false)
            clauses.append("p.date_taken >= ?")
            bindings.append(.double(gmtStart.timeIntervalSince1970))
        }
        if let takenTo = filter.takenTo {
            let gmtEnd = Self.localDayToGMT(takenTo, endOfDay: true)
            clauses.append("p.date_taken <= ?")
            bindings.append(.double(gmtEnd.timeIntervalSince1970))
        }
        if let uploadedFrom = filter.uploadedFrom {
            clauses.append("p.date_uploaded >= ?")
            bindings.append(.double(uploadedFrom.timeIntervalSince1970))
        }
        if let uploadedTo = filter.uploadedTo {
            clauses.append("p.date_uploaded <= ?")
            bindings.append(.double(uploadedTo.endOfDay.timeIntervalSince1970))
        }

        // 7. Structured power-user tokens (hygiene, EXIF, Vision, dimensions, engagement)
        if let hasTags = parsed.hasTags {
            clauses.append(hasTags ? "p.tag_count > 0" : "p.tag_count = 0")
        }
        if let hasTitle = parsed.hasTitle {
            clauses.append(hasTitle ? "LENGTH(TRIM(p.title)) > 0" : "LENGTH(TRIM(p.title)) = 0")
        }
        if let hasDescription = parsed.hasDescription {
            clauses.append(hasDescription ? "LENGTH(TRIM(p.description)) > 0" : "LENGTH(TRIM(p.description)) = 0")
        }
        if let isPublic = parsed.isPublic {
            clauses.append("p.is_public = ?")
            bindings.append(.int(isPublic ? 1 : 0))
        }
        if let isFriend = parsed.isFriend {
            clauses.append("p.is_friend = ?")
            bindings.append(.int(isFriend ? 1 : 0))
        }
        if let isFamily = parsed.isFamily {
            clauses.append("p.is_family = ?")
            bindings.append(.int(isFamily ? 1 : 0))
        }
        if let inAlbum = parsed.inAlbum {
            clauses.append(
                inAlbum
                    ? "EXISTS (SELECT 1 FROM album_photos ap_any WHERE ap_any.photo_id = p.id)"
                    : "NOT EXISTS (SELECT 1 FROM album_photos ap_any WHERE ap_any.photo_id = p.id)"
            )
        }
        if let hasExif = parsed.hasExif {
            clauses.append("p.exif_has = ?")
            bindings.append(.int(hasExif ? 1 : 0))
        }
        if let hasVision = parsed.hasVision {
            clauses.append("p.vision_has = ?")
            bindings.append(.int(hasVision ? 1 : 0))
        }
        if let aspect = parsed.aspect {
            switch aspect {
            case .portrait:
                clauses.append("p.original_width IS NOT NULL AND p.original_height IS NOT NULL AND p.original_height > p.original_width")
            case .landscape:
                clauses.append("p.original_width IS NOT NULL AND p.original_height IS NOT NULL AND p.original_width > p.original_height")
            case .square:
                clauses.append("p.original_width IS NOT NULL AND p.original_height IS NOT NULL AND ABS(p.original_width - p.original_height) <= MAX(p.original_width, p.original_height) * 0.05")
            case .panorama:
                clauses.append("p.original_width IS NOT NULL AND p.original_height IS NOT NULL AND p.original_width >= p.original_height * 2")
            }
        }

        if let camera = parsed.camera {
            clauses.append("LOWER(p.exif_camera) LIKE ? ESCAPE '\\'")
            bindings.append(.text("%\(Self.escapeLike(camera.lowercased()))%"))
        }
        if let lens = parsed.lens {
            clauses.append("LOWER(p.exif_lens) LIKE ? ESCAPE '\\'")
            bindings.append(.text("%\(Self.escapeLike(lens.lowercased()))%"))
        }
        Self.appendNumericClause(parsed.focalLength, column: "p.exif_focal", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.aperture, column: "p.exif_aperture", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.iso, column: "p.exif_iso", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.year, column: "p.date_taken_year", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.views, column: "p.views", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.faves, column: "p.faves", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.comments, column: "p.comments", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.width, column: "p.original_width", clauses: &clauses, bindings: &bindings)
        Self.appendNumericClause(parsed.height, column: "p.original_height", clauses: &clauses, bindings: &bindings)

        let joinSQL = joins.joined(separator: " ")
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        // 8. Total count
        let countSQL = "SELECT COUNT(*) FROM photos p \(joinSQL) \(whereSQL);"
        let countStmt = try prepare(db, countSQL)
        defer { sqlite3_finalize(countStmt) }
        bindAll(countStmt, bindings)
        let total = sqlite3_step(countStmt) == SQLITE_ROW ? Int(sqlite3_column_int64(countStmt, 0)) : 0

        // 9. Ordering
        let orderSQL: String
        switch filter.sort {
        case .dateTakenDesc:
            orderSQL = "ORDER BY (p.date_taken IS NULL), p.date_taken DESC, p.id DESC"
        case .dateTakenAsc:
            orderSQL = "ORDER BY (p.date_taken IS NULL), p.date_taken ASC, p.id ASC"
        case .datePostedDesc:
            orderSQL = "ORDER BY (p.date_uploaded IS NULL), p.date_uploaded DESC, p.id DESC"
        case .datePostedAsc:
            orderSQL = "ORDER BY (p.date_uploaded IS NULL), p.date_uploaded ASC, p.id ASC"
        case .interestingnessDesc:
            orderSQL = "ORDER BY p.faves DESC, p.views DESC, p.date_uploaded DESC"
        case .relevance:
            orderSQL = usedFTS
                ? "ORDER BY bm25(photos_fts, 0.0, 10.0, 4.0, 8.0, 3.0, 3.0, 5.0), p.date_uploaded DESC"
                : "ORDER BY p.date_uploaded DESC"
        case nil:
            if case .album = scope {
                orderSQL = usedFTS
                    ? "ORDER BY bm25(photos_fts, 0.0, 10.0, 4.0, 8.0, 3.0, 3.0, 5.0), ap_scope.position ASC"
                    : "ORDER BY ap_scope.position ASC"
            } else if usedFTS {
                orderSQL = "ORDER BY bm25(photos_fts, 0.0, 10.0, 4.0, 8.0, 3.0, 3.0, 5.0), p.date_uploaded DESC"
            } else {
                orderSQL = "ORDER BY (p.date_uploaded IS NULL), p.date_uploaded DESC, p.id DESC"
            }
        }

        let selectSQL = """
            SELECT \(Self.prefixedPhotoColumns)
            FROM photos p
            \(joinSQL)
            \(whereSQL)
            \(orderSQL)
            LIMIT ? OFFSET ?;
        """
        let selectStmt = try prepare(db, selectSQL)
        defer { sqlite3_finalize(selectStmt) }
        bindAll(selectStmt, bindings + [.int(Int64(limit)), .int(Int64(offset))])

        let decoder = JSONDecoder()
        var photos: [Photo] = []
        photos.reserveCapacity(min(limit, total))
        while sqlite3_step(selectStmt) == SQLITE_ROW {
            photos.append(decodePhoto(from: selectStmt, decoder: decoder))
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return LocalSearchResult(photos: photos, total: total, durationMs: elapsedMs)
    }

    // MARK: - Helpers

    private enum SQLBinding {
        case text(String)
        case int(Int64)
        case double(Double)
    }

    private static let photoColumns = """
        id, owner_id, secret, server, farm, title, description,
        is_public, is_friend, is_family, tags_json,
        views, faves, comments, license, media,
        date_taken, date_uploaded, latitude, longitude,
        original_secret, original_format, original_width, original_height, urls_json
    """

    private static let prefixedPhotoColumns = """
        p.id, p.owner_id, p.secret, p.server, p.farm, p.title, p.description,
        p.is_public, p.is_friend, p.is_family, p.tags_json,
        p.views, p.faves, p.comments, p.license, p.media,
        p.date_taken, p.date_uploaded, p.latitude, p.longitude,
        p.original_secret, p.original_format, p.original_width, p.original_height, p.urls_json
    """

    private static let photoColumnCount: Int32 = 25

    private func decodePhoto(from stmt: OpaquePointer, decoder: JSONDecoder) -> Photo {
        let tagsData = Data(columnText(stmt, 10).utf8)
        let urlsData = Data(columnText(stmt, 24).utf8)
        let tags = (try? decoder.decode([String].self, from: tagsData)) ?? []
        let urls = (try? decoder.decode([String: String].self, from: urlsData)) ?? [:]

        return Photo(
            id: columnText(stmt, 0),
            ownerID: columnText(stmt, 1),
            secret: columnText(stmt, 2),
            server: columnText(stmt, 3),
            farm: Int(sqlite3_column_int64(stmt, 4)),
            title: columnText(stmt, 5),
            description: columnText(stmt, 6),
            isPublic: sqlite3_column_int64(stmt, 7) != 0,
            isFriend: sqlite3_column_int64(stmt, 8) != 0,
            isFamily: sqlite3_column_int64(stmt, 9) != 0,
            tags: tags,
            views: Int(sqlite3_column_int64(stmt, 11)),
            faves: Int(sqlite3_column_int64(stmt, 12)),
            comments: Int(sqlite3_column_int64(stmt, 13)),
            license: columnText(stmt, 14),
            media: columnText(stmt, 15),
            dateTaken: columnOptionalDouble(stmt, 16).map { Date(timeIntervalSince1970: $0) },
            dateUploaded: columnOptionalDouble(stmt, 17).map { Date(timeIntervalSince1970: $0) },
            latitude: columnOptionalDouble(stmt, 18),
            longitude: columnOptionalDouble(stmt, 19),
            originalSecret: columnOptionalText(stmt, 20),
            originalFormat: columnOptionalText(stmt, 21),
            originalWidth: columnOptionalInt(stmt, 22),
            originalHeight: columnOptionalInt(stmt, 23),
            urls: urls
        )
    }

    private static func buildFTSMatchExpression(_ terms: [String]) -> String {
        var parts: [String] = []
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let escaped = trimmed.replacingOccurrences(of: "\"", with: "\"\"")
            if trimmed.contains(where: \.isWhitespace) {
                parts.append("\"\(escaped)\"")
            } else {
                parts.append("\"\(escaped)\"*")
            }
        }
        return parts.joined(separator: " AND ")
    }

    private static func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func appendNumericClause(
        _ filter: NumericFilter?,
        column: String,
        clauses: inout [String],
        bindings: inout [SQLBinding]
    ) {
        guard let filter else { return }
        switch filter {
        case let .equal(v):
            clauses.append("\(column) = ?")
            bindings.append(.double(v))
        case let .greaterThan(v):
            clauses.append("\(column) > ?")
            bindings.append(.double(v))
        case let .greaterOrEqual(v):
            clauses.append("\(column) >= ?")
            bindings.append(.double(v))
        case let .lessThan(v):
            clauses.append("\(column) < ?")
            bindings.append(.double(v))
        case let .lessOrEqual(v):
            clauses.append("\(column) <= ?")
            bindings.append(.double(v))
        case let .range(low, high):
            clauses.append("\(column) BETWEEN ? AND ?")
            bindings.append(.double(low))
            bindings.append(.double(high))
        }
    }

    private static func localDayToGMT(_ date: Date, endOfDay: Bool) -> Date {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        let c = local.dateComponents([.year, .month, .day], from: date)
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        return gmt.date(from: DateComponents(
            timeZone: .gmt,
            year: c.year, month: c.month, day: c.day,
            hour: endOfDay ? 23 : 0,
            minute: endOfDay ? 59 : 0,
            second: endOfDay ? 59 : 0
        )) ?? date
    }

    private static func extractExifFields(_ entries: [ExifEntry]) -> (camera: String, lens: String, focal: Double?, aperture: Double?, iso: Int?) {
        let lookup = Dictionary(entries.map { ($0.tag, $0) }, uniquingKeysWith: { first, _ in first })
        func first(_ tags: [String]) -> String? {
            for tag in tags {
                if let val = lookup[tag]?.displayValue.trimmingCharacters(in: .whitespaces), !val.isEmpty {
                    return val
                }
            }
            return nil
        }
        let make = lookup["Make"]?.displayValue.trimmingCharacters(in: .whitespaces) ?? ""
        let model = lookup["Model"]?.displayValue.trimmingCharacters(in: .whitespaces) ?? ""
        let camera = model.isEmpty ? "" : MetadataAnalyzer.cameraName(make: make, model: model)
        let lens = first(["LensModel", "Lens", "LensType", "LensID", "LensSpec"]) ?? ""
        let focal = first(["FocalLength", "FocalLengthIn35mmFormat"]).flatMap(MetadataAnalyzer.numericValue)
        let aperture = first(["FNumber", "ApertureValue", "MaxApertureValue"])
            .map { $0.replacingOccurrences(of: "f/", with: "", options: .caseInsensitive) }
            .flatMap(MetadataAnalyzer.numericValue)
        let iso = first(["ISO", "ISOSpeedRatings", "ISOSetting", "RecommendedExposureIndex"])
            .flatMap { Int($0.filter(\.isNumber)) }
        return (camera, lens, focal, aperture, iso)
    }

    private func allPhotoIDs(_ db: OpaquePointer) throws -> [String] {
        let stmt = try prepare(db, "SELECT id FROM photos;")
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(columnText(stmt, 0))
        }
        return ids
    }

    // MARK: - Low-level SQLite wrappers

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw LibraryIndexError.sqlite(code: rc, message: msg)
        }
    }

    private func transaction(_ db: OpaquePointer, _ work: () throws -> Void) throws {
        try exec(db, "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try work()
            try exec(db, "COMMIT;")
        } catch {
            try? exec(db, "ROLLBACK;")
            throw error
        }
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw LibraryIndexError.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func stepDone(_ db: OpaquePointer, _ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw LibraryIndexError.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private func querySingleInt(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private func bindAll(_ stmt: OpaquePointer, _ bindings: [SQLBinding]) {
        for (i, binding) in bindings.enumerated() {
            let idx = Int32(i + 1)
            switch binding {
            case let .text(s): bindText(stmt, idx, s)
            case let .int(v): sqlite3_bind_int64(stmt, idx, v)
            case let .double(v): sqlite3_bind_double(stmt, idx, v)
            }
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        value.withCString { ptr in
            _ = sqlite3_bind_text(stmt, idx, ptr, -1, Self.transient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value { bindText(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, _ idx: Int32, _ value: Double?) {
        if let value { sqlite3_bind_double(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, _ idx: Int32, _ value: Int?) {
        if let value { sqlite3_bind_int64(stmt, idx, Int64(value)) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private func columnOptionalText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : columnText(stmt, idx)
    }

    private func columnOptionalDouble(_ stmt: OpaquePointer, _ idx: Int32) -> Double? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, idx)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, _ idx: Int32) -> Int? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, idx))
    }
}
