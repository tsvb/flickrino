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
    /// Albums whose photo list changed on Flickr but could not be read yet, so the saved one may be wrong.
    public var staleAlbumCount: Int = 0
    public var databaseBytes: Int64 = 0
    public var lastSyncHadChanges: Bool = true

    /// Photos alone don't count until a sync has claimed the index for an account: one saved along with
    /// its AI results must not pass for the library.
    public var isPopulated: Bool { (photoCount > 0 && userID != nil) || lastFullSync != nil }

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

/// Lightweight map projection of a geotagged photo avoiding full `Photo` JSON decoding.
public struct MapPin: Identifiable, Hashable, Sendable {
    public let id: String
    public var title: String
    public var latitude: Double
    public var longitude: Double
    public var dateTaken: Date?
    public var secret: String
    public var server: String
    public var thumbnailURL: String?

    public init(
        id: String,
        title: String,
        latitude: Double,
        longitude: Double,
        dateTaken: Date? = nil,
        secret: String = "",
        server: String = "",
        thumbnailURL: String? = nil
    ) {
        self.id = id
        self.title = title
        self.latitude = latitude
        self.longitude = longitude
        self.dateTaken = dateTaken
        self.secret = secret
        self.server = server
        self.thumbnailURL = thumbnailURL
    }

    public var coordinate: GeoCoordinate {
        GeoCoordinate(latitude: latitude, longitude: longitude)
    }

    public var resolvedThumbnailURL: URL? {
        if let thumbnailURL, let url = URL(string: thumbnailURL) {
            return url
        }
        guard !server.isEmpty, !secret.isEmpty else { return nil }
        return URL(string: "https://live.staticflickr.com/\(server)/\(id)_\(secret)_q.jpg")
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
        [ParsedSearchQuery.exactToken("city", city), ParsedSearchQuery.exactToken("country", country)]
            .compactMap(\.self)
            .joined(separator: " ")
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
        case .sqlite where isDamage:
            return "The library index on this Mac is damaged. Sync again to rebuild it from Flickr."
        case let .sqlite(code, message):
            return "Local index error (\(code)): \(message)"
        }
    }

    /// The file itself is broken, as opposed to locked, full, or unreadable for now.
    var isDamage: Bool {
        switch self {
        case let .sqlite(code, _): return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF)
        }
    }
}

/// Zero-dependency SQLite + FTS5 local catalog of the user's Flickr library.
///
/// Mirrors photo metadata, album memberships, normalized tags, EXIF fields, and Vision analyses so
/// searching, sorting, and filtering run in milliseconds across the entire library — even
/// in Albums and "Not in an album", where Flickr's API drops most filter parameters.
public actor LibraryIndex {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let schemaVersion: Int32 = 8
    private static let inClauseChunkSize = 500

    private static let gmtCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        return cal
    }()

    private static let localGregorianCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }()

    private static let deleteFTSSQL = "DELETE FROM photos_fts WHERE rowid = (SELECT rowid FROM photos WHERE id = ?);"
    private static let visionSearchText = """
        trim(vision_summary || ' ' || vision_title || ' ' || vision_quality || ' ' || vision_notes || ' ' || vision_tags_json || ' ' || vision_subjects_json)
    """
    private static let insertFTSSQL = """
        INSERT INTO photos_fts (rowid, title, description, tags, exif_camera, exif_lens, vision_text)
        SELECT rowid, title, description, tags_text, exif_camera, exif_lens, \(visionSearchText)
        FROM photos WHERE id = ?;
    """

    private final class ConnectionBox: @unchecked Sendable {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close_v2(handle) }
    }

    private let fileURL: URL?
    private var connectionBox: ConnectionBox?
    /// Set when SQLite finds damage, so the next use starts a new file.
    private var isDamaged = false {
        didSet { if isDamaged, !oldValue { damageHandler?() } }
    }
    private var damageHandler: (@Sendable () -> Void)?
    /// Counts the times a damaged file was replaced, so that sync notices if what it stored is gone.
    private(set) var fileRevision = 0

    // Sync replaces album data with replies that may be older than a change the app saved meanwhile.
    // These count the app's own changes, so sync can tell and ask again.
    private(set) var albumListRevision = 0
    private var membershipRevisions: [String: Int] = [:]
    /// When photos were deleted, so that a reply requested earlier can't bring them back.
    private var deletionTimes: [String: Date] = [:]

    /// Directory containing the backing SQLite file, or `nil` for in-memory databases.
    internal nonisolated var databaseDirectoryURL: URL? {
        fileURL?.deletingLastPathComponent()
    }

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
        if !isDamaged {
            if let connectionBox { return connectionBox.handle }
            do {
                return try openConnection()
            } catch let error as LibraryIndexError where error.isDamage && fileURL != nil {}
        }
        return try replaceDamagedFile()
    }

    private func openConnection() throws -> OpaquePointer {
        let path: String
        if let fileURL {
            try SecureFileIO.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                _ = SecureFileIO.createPrivateFile(at: fileURL)
            }
            path = fileURL.path
        } else {
            path = ":memory:"
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "failed to open SQLite"
            if let handle { sqlite3_close_v2(handle) }
            throw LibraryIndexError.sqlite(code: rc, message: message)
        }
        let box = ConnectionBox(handle)
        try registerFunctions(handle)
        try configureAndMigrate(handle)
        enforceDatabasePermissions()
        connectionBox = box
        return handle
    }

    // MARK: - Damaged Files

    private static let damagedCopyKey = "damaged_copy"
    private static let companionSuffixes = ["-wal", "-shm", ""]

    /// Moves a damaged index out of the way instead of deleting it: AI results in it cost money and
    /// may still be recoverable.
    private func replaceDamagedFile() throws -> OpaquePointer {
        connectionBox = nil
        guard let fileURL else { return try openConnection() }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = damagedCopyPrefix(for: fileURL) + formatter.string(from: Date())
        let folder = fileURL.deletingLastPathComponent()
        var name = "\(base).sqlite"
        var attempt = 1
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            attempt += 1
            name = "\(base)-\(attempt).sqlite"
        }

        // The log goes first: SQLite would replay one left behind into the new file.
        for suffix in Self.companionSuffixes {
            let source = URL(fileURLWithPath: fileURL.path + suffix)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            try FileManager.default.moveItem(at: source, to: folder.appendingPathComponent(name + suffix))
        }
        fileRevision += 1
        let salvaged = Self.salvageAnalyses(from: folder.appendingPathComponent(name))
        _ = try openConnection()
        isDamaged = false
        try setMetaValue(name, for: Self.damagedCopyKey)
        if let salvaged {
            // Not `user_id`, which would make these few photos pass for the library.
            try setMetaValue(salvaged.userID, for: Self.salvagedUserKey)
            try saveVisionResults(salvaged.results)
        }
        return try connection()
    }

    static let salvagedUserKey = "salvaged_user_id"

    /// Reads the AI results that a damaged file still gives up. Damage usually affects a few pages, so
    /// this reads from the start until it hits some, and then from the end.
    private static func salvageAnalyses(from url: URL) -> (userID: String, results: [VisionResult])? {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard let handle else { return nil }
        let box = ConnectionBox(handle)
        guard rc == SQLITE_OK else { return nil }

        return withExtendedLifetime(box) {
            /// Returns whether every row could be read.
            func read(_ sql: String, row: (OpaquePointer) -> Void) -> Bool {
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
                while true {
                    switch sqlite3_step(stmt) {
                    case SQLITE_ROW: row(stmt)
                    case SQLITE_DONE: return true
                    default: return false
                    }
                }
            }

            // Without the account they belong to, they could end up in someone else's library.
            var userID = ""
            var version: Int64 = 0
            _ = read("SELECT value FROM sync_meta WHERE key = 'user_id';") { userID = columnText($0, 0) }
            _ = read("PRAGMA user_version;") { version = sqlite3_column_int64($0, 0) }
            guard !userID.isEmpty else { return nil }

            var columns = "\(photoColumns), \(visionColumns)"
            if version < 7 { columns = columns.replacingOccurrences(of: "date_taken_granularity", with: "0") }
            if version < 8 { columns = columns.replacingOccurrences(of: "date_taken_unknown", with: "0") }
            let decoder = JSONDecoder()
            var results: [String: VisionResult] = [:]
            for order in ["ASC", "DESC"] {
                let isComplete = read("SELECT \(columns) FROM photos NOT INDEXED WHERE vision_has = 1 ORDER BY rowid \(order);") {
                    let result = decodeAnalysis(from: $0, decoder: decoder)
                    if !result.photo.id.isEmpty { results[result.photo.id] = result }
                }
                if isComplete { break }
            }
            return (userID, Array(results.values))
        }
    }

    /// Runs `handler` when damage is found, so that the app can refill the index without waiting for
    /// the next sync.
    public func setDamageHandler(_ handler: @escaping @Sendable () -> Void) {
        damageHandler = handler
        if isDamaged { handler() }
    }

    private func damagedCopyPrefix(for fileURL: URL) -> String {
        fileURL.deletingPathExtension().lastPathComponent + "-damaged-"
    }

    /// Where the previous index was moved when it turned out to be damaged. Answers once per
    /// incident, surviving a relaunch, so the app can tell the user after the rebuild.
    public func takeDamagedCopyURL() throws -> URL? {
        guard let fileURL, let name = try metaValue(for: Self.damagedCopyKey) else { return nil }
        try setMetaValue(nil, for: Self.damagedCopyKey)
        return fileURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    private func removeDamagedCopies() throws {
        guard let fileURL else { return }
        let folder = fileURL.deletingLastPathComponent()
        let prefix = damagedCopyPrefix(for: fileURL)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasPrefix(prefix) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func enforceDatabasePermissions() {
        guard let fileURL else { return }
        let basePath = fileURL.path
        SecureFileIO.enforcePrivateFilePermissions(fileURL)
        SecureFileIO.enforcePrivateFilePermissions(URL(fileURLWithPath: basePath + "-wal"))
        SecureFileIO.enforcePrivateFilePermissions(URL(fileURLWithPath: basePath + "-shm"))
    }

    /// Drops case and accents for `LIKE`, as the full-text index does ("École" vs. "ecole").
    private static func foldCase(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).precomposedStringWithCanonicalMapping
    }

    private func registerFunctions(_ db: OpaquePointer) throws {
        let flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS
        try check(db, sqlite3_create_function_v2(db, "fold_case", 1, flags, nil, { context, _, arguments in
            LibraryIndex.returnMapped(context, arguments, LibraryIndex.foldCase) { bytes in
                bytes.allSatisfy { $0 < 0x80 }
            }
        }, nil, nil, nil))
        try check(db, sqlite3_create_function_v2(db, "normalized_tag", 1, flags, nil, { context, _, arguments in
            LibraryIndex.returnMapped(context, arguments, BulkMetadata.normalizedTag) { _ in false }
        }, nil, nil, nil))
    }

    private func check(_ db: OpaquePointer, _ rc: Int32) throws {
        guard rc == SQLITE_OK else {
            throw LibraryIndexError.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Returns `transform` of an SQL function's text argument, or the argument itself when `isUnchanged`.
    private static func returnMapped(
        _ context: OpaquePointer?,
        _ arguments: UnsafeMutablePointer<OpaquePointer?>?,
        _ transform: (String) -> String,
        isUnchanged: (UnsafeBufferPointer<UInt8>) -> Bool
    ) {
        guard let value = arguments?[0], let text = sqlite3_value_text(value) else {
            sqlite3_result_null(context)
            return
        }
        let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_value_bytes(value)))
        if isUnchanged(bytes) {
            sqlite3_result_value(context, value)
            return
        }
        var mapped = transform(String(decoding: bytes, as: UTF8.self))
        mapped.withUTF8 { buffer in
            buffer.withMemoryRebound(to: CChar.self) {
                sqlite3_result_text(context, $0.baseAddress, Int32(clamping: $0.count), transient)
            }
        }
    }

    private func configureAndMigrate(_ db: OpaquePointer) throws {
        try exec(db, """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;
            PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -16000;
            PRAGMA busy_timeout = 5000;
            PRAGMA secure_delete = ON;
            PRAGMA trusted_schema = OFF;
        """)

        let currentVersion = try querySingleInt(db, "PRAGMA user_version;")
        guard currentVersion < Self.schemaVersion else { return }

        if currentVersion < 1 {
            try transaction(db) {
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
        }

        if currentVersion < 2 {
            try transaction(db) {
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
        }

        if currentVersion < 3 {
            try transaction(db) {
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

        if currentVersion < 4 {
            try transaction(db) {
                try exec(db, """
                    ALTER TABLE photos ADD COLUMN title_norm TEXT NOT NULL DEFAULT '';
                    ALTER TABLE photos ADD COLUMN exif_checked INTEGER NOT NULL DEFAULT 0;
                    UPDATE photos SET exif_checked = 1 WHERE exif_has = 1;

                    CREATE TABLE IF NOT EXISTS photo_tags (
                        tag_lower TEXT NOT NULL,
                        tag_raw TEXT NOT NULL,
                        photo_id TEXT NOT NULL,
                        PRIMARY KEY (tag_lower, photo_id)
                    );
                    CREATE INDEX IF NOT EXISTS idx_photo_tags_photo ON photo_tags(photo_id);

                    CREATE TABLE IF NOT EXISTS photo_exif (
                        photo_id TEXT PRIMARY KEY,
                        entries_json TEXT NOT NULL DEFAULT '[]',
                        updated_at REAL NOT NULL DEFAULT 0
                    );

                    DROP TABLE IF EXISTS photos_fts;
                    CREATE VIRTUAL TABLE photos_fts USING fts5(
                        title,
                        description,
                        tags,
                        exif_camera,
                        exif_lens,
                        vision_text,
                        tokenize='unicode61 remove_diacritics 2',
                        prefix='2 3'
                    );

                    INSERT INTO photos_fts (rowid, title, description, tags, exif_camera, exif_lens, vision_text)
                    SELECT rowid, title, description, tags_text, exif_camera, exif_lens,
                           trim(vision_summary || ' ' || vision_title || ' ' || vision_quality || ' ' || vision_notes || ' ' || vision_tags_json || ' ' || vision_subjects_json)
                    FROM photos;

                    CREATE INDEX IF NOT EXISTS idx_photos_title_norm ON photos(title_norm);
                    CREATE INDEX IF NOT EXISTS idx_photos_uploaded_id ON photos(date_uploaded DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_photos_taken_id ON photos(date_taken DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_photos_interest ON photos(faves DESC, views DESC, date_uploaded DESC);
                    CREATE INDEX IF NOT EXISTS idx_photos_exif_has ON photos(id) WHERE exif_has = 1;
                    CREATE INDEX IF NOT EXISTS idx_photos_vision_has ON photos(id) WHERE vision_has = 1;
                """)

                // Backfill `title_norm` and normalized `photo_tags` for existing rows.
                let selectStmt = try prepare(db, "SELECT id, title, tags_json FROM photos;")
                defer { sqlite3_finalize(selectStmt) }

                let updateTitleNorm = try prepare(db, "UPDATE photos SET title_norm = ? WHERE id = ?;")
                defer { sqlite3_finalize(updateTitleNorm) }

                let insertTag = try prepare(db, "INSERT OR IGNORE INTO photo_tags (tag_lower, tag_raw, photo_id) VALUES (?, ?, ?);")
                defer { sqlite3_finalize(insertTag) }

                let decoder = JSONDecoder()
                while try stepOptionalRow(db, selectStmt) {
                    let photoID = columnText(selectStmt, 0)
                    let title = columnText(selectStmt, 1)
                    let tagsJSON = columnText(selectStmt, 2)

                    let norm = DuplicateFinder.normalizeTitle(title)
                    if !norm.isEmpty {
                        sqlite3_reset(updateTitleNorm)
                        sqlite3_clear_bindings(updateTitleNorm)
                        bindText(updateTitleNorm, 1, norm)
                        bindText(updateTitleNorm, 2, photoID)
                        try stepDone(db, updateTitleNorm)
                    }

                    if tagsJSON.count > 2,
                       let tags = try? decoder.decode([String].self, from: Data(tagsJSON.utf8)) {
                        for rawTag in tags {
                            let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            sqlite3_reset(insertTag)
                            sqlite3_clear_bindings(insertTag)
                            bindText(insertTag, 1, trimmed.lowercased())
                            bindText(insertTag, 2, trimmed)
                            bindText(insertTag, 3, photoID)
                            try stepDone(db, insertTag)
                        }
                    }
                }

                try exec(db, "PRAGMA user_version = 4;")
            }
        }

        // Single-column indexes on low-cardinality flags made the planner sort most of the library
        // for every page. Pairing each flag with the sort key lets it stop after one page.
        if currentVersion < 5 {
            try transaction(db) {
                try exec(db, """
                    DROP INDEX IF EXISTS idx_photos_geo;
                    DROP INDEX IF EXISTS idx_photos_public;
                    DROP INDEX IF EXISTS idx_photos_media;
                    DROP INDEX IF EXISTS idx_photos_taken;
                    DROP INDEX IF EXISTS idx_photos_uploaded;
                    CREATE INDEX IF NOT EXISTS idx_photos_media_uploaded ON photos(media, date_uploaded DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_photos_public_uploaded ON photos(is_public, date_uploaded DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_photos_geo_uploaded ON photos(has_geo, date_uploaded DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_photos_geo_taken ON photos(has_geo, date_taken DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_photo_tags_raw ON photo_tags(tag_raw);
                    PRAGMA user_version = 5;
                """)
            }
        }

        // Tags are compared in Flickr's normalized form: "New York" typed here comes back as "newyork".
        if currentVersion < 6 {
            try transaction(db) {
                try exec(db, """
                    UPDATE OR REPLACE photo_tags SET tag_lower = normalized_tag(tag_raw)
                    WHERE tag_lower != normalized_tag(tag_raw);
                    PRAGMA user_version = 6;
                """)
            }
        }

        // Fingerprints start over because some may show Flickr's "photo unavailable" picture or a
        // version of the photo that has since been replaced.
        if currentVersion < 7 {
            try transaction(db) {
                try exec(db, """
                    ALTER TABLE photos ADD COLUMN date_taken_granularity INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE albums ADD COLUMN date_update REAL;
                    ALTER TABLE albums ADD COLUMN members_date_update REAL;
                    ALTER TABLE albums ADD COLUMN members_checked_at REAL NOT NULL DEFAULT 0;
                    ALTER TABLE albums ADD COLUMN members_stale INTEGER NOT NULL DEFAULT 0;
                    DELETE FROM photo_embeddings;
                    -- The next sync reads everything again, to learn how exact each capture date is.
                    DELETE FROM sync_meta WHERE key = 'last_full_sync';
                    PRAGMA user_version = 7;
                """)
            }
        }

        if currentVersion < 8 {
            try transaction(db) {
                try exec(db, """
                    ALTER TABLE photos ADD COLUMN date_taken_unknown INTEGER NOT NULL DEFAULT 0;
                    -- The next sync reads everything again, to learn which capture dates are only upload times.
                    DELETE FROM sync_meta WHERE key = 'last_full_sync';
                    PRAGMA user_version = 8;
                """)
            }
        }
    }

    // MARK: - Metadata & Stats

    public func metaValue(for key: String) throws -> String? {
        let db = try connection()
        let stmt = try prepare(db, "SELECT value FROM sync_meta WHERE key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard try stepOptionalRow(db, stmt) else { return nil }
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

    /// Records something that is true only of the file that `fileRevision` was read for. Throws as
    /// damage if that file has been replaced since.
    func setMetaValue(_ value: String?, for key: String, ifFileIs revision: Int) throws {
        _ = try connection()
        guard revision == fileRevision else {
            throw LibraryIndexError.sqlite(code: SQLITE_CORRUPT, message: "The index was replaced.")
        }
        try setMetaValue(value, for: key)
    }

    public func stats() throws -> IndexStats {
        let db = try connection()
        var s = IndexStats()

        let photoStatsStmt = try prepare(db, """
            SELECT
                COUNT(*),
                COALESCE(SUM(CASE WHEN has_geo = 1 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN has_geo = 1 AND (place_name != '' OR place_city != '' OR place_country != '') THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN exif_has = 1 THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN vision_has = 1 THEN 1 ELSE 0 END), 0)
            FROM photos;
        """)
        defer { sqlite3_finalize(photoStatsStmt) }
        if try stepOptionalRow(db, photoStatsStmt) {
            s.photoCount = Int(sqlite3_column_int64(photoStatsStmt, 0))
            s.geotaggedCount = Int(sqlite3_column_int64(photoStatsStmt, 1))
            s.placeIndexedCount = Int(sqlite3_column_int64(photoStatsStmt, 2))
            s.exifIndexedCount = Int(sqlite3_column_int64(photoStatsStmt, 3))
            s.visionIndexedCount = Int(sqlite3_column_int64(photoStatsStmt, 4))
        }

        let auxStmt = try prepare(db, """
            SELECT (SELECT COUNT(*) FROM albums), (SELECT COUNT(*) FROM photo_embeddings),
                   (SELECT COUNT(*) FROM albums WHERE members_stale = 1);
        """)
        defer { sqlite3_finalize(auxStmt) }
        if try stepOptionalRow(db, auxStmt) {
            s.albumCount = Int(sqlite3_column_int64(auxStmt, 0))
            s.embeddingIndexedCount = Int(sqlite3_column_int64(auxStmt, 1))
            s.staleAlbumCount = Int(sqlite3_column_int64(auxStmt, 2))
        }

        let metaStmt = try prepare(db, """
            SELECT key, value FROM sync_meta
            WHERE key IN ('user_id', 'last_full_sync', 'last_incremental_sync');
        """)
        defer { sqlite3_finalize(metaStmt) }
        while try stepOptionalRow(db, metaStmt) {
            let key = columnText(metaStmt, 0)
            let value = columnText(metaStmt, 1)
            switch key {
            case "user_id":
                s.userID = value
            case "last_full_sync":
                if let ts = Double(value), ts.isFinite {
                    s.lastFullSync = Date(timeIntervalSince1970: ts)
                }
            case "last_incremental_sync":
                if let ts = Double(value), ts.isFinite {
                    s.lastIncrementalSync = Date(timeIntervalSince1970: ts)
                }
            default:
                break
            }
        }

        if let fileURL {
            let fm = FileManager.default
            var totalBytes: Int64 = 0
            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? Int64 {
                totalBytes += size
            }
            if let walAttrs = try? fm.attributesOfItem(atPath: fileURL.path + "-wal"),
               let walSize = walAttrs[.size] as? Int64 {
                totalBytes += walSize
            }
            s.databaseBytes = totalBytes
        }
        return s
    }

    /// Removes everything, including damaged copies that were set aside. When SQLite can't do it,
    /// the files are deleted instead, because signing out must not leave private data behind.
    public func clear() throws {
        do {
            try deleteAllRows()
            if isDamaged { try deleteFiles() }
        } catch {
            guard fileURL != nil else { throw error }
            try deleteFiles()
        }
        try removeDamagedCopies()
    }

    private func deleteFiles() throws {
        connectionBox = nil
        isDamaged = false
        guard let fileURL else { return }
        for suffix in Self.companionSuffixes where FileManager.default.fileExists(atPath: fileURL.path + suffix) {
            try FileManager.default.removeItem(atPath: fileURL.path + suffix)
        }
    }

    private func deleteAllRows() throws {
        let db = try connection()
        try transaction(db) {
            try exec(db, """
                DELETE FROM album_photos;
                DELETE FROM albums;
                DELETE FROM photo_embeddings;
                DELETE FROM photo_tags;
                DELETE FROM photo_exif;
                DELETE FROM photos;
                DELETE FROM photos_fts;
                DELETE FROM sync_meta;
            """)
        }
        try? exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        try? exec(db, "VACUUM;")
        try? exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        enforceDatabasePermissions()
    }

    /// Runs SQLite's query planner statistics maintenance after large bulk imports.
    public func optimize() throws {
        let db = try connection()
        try exec(db, "PRAGMA optimize;")
    }

    // MARK: - Point Lookups & Field-Level Write-Through Mutations

    /// Single indexed primary-key lookup for a photo by ID.
    public func photo(id: String) throws -> Photo? {
        let db = try connection()
        let stmt = try prepare(db, "SELECT \(Self.photoColumns) FROM photos WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard try stepOptionalRow(db, stmt) else { return nil }
        return decodePhoto(from: stmt, decoder: JSONDecoder())
    }

    /// Field-level update for title & description (updates `title_norm` and `photos_fts` without clobbering other columns).
    public func updatePhotoMeta(photoID: String, title: String, description: String) throws {
        let db = try connection()
        let now = Date().timeIntervalSince1970
        let titleNorm = DuplicateFinder.normalizeTitle(title)
        try transaction(db) {
            let stmt = try prepare(db, """
                UPDATE photos
                SET title = ?, title_norm = ?, description = ?, updated_at = ?
                WHERE id = ?;
            """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, title)
            bindText(stmt, 2, titleNorm)
            bindText(stmt, 3, description)
            sqlite3_bind_double(stmt, 4, now)
            bindText(stmt, 5, photoID)
            try stepDone(db, stmt)

            if sqlite3_changes(db) > 0 {
                try refreshFTS(db, photoID: photoID)
            }
        }
    }

    /// Field-level update for tags (keeps `photos`, `photo_tags`, and `photos_fts` in sync atomically).
    public func updatePhotoTags(photoID: String, tags: [String]) throws {
        let db = try connection()
        let now = Date().timeIntervalSince1970
        let encoder = JSONEncoder()
        let tagsJSON = (try? encoder.encode(tags)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let tagsText = tags.joined(separator: " ")

        try transaction(db) {
            let stmt = try prepare(db, """
                UPDATE photos
                SET tags_json = ?, tags_text = ?, tag_count = ?, updated_at = ?
                WHERE id = ?;
            """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tagsJSON)
            bindText(stmt, 2, tagsText)
            sqlite3_bind_int64(stmt, 3, Int64(tags.count))
            sqlite3_bind_double(stmt, 4, now)
            bindText(stmt, 5, photoID)
            try stepDone(db, stmt)

            if sqlite3_changes(db) > 0 {
                let delTags = try prepare(db, "DELETE FROM photo_tags WHERE photo_id = ?;")
                defer { sqlite3_finalize(delTags) }
                bindText(delTags, 1, photoID)
                try stepDone(db, delTags)

                if !tags.isEmpty {
                    let insTag = try prepare(db, "INSERT OR IGNORE INTO photo_tags (tag_lower, tag_raw, photo_id) VALUES (?, ?, ?);")
                    defer { sqlite3_finalize(insTag) }
                    for rawTag in tags {
                        let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        sqlite3_reset(insTag)
                        sqlite3_clear_bindings(insTag)
                        bindText(insTag, 1, BulkMetadata.normalizedTag(trimmed))
                        bindText(insTag, 2, trimmed)
                        bindText(insTag, 3, photoID)
                        try stepDone(db, insTag)
                    }
                }

                try refreshFTS(db, photoID: photoID)
            }
        }
    }

    /// Field-level update for visibility flags without touching other columns.
    public func updatePhotoVisibility(photoID: String, isPublic: Bool, isFriend: Bool, isFamily: Bool) throws {
        let db = try connection()
        let now = Date().timeIntervalSince1970
        let stmt = try prepare(db, """
            UPDATE photos
            SET is_public = ?, is_friend = ?, is_family = ?, updated_at = ?
            WHERE id = ?;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, isPublic ? 1 : 0)
        sqlite3_bind_int64(stmt, 2, isFriend ? 1 : 0)
        sqlite3_bind_int64(stmt, 3, isFamily ? 1 : 0)
        sqlite3_bind_double(stmt, 4, now)
        bindText(stmt, 5, photoID)
        try stepDone(db, stmt)
    }

    /// Field-level update for capture and/or upload dates. Non-nil dates are updated while `nil`
    /// arguments preserve the existing stored timestamp.
    public func updatePhotoDates(
        photoID: String,
        dateTaken: Date? = nil,
        dateTakenGranularity: Int? = nil,
        dateUploaded: Date? = nil
    ) throws {
        guard dateTaken != nil || dateUploaded != nil else { return }
        let db = try connection()
        let now = Date().timeIntervalSince1970
        let takenYear = dateTaken.map { Self.gmtCalendar.component(.year, from: $0) }
        let stmt = try prepare(db, """
            UPDATE photos
            SET date_taken = COALESCE(?, date_taken),
                date_taken_year = COALESCE(?, date_taken_year),
                date_uploaded = COALESCE(?, date_uploaded),
                updated_at = ?,
                date_taken_granularity = COALESCE(?, date_taken_granularity),
                date_taken_unknown = CASE WHEN ?1 IS NULL THEN date_taken_unknown ELSE 0 END
            WHERE id = ?;
        """)
        defer { sqlite3_finalize(stmt) }
        bindOptionalDouble(stmt, 1, dateTaken?.timeIntervalSince1970)
        bindOptionalInt(stmt, 2, takenYear)
        bindOptionalDouble(stmt, 3, dateUploaded?.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 4, now)
        bindOptionalInt(stmt, 5, dateTakenGranularity)
        bindText(stmt, 6, photoID)
        try stepDone(db, stmt)
    }

    /// Field-level update for geographic coordinates, invalidating stale reverse-geocoded place names
    /// when location is removed or moved more than ~500m.
    public func updatePhotoLocation(photoID: String, latitude: Double?, longitude: Double?) throws {
        let db = try connection()
        let now = Date().timeIntervalSince1970
        let validLat: Double?
        let validLon: Double?
        let hasGeo: Int64
        if let latitude, let longitude, NumericGuards.isValidCoordinate(latitude: latitude, longitude: longitude) {
            validLat = latitude
            validLon = longitude
            hasGeo = 1
        } else {
            validLat = nil
            validLon = nil
            hasGeo = 0
        }

        let stmt = try prepare(db, """
            UPDATE photos
            SET latitude = ?,
                longitude = ?,
                has_geo = ?,
                place_name = CASE
                    WHEN ? = 0 THEN ''
                    WHEN latitude IS NULL OR longitude IS NULL THEN place_name
                    WHEN ABS(latitude - ?) > 0.005 OR ABS(longitude - ?) > 0.005 THEN ''
                    ELSE place_name
                END,
                place_city = CASE
                    WHEN ? = 0 THEN ''
                    WHEN latitude IS NULL OR longitude IS NULL THEN place_city
                    WHEN ABS(latitude - ?) > 0.005 OR ABS(longitude - ?) > 0.005 THEN ''
                    ELSE place_city
                END,
                place_region = CASE
                    WHEN ? = 0 THEN ''
                    WHEN latitude IS NULL OR longitude IS NULL THEN place_region
                    WHEN ABS(latitude - ?) > 0.005 OR ABS(longitude - ?) > 0.005 THEN ''
                    ELSE place_region
                END,
                place_country = CASE
                    WHEN ? = 0 THEN ''
                    WHEN latitude IS NULL OR longitude IS NULL THEN place_country
                    WHEN ABS(latitude - ?) > 0.005 OR ABS(longitude - ?) > 0.005 THEN ''
                    ELSE place_country
                END,
                updated_at = ?
            WHERE id = ?;
        """)
        defer { sqlite3_finalize(stmt) }

        bindOptionalDouble(stmt, 1, validLat)
        bindOptionalDouble(stmt, 2, validLon)
        sqlite3_bind_int64(stmt, 3, hasGeo)
        // place_name CASE
        sqlite3_bind_int64(stmt, 4, hasGeo)
        bindOptionalDouble(stmt, 5, validLat)
        bindOptionalDouble(stmt, 6, validLon)
        // place_city CASE
        sqlite3_bind_int64(stmt, 7, hasGeo)
        bindOptionalDouble(stmt, 8, validLat)
        bindOptionalDouble(stmt, 9, validLon)
        // place_region CASE
        sqlite3_bind_int64(stmt, 10, hasGeo)
        bindOptionalDouble(stmt, 11, validLat)
        bindOptionalDouble(stmt, 12, validLon)
        // place_country CASE
        sqlite3_bind_int64(stmt, 13, hasGeo)
        bindOptionalDouble(stmt, 14, validLat)
        bindOptionalDouble(stmt, 15, validLon)
        sqlite3_bind_double(stmt, 16, now)
        bindText(stmt, 17, photoID)
        try stepDone(db, stmt)
    }

    /// Field-level update for photo license ID.
    public func updatePhotoLicense(photoID: String, license: String) throws {
        let db = try connection()
        let now = Date().timeIntervalSince1970
        let stmt = try prepare(db, "UPDATE photos SET license = ?, updated_at = ? WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, license)
        sqlite3_bind_double(stmt, 2, now)
        bindText(stmt, 3, photoID)
        try stepDone(db, stmt)
    }

    // MARK: - Upserts & Bulk Mutations

    /// Inserts or updates a batch of photos inside one transaction, preserving any
    /// previously indexed EXIF and AI Vision columns for existing photo IDs.
    /// - Parameter requestedAt: when Flickr was asked for `photos`. Rows changed since then are left
    ///   alone, because the reply may predate an edit made in the app. Leave `nil` for the edit itself.
    public func upsertPhotos(_ photos: [Photo], requestedAt: Date? = nil) throws {
        guard !photos.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            try writePhotos(db, photos, updatedAt: Date(), requestedAt: requestedAt)
        }
    }

    /// Must run inside a transaction.
    private func writePhotos(_ db: OpaquePointer, _ photos: [Photo], updatedAt: Date, requestedAt: Date?) throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let upsertSQL = """
            INSERT INTO photos (
                id, owner_id, secret, server, farm, title, title_norm, description,
                is_public, is_friend, is_family,
                tags_json, tags_text, tag_count,
                views, faves, comments, license, media,
                date_taken, date_taken_year, date_uploaded,
                latitude, longitude, has_geo,
                original_secret, original_format, original_width, original_height,
                urls_json, updated_at, date_taken_granularity, date_taken_unknown
            ) VALUES (
                ?, ?, ?, ?, ?, ?, ?, ?,
                ?, ?, ?,
                ?, ?, ?,
                ?, ?, ?, ?, ?,
                ?, ?, ?,
                ?, ?, ?,
                ?, ?, ?, ?,
                ?, ?, ?, ?
            )
            ON CONFLICT(id) DO UPDATE SET
                owner_id = excluded.owner_id,
                secret = excluded.secret,
                server = excluded.server,
                farm = excluded.farm,
                title = excluded.title,
                title_norm = excluded.title_norm,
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
                updated_at = excluded.updated_at,
                date_taken_granularity = excluded.date_taken_granularity,
                date_taken_unknown = excluded.date_taken_unknown
            -- A time in the future means the Mac's clock was wrong, not that the row is newer.
            WHERE ?34 IS NULL OR photos.updated_at <= ?34 OR photos.updated_at > excluded.updated_at;
        """
        let stmt = try prepare(db, upsertSQL)
        defer { sqlite3_finalize(stmt) }

        // Most photos in a sync have not changed, or only their counts have. Comparing them with what is
        // stored, search text and tags included, is much faster than writing it all again.
        let stored = try prepare(db, """
            SELECT \(Self.photoColumns), title_norm, tags_text, rowid, exif_camera, exif_lens, \(Self.visionSearchText),
                   date_taken_year, has_geo, tag_count
            FROM photos WHERE id = ?;
        """)
        defer { sqlite3_finalize(stored) }

        let storedTags = try prepare(db, "SELECT tag_lower, tag_raw FROM photo_tags WHERE photo_id = ?;")
        defer { sqlite3_finalize(storedTags) }

        let storedFTS = try prepare(db, """
            SELECT title, description, tags, exif_camera, exif_lens, vision_text FROM photos_fts WHERE rowid = ?;
        """)
        defer { sqlite3_finalize(storedFTS) }

        let touch = try prepare(db, """
            UPDATE photos SET updated_at = ?1, views = ?4, faves = ?5, comments = ?6
            WHERE id = ?2 AND (?3 IS NULL OR updated_at <= ?3 OR updated_at > ?1);
        """)
        defer { sqlite3_finalize(touch) }

        let deleteFingerprint = try prepare(db, "DELETE FROM photo_embeddings WHERE photo_id = ?;")
        defer { sqlite3_finalize(deleteFingerprint) }

        let deleteTags = try prepare(db, "DELETE FROM photo_tags WHERE photo_id = ?;")
        defer { sqlite3_finalize(deleteTags) }

        let insertTag = try prepare(db, "INSERT OR IGNORE INTO photo_tags (tag_lower, tag_raw, photo_id) VALUES (?, ?, ?);")
        defer { sqlite3_finalize(insertTag) }

        let deleteFTS = try prepare(db, Self.deleteFTSSQL)
        defer { sqlite3_finalize(deleteFTS) }

        let insertFTS = try prepare(db, Self.insertFTSSQL)
        defer { sqlite3_finalize(insertFTS) }

        for photo in photos {
            if let requestedAt, let deletedAt = deletionTimes[photo.id], deletedAt >= requestedAt { continue }
            let tagsText = photo.tags.joined(separator: " ")
            let titleNorm = DuplicateFinder.normalizeTitle(photo.title)
            let takenYear = photo.dateTaken.map { Self.gmtCalendar.component(.year, from: $0) }
            var tagRows: [String: String] = [:]
            for rawTag in photo.tags {
                let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let normalized = BulkMetadata.normalizedTag(trimmed)
                if tagRows[normalized] == nil { tagRows[normalized] = trimmed }
            }

            sqlite3_reset(stored)
            bindText(stored, 1, photo.id)
            var hasNewImage = false
            if try stepOptionalRow(db, stored) {
                let old = decodePhoto(from: stored, decoder: decoder)
                hasNewImage = Self.hasNewImage(old, photo)
                if !hasNewImage,
                   Self.differsOnlyInCounts(old, photo),
                   columnText(stored, Self.photoColumnCount) == titleNorm,
                   columnText(stored, Self.photoColumnCount + 1) == tagsText,
                   columnOptionalInt(stored, Self.photoColumnCount + 6) == takenYear,
                   (columnOptionalInt(stored, Self.photoColumnCount + 7) == 1) == photo.hasLocation,
                   columnOptionalInt(stored, Self.photoColumnCount + 8) == photo.tags.count,
                   try hasCurrentTags(tagRows, photoID: photo.id, storedTags, db),
                   try hasCurrentSearchText(photo, tagsText: tagsText, row: stored, storedFTS, db) {
                    sqlite3_reset(stored) // A read in progress would keep the row from being written.
                    sqlite3_reset(touch)
                    sqlite3_bind_double(touch, 1, updatedAt.timeIntervalSince1970)
                    bindText(touch, 2, photo.id)
                    bindOptionalDouble(touch, 3, requestedAt?.timeIntervalSince1970)
                    sqlite3_bind_int64(touch, 4, Int64(photo.views))
                    sqlite3_bind_int64(touch, 5, Int64(photo.faves))
                    sqlite3_bind_int64(touch, 6, Int64(photo.comments))
                    try stepDone(db, touch)
                    continue
                }
            }
            sqlite3_reset(stored)

            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)

            let tagsJSON = (try? encoder.encode(photo.tags)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            let urlsJSON = (try? encoder.encode(photo.urls)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"

            bindText(stmt, 1, photo.id)
            bindText(stmt, 2, photo.ownerID)
            bindText(stmt, 3, photo.secret)
            bindText(stmt, 4, photo.server)
            sqlite3_bind_int64(stmt, 5, Int64(photo.farm))
            bindText(stmt, 6, photo.title)
            bindText(stmt, 7, titleNorm)
            bindText(stmt, 8, photo.description)
            sqlite3_bind_int64(stmt, 9, photo.isPublic ? 1 : 0)
            sqlite3_bind_int64(stmt, 10, photo.isFriend ? 1 : 0)
            sqlite3_bind_int64(stmt, 11, photo.isFamily ? 1 : 0)
            bindText(stmt, 12, tagsJSON)
            bindText(stmt, 13, tagsText)
            sqlite3_bind_int64(stmt, 14, Int64(photo.tags.count))
            sqlite3_bind_int64(stmt, 15, Int64(photo.views))
            sqlite3_bind_int64(stmt, 16, Int64(photo.faves))
            sqlite3_bind_int64(stmt, 17, Int64(photo.comments))
            bindText(stmt, 18, photo.license)
            bindText(stmt, 19, photo.media)
            bindOptionalDouble(stmt, 20, photo.dateTaken?.timeIntervalSince1970)
            bindOptionalInt(stmt, 21, takenYear)
            bindOptionalDouble(stmt, 22, photo.dateUploaded?.timeIntervalSince1970)
            bindOptionalDouble(stmt, 23, photo.latitude)
            bindOptionalDouble(stmt, 24, photo.longitude)
            sqlite3_bind_int64(stmt, 25, photo.hasLocation ? 1 : 0)
            bindOptionalText(stmt, 26, photo.originalSecret)
            bindOptionalText(stmt, 27, photo.originalFormat)
            bindOptionalInt(stmt, 28, photo.originalWidth)
            bindOptionalInt(stmt, 29, photo.originalHeight)
            bindText(stmt, 30, urlsJSON)
            sqlite3_bind_double(stmt, 31, updatedAt.timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 32, Int64(photo.dateTakenGranularity))
            sqlite3_bind_int64(stmt, 33, photo.isDateTakenUnknown ? 1 : 0)
            bindOptionalDouble(stmt, 34, requestedAt?.timeIntervalSince1970)
            try stepDone(db, stmt)
            guard sqlite3_changes(db) > 0 else { continue }

            if hasNewImage {
                sqlite3_reset(deleteFingerprint)
                bindText(deleteFingerprint, 1, photo.id)
                try stepDone(db, deleteFingerprint)
            }

            sqlite3_reset(deleteTags)
            bindText(deleteTags, 1, photo.id)
            try stepDone(db, deleteTags)

            for (normalized, trimmed) in tagRows {
                sqlite3_reset(insertTag)
                sqlite3_clear_bindings(insertTag)
                bindText(insertTag, 1, normalized)
                bindText(insertTag, 2, trimmed)
                bindText(insertTag, 3, photo.id)
                try stepDone(db, insertTag)
            }

            sqlite3_reset(deleteFTS)
            bindText(deleteFTS, 1, photo.id)
            try stepDone(db, deleteFTS)

            sqlite3_reset(insertFTS)
            bindText(insertFTS, 1, photo.id)
            try stepDone(db, insertFTS)
        }
    }

    /// Whether `new`, as Flickr sent it, changes nothing in the stored photo but how often it was seen.
    private static func differsOnlyInCounts(_ old: Photo, _ new: Photo) -> Bool {
        var expected = new
        expected.views = old.views
        expected.faves = old.faves
        expected.comments = old.comments
        // Kept when Flickr leaves them out.
        expected.originalSecret = new.originalSecret ?? old.originalSecret
        expected.originalFormat = new.originalFormat ?? old.originalFormat
        expected.originalWidth = new.originalWidth ?? old.originalWidth
        expected.originalHeight = new.originalHeight ?? old.originalHeight
        return expected == old
    }

    private func hasCurrentTags(
        _ expected: [String: String],
        photoID: String,
        _ stmt: OpaquePointer,
        _ db: OpaquePointer
    ) throws -> Bool {
        defer { sqlite3_reset(stmt) }
        bindText(stmt, 1, photoID)
        var count = 0
        while try stepOptionalRow(db, stmt) {
            guard expected[columnText(stmt, 0)] == columnText(stmt, 1) else { return false }
            count += 1
        }
        return count == expected.count
    }

    /// Whether the search text of the photo in `row` is what `insertFTSSQL` would write.
    private func hasCurrentSearchText(
        _ photo: Photo,
        tagsText: String,
        row: OpaquePointer,
        _ stmt: OpaquePointer,
        _ db: OpaquePointer
    ) throws -> Bool {
        defer { sqlite3_reset(stmt) }
        let extra = Self.photoColumnCount + 2 // After `title_norm` and `tags_text`.
        sqlite3_bind_int64(stmt, 1, sqlite3_column_int64(row, extra))
        guard try stepOptionalRow(db, stmt) else { return false }
        return columnText(stmt, 0) == photo.title && columnText(stmt, 1) == photo.description
            && columnText(stmt, 2) == tagsText
            && (0..<3).allSatisfy { columnText(stmt, 3 + $0) == columnText(row, extra + 1 + $0) }
    }

    /// Flickr gives a photo new addresses when its file is replaced or rotated.
    private static func hasNewImage(_ old: Photo, _ new: Photo) -> Bool {
        [PhotoSize.small, .thumbnail, .original].contains { size in
            guard let before = old.url(size: size), let after = new.url(size: size) else { return false }
            return before != after
        }
    }

    public func deletePhotos(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let now = Date()
        for id in ids { deletionTimes[id] = now }
        let db = try connection()
        try transaction(db) {
            // Delete from photos_fts BEFORE deleting from photos so `SELECT rowid FROM photos WHERE id = ?` resolves.
            let delFTS = try prepare(db, Self.deleteFTSSQL)
            defer { sqlite3_finalize(delFTS) }

            let delPhoto = try prepare(db, "DELETE FROM photos WHERE id = ?;")
            defer { sqlite3_finalize(delPhoto) }

            let delTags = try prepare(db, "DELETE FROM photo_tags WHERE photo_id = ?;")
            defer { sqlite3_finalize(delTags) }

            let delExif = try prepare(db, "DELETE FROM photo_exif WHERE photo_id = ?;")
            defer { sqlite3_finalize(delExif) }

            let delMem = try prepare(db, "DELETE FROM album_photos WHERE photo_id = ?;")
            defer { sqlite3_finalize(delMem) }

            let delEmb = try prepare(db, "DELETE FROM photo_embeddings WHERE photo_id = ?;")
            defer { sqlite3_finalize(delEmb) }

            for id in ids {
                sqlite3_reset(delFTS); bindText(delFTS, 1, id); try stepDone(db, delFTS)
                sqlite3_reset(delPhoto); bindText(delPhoto, 1, id); try stepDone(db, delPhoto)
                sqlite3_reset(delTags); bindText(delTags, 1, id); try stepDone(db, delTags)
                sqlite3_reset(delExif); bindText(delExif, 1, id); try stepDone(db, delExif)
                sqlite3_reset(delMem); bindText(delMem, 1, id); try stepDone(db, delMem)
                sqlite3_reset(delEmb); bindText(delEmb, 1, id); try stepDone(db, delEmb)
            }
        }
    }

    /// Prunes photos that are no longer present in Flickr after a full sync.
    /// - Parameter cutoff: rows written at or after this moment are kept, so a photo uploaded while
    ///   the sync was paging is not mistaken for a deleted one.
    public func deletePhotosNotIn(_ validIDs: Set<String>, lastWrittenBefore cutoff: Date = .distantFuture) throws {
        try deletePhotos(photoIDs(notIn: validIDs, lastWrittenBefore: cutoff))
    }

    /// Indexed photos missing from `validIDs`, ignoring rows written at or after `cutoff`.
    func photoIDs(notIn validIDs: Set<String>, lastWrittenBefore cutoff: Date) throws -> [String] {
        let db = try connection()
        // As in `writePhotos`, a time in the future only shows that the clock was wrong.
        let stmt = try prepare(db, "SELECT id FROM photos WHERE updated_at < ? OR updated_at > ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        var stale: [String] = []
        while try stepOptionalRow(db, stmt) {
            let id = columnText(stmt, 0)
            if !validIDs.contains(id) { stale.append(id) }
        }
        return stale
    }

    func photoCount() throws -> Int {
        Int(try querySingleInt(connection(), "SELECT COUNT(*) FROM photos;"))
    }

    // MARK: - Albums & Memberships

    public func replaceAlbums(_ albums: [Album]) throws {
        albumListRevision += 1
        try writeAlbums(albums)
    }

    /// Stores a list fetched when `albumListRevision` was `revision`. Returns whether anything
    /// changed, or `nil` without storing it if the app has saved a newer list since.
    func replaceAlbums(_ albums: [Album], ifRevisionIs revision: Int) throws -> Bool? {
        guard revision == albumListRevision else { return nil }
        guard try loadAlbums() != albums else { return false }
        try writeAlbums(albums)
        return true
    }

    private func writeAlbums(_ albums: [Album]) throws {
        let db = try connection()
        let validIDs = Set(albums.map(\.id))

        try transaction(db) {
            var existingIDs: [String] = []
            do {
                let existingStmt = try prepare(db, "SELECT id FROM albums;")
                defer { sqlite3_finalize(existingStmt) }
                while try stepOptionalRow(db, existingStmt) {
                    existingIDs.append(columnText(existingStmt, 0))
                }
            }

            let deleteStmt = try prepare(db, "DELETE FROM albums WHERE id = ?;")
            defer { sqlite3_finalize(deleteStmt) }
            for id in existingIDs where !validIDs.contains(id) {
                sqlite3_reset(deleteStmt)
                bindText(deleteStmt, 1, id)
                try stepDone(db, deleteStmt)
            }

            let upsertStmt = try prepare(db, """
                INSERT INTO albums (id, title, description, photo_count, video_count, primary_photo_id, secret, server, sort_order, date_update)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    description = excluded.description,
                    photo_count = excluded.photo_count,
                    video_count = excluded.video_count,
                    primary_photo_id = excluded.primary_photo_id,
                    secret = excluded.secret,
                    server = excluded.server,
                    sort_order = excluded.sort_order,
                    date_update = excluded.date_update;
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
                bindOptionalDouble(upsertStmt, 10, album.dateUpdated?.timeIntervalSince1970)
                try stepDone(db, upsertStmt)
            }
        }
    }

    public func loadAlbums() throws -> [Album] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT id, title, description, photo_count, video_count, primary_photo_id, secret, server, date_update
            FROM albums ORDER BY sort_order ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        var result: [Album] = []
        while try stepOptionalRow(db, stmt) {
            result.append(decodeAlbum(from: stmt, startIndex: 0))
        }
        return result
    }

    public func replaceAlbumMembership(albumID: String, photoIDs: [String]) throws {
        membershipRevisions[albumID, default: 0] += 1
        let db = try connection()
        try transaction(db) {
            try writeMembership(db, albumID: albumID, photoIDs: photoIDs)
        }
    }

    func membershipRevision(of albumID: String) -> Int { membershipRevisions[albumID] ?? 0 }

    /// Stores the photos of an album as read from Flickr when `membershipRevision` was `revision`.
    /// Returns whether they changed, or `nil` without storing them if the app has changed the album since.
    func replaceAlbumMembership(of album: Album, photoIDs: [String], ifRevisionIs revision: Int) throws -> Bool? {
        guard revision == membershipRevision(of: album.id) else { return nil }
        let db = try connection()
        var isChanged = false
        try transaction(db) {
            // Zero rows means the album was deleted in the app in the meantime.
            let mark = try prepare(db, """
                UPDATE albums SET members_date_update = ?, members_checked_at = ?, members_stale = 0 WHERE id = ?;
            """)
            defer { sqlite3_finalize(mark) }
            bindOptionalDouble(mark, 1, album.dateUpdated?.timeIntervalSince1970)
            sqlite3_bind_double(mark, 2, Date().timeIntervalSince1970)
            bindText(mark, 3, album.id)
            try stepDone(db, mark)
            guard sqlite3_changes(db) > 0 else { return }

            let photoIDs = Self.deduplicatedPreservingOrder(photoIDs)
            guard try self.photoIDs(inAlbum: album.id) != photoIDs else { return }
            isChanged = true
            try writeMembership(db, albumID: album.id, photoIDs: photoIDs)
        }
        return isChanged
    }

    /// Albums whose saved photos need another look: every one that differs from Flickr's album list,
    /// marked stale until it has been read, then up to `limit` others last checked before `cutoff`.
    func albumsNeedingMembership(checkedBefore cutoff: Date, limit: Int) throws -> [Album] {
        let db = try connection()
        let isDifferent = """
            members_stale = 1
            OR photo_count + video_count != (SELECT COUNT(*) FROM album_photos WHERE album_id = albums.id)
            OR (members_date_update IS NOT NULL AND date_update IS NOT NULL AND members_date_update != date_update)
        """
        try exec(db, "UPDATE albums SET members_stale = 1 WHERE \(isDifferent);")

        let stmt = try prepare(db, """
            SELECT id, title, description, photo_count, video_count, primary_photo_id, secret, server, date_update, members_stale
            FROM albums
            WHERE members_stale = 1 OR members_checked_at < ? OR members_checked_at > ?
            ORDER BY members_stale DESC, members_checked_at ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        var albums: [Album] = []
        var others = 0
        while try stepOptionalRow(db, stmt) {
            if sqlite3_column_int64(stmt, 9) == 0 {
                guard others < limit else { break }
                others += 1
            }
            albums.append(decodeAlbum(from: stmt, startIndex: 0))
        }
        return albums
    }

    /// Remembers that an album could not be read, so the next sync tries again.
    func markAlbumStale(_ albumID: String) throws {
        let db = try connection()
        let stmt = try prepare(db, "UPDATE albums SET members_stale = 1 WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, albumID)
        try stepDone(db, stmt)
    }

    func albumCount() throws -> Int {
        Int(try querySingleInt(connection(), "SELECT COUNT(*) FROM albums;"))
    }

    /// Removes an album and its memberships, leaving the photos.
    func deleteAlbum(_ albumID: String) throws {
        let db = try connection()
        let stmt = try prepare(db, "DELETE FROM albums WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, albumID)
        try stepDone(db, stmt)
    }

    /// Must run inside a transaction.
    private func writeMembership(_ db: OpaquePointer, albumID: String, photoIDs: [String]) throws {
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

    public func addPhoto(_ photoID: String, toAlbum albumID: String) throws {
        membershipRevisions[albumID, default: 0] += 1
        let db = try connection()
        let stmt = try prepare(db, """
            INSERT OR IGNORE INTO album_photos (album_id, photo_id, position)
            VALUES (?, ?, (SELECT COALESCE(MAX(position) + 1, 0) FROM album_photos WHERE album_id = ?));
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, albumID)
        bindText(stmt, 2, photoID)
        bindText(stmt, 3, albumID)
        try stepDone(db, stmt)
    }

    public func removePhotos(_ photoIDs: [String], fromAlbum albumID: String) throws {
        guard !photoIDs.isEmpty else { return }
        membershipRevisions[albumID, default: 0] += 1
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
            SELECT a.id, a.title, a.description, a.photo_count, a.video_count, a.primary_photo_id, a.secret, a.server, a.date_update
            FROM albums a
            INNER JOIN album_photos ap ON ap.album_id = a.id
            WHERE ap.photo_id = ?
            ORDER BY a.sort_order ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, photoID)
        var result: [Album] = []
        while try stepOptionalRow(db, stmt) {
            result.append(decodeAlbum(from: stmt, startIndex: 0))
        }
        return result
    }

    /// Batched lookup returning `[photoID: [Album]]` across a set of photo IDs in chunked SQL queries.
    public func albumsContaining(photoIDs: Set<String>) throws -> [String: [Album]] {
        guard !photoIDs.isEmpty else { return [:] }
        let db = try connection()
        var result: [String: [Album]] = [:]
        result.reserveCapacity(photoIDs.count)

        for chunk in Self.chunked(Array(photoIDs), size: Self.inClauseChunkSize) {
            let placeholders = Self.placeholders(count: chunk.count)
            let stmt = try prepare(db, """
                SELECT ap.photo_id, a.id, a.title, a.description, a.photo_count, a.video_count, a.primary_photo_id, a.secret, a.server, a.date_update
                FROM album_photos ap
                INNER JOIN albums a ON a.id = ap.album_id
                WHERE ap.photo_id IN (\(placeholders))
                ORDER BY a.sort_order ASC;
            """)
            defer { sqlite3_finalize(stmt) }
            for (idx, photoID) in chunk.enumerated() {
                bindText(stmt, Int32(idx + 1), photoID)
            }
            while try stepOptionalRow(db, stmt) {
                let photoID = columnText(stmt, 0)
                result[photoID, default: []].append(decodeAlbum(from: stmt, startIndex: 1))
            }
        }
        return result
    }

    /// Returns ordered photo IDs for a single album (for complete album reordering).
    public func photoIDs(inAlbum albumID: String) throws -> [String] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT photo_id FROM album_photos WHERE album_id = ? ORDER BY position ASC;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, albumID)
        var ids: [String] = []
        while try stepOptionalRow(db, stmt) {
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
        while try stepOptionalRow(db, stmt) {
            map[columnText(stmt, 0), default: []].append(columnText(stmt, 1))
        }
        return map
    }

    // MARK: - EXIF Storage & Enrichment

    /// Returns cached raw EXIF entries for `photoID` from `photo_exif`, or `nil` if never fetched.
    public func exifEntries(for photoID: String) throws -> [ExifEntry]? {
        let db = try connection()
        let stmt = try prepare(db, "SELECT entries_json FROM photo_exif WHERE photo_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, photoID)
        guard try stepOptionalRow(db, stmt) else { return nil }
        let raw = columnText(stmt, 0)
        if raw == "[]" || raw.isEmpty { return [] }
        return (try? JSONDecoder().decode([ExifEntry].self, from: Data(raw.utf8))) ?? []
    }

    /// Persists raw EXIF entries for a single photo and indexes its parsed fields into `photos` + FTS5.
    public func saveExifEntries(_ entries: [ExifEntry], for photoID: String) throws {
        try saveExifBatch([photoID: entries])
    }

    /// Persists a batch of raw EXIF entries into `photo_exif` AND updates `photos` EXIF columns,
    /// `exif_checked = 1`, and `photos_fts` in a single atomic transaction.
    public func saveExifBatch(_ map: [String: [ExifEntry]]) throws {
        guard !map.isEmpty else { return }
        let db = try connection()
        let encoder = JSONEncoder()
        let now = Date().timeIntervalSince1970

        try transaction(db) {
            let upsertExif = try prepare(db, """
                INSERT INTO photo_exif (photo_id, entries_json, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(photo_id) DO UPDATE SET
                    entries_json = excluded.entries_json,
                    updated_at = excluded.updated_at;
            """)
            defer { sqlite3_finalize(upsertExif) }

            let updatePhoto = try prepare(db, """
                UPDATE photos
                SET exif_camera = ?, exif_lens = ?, exif_focal = ?, exif_aperture = ?, exif_iso = ?,
                    exif_has = ?, exif_checked = 1
                WHERE id = ?;
            """)
            defer { sqlite3_finalize(updatePhoto) }

            let delFTS = try prepare(db, Self.deleteFTSSQL)
            defer { sqlite3_finalize(delFTS) }

            let insFTS = try prepare(db, Self.insertFTSSQL)
            defer { sqlite3_finalize(insFTS) }

            for (photoID, entries) in map {
                let entriesJSON: String
                if entries.isEmpty {
                    entriesJSON = "[]"
                } else {
                    entriesJSON = (try? encoder.encode(entries)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                }

                sqlite3_reset(upsertExif)
                sqlite3_clear_bindings(upsertExif)
                bindText(upsertExif, 1, photoID)
                bindText(upsertExif, 2, entriesJSON)
                sqlite3_bind_double(upsertExif, 3, now)
                try stepDone(db, upsertExif)

                let extracted = Self.extractExifFields(entries)
                sqlite3_reset(updatePhoto)
                sqlite3_clear_bindings(updatePhoto)
                bindText(updatePhoto, 1, extracted.camera)
                bindText(updatePhoto, 2, extracted.lens)
                bindOptionalDouble(updatePhoto, 3, extracted.focal)
                bindOptionalDouble(updatePhoto, 4, extracted.aperture)
                bindOptionalInt(updatePhoto, 5, extracted.iso)
                sqlite3_bind_int64(updatePhoto, 6, entries.isEmpty ? 0 : 1)
                bindText(updatePhoto, 7, photoID)
                try stepDone(db, updatePhoto)

                if sqlite3_changes(db) > 0 {
                    sqlite3_reset(delFTS); bindText(delFTS, 1, photoID); try stepDone(db, delFTS)
                    sqlite3_reset(insFTS); bindText(insFTS, 1, photoID); try stepDone(db, insFTS)
                }
            }
        }
    }

    /// Loads cached EXIF entries from `photo_exif`, optionally filtered to `photoIDs` via chunked `IN (...)`.
    /// - Parameter tags: when given, keeps only these EXIF tags (see `CompactJSON.exifEntries`).
    ///   A full record holds dozens of entries, so skipping the rest saves most of the time and memory.
    public func allExifEntries(
        for photoIDs: Set<String>? = nil,
        onlyTags tags: Set<String>? = nil
    ) throws -> [String: [ExifEntry]] {
        let db = try connection()
        let decoder = JSONDecoder()
        var result: [String: [ExifEntry]] = [:]

        func readRow(_ stmt: OpaquePointer) {
            result[columnText(stmt, 0)] = decodeColumn(stmt, 1, decoder: decoder) {
                CompactJSON.exifEntries($0, onlyTags: tags)
            } ?? []
        }

        if let photoIDs {
            guard !photoIDs.isEmpty else { return [:] }
            result.reserveCapacity(photoIDs.count)
            for chunk in Self.chunked(Array(photoIDs), size: Self.inClauseChunkSize) {
                let placeholders = Self.placeholders(count: chunk.count)
                let stmt = try prepare(db, "SELECT photo_id, entries_json FROM photo_exif WHERE photo_id IN (\(placeholders));")
                defer { sqlite3_finalize(stmt) }
                for (idx, id) in chunk.enumerated() {
                    bindText(stmt, Int32(idx + 1), id)
                }
                while try stepOptionalRow(db, stmt) { readRow(stmt) }
            }
            return result
        }

        let stmt = try prepare(db, "SELECT photo_id, entries_json FROM photo_exif;")
        defer { sqlite3_finalize(stmt) }
        while try stepOptionalRow(db, stmt) { readRow(stmt) }
        return result
    }

    /// IDs with a stored EXIF record, including photos known to have no EXIF.
    public func storedExifPhotoIDs() throws -> Set<String> {
        let db = try connection()
        let stmt = try prepare(db, "SELECT photo_id FROM photo_exif;")
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while try stepOptionalRow(db, stmt) {
            ids.insert(columnText(stmt, 0))
        }
        return ids
    }

    /// Returns the number of cached EXIF records stored in `photo_exif`.
    public func exifEntryCount() throws -> Int {
        let db = try connection()
        return Int(try querySingleInt(db, "SELECT COUNT(*) FROM photo_exif;"))
    }

    /// Returns IDs of photos in `photos` whose EXIF has already been checked (including empty EXIF).
    public func exifCheckedPhotoIDs() throws -> Set<String> {
        let db = try connection()
        let stmt = try prepare(db, "SELECT id FROM photos WHERE exif_checked = 1;")
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while try stepOptionalRow(db, stmt) {
            ids.insert(columnText(stmt, 0))
        }
        return ids
    }

    /// Returns IDs of photos in `photos` whose EXIF has not yet been checked.
    public func uncheckedExifPhotoIDs() throws -> Set<String> {
        let db = try connection()
        let stmt = try prepare(db, "SELECT id FROM photos WHERE exif_checked = 0;")
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while try stepOptionalRow(db, stmt) {
            ids.insert(columnText(stmt, 0))
        }
        return ids
    }

    /// Clears all persisted EXIF cache entries and resets EXIF columns in `photos` and `photos_fts`.
    public func clearExif() throws {
        let db = try connection()
        try transaction(db) {
            try exec(db, "DELETE FROM photo_exif;")

            var affectedIDs: [String] = []
            do {
                let stmt = try prepare(db, "SELECT id FROM photos WHERE exif_has = 1;")
                defer { sqlite3_finalize(stmt) }
                while try stepOptionalRow(db, stmt) {
                    affectedIDs.append(columnText(stmt, 0))
                }
            }

            try exec(db, """
                UPDATE photos
                SET exif_camera = '', exif_lens = '', exif_focal = NULL,
                    exif_aperture = NULL, exif_iso = NULL, exif_has = 0, exif_checked = 0
                WHERE exif_has = 1 OR exif_checked = 1;
            """)

            if !affectedIDs.isEmpty {
                let delFTS = try prepare(db, Self.deleteFTSSQL)
                defer { sqlite3_finalize(delFTS) }
                let insFTS = try prepare(db, Self.insertFTSSQL)
                defer { sqlite3_finalize(insFTS) }
                for photoID in affectedIDs {
                    sqlite3_reset(delFTS); bindText(delFTS, 1, photoID); try stepDone(db, delFTS)
                    sqlite3_reset(insFTS); bindText(insFTS, 1, photoID); try stepDone(db, insFTS)
                }
            }
        }
    }

    /// Indexes parsed EXIF attributes (camera, lens, focal length, aperture, ISO) into SQLite + FTS5,
    /// marking `exif_checked = 1` for every processed ID even when `entries` is empty.
    public func updateExif(_ entriesByPhotoID: [String: [ExifEntry]]) throws {
        guard !entriesByPhotoID.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            let updateStmt = try prepare(db, """
                UPDATE photos
                SET exif_camera = ?, exif_lens = ?, exif_focal = ?, exif_aperture = ?, exif_iso = ?,
                    exif_has = ?, exif_checked = 1
                WHERE id = ?;
            """)
            defer { sqlite3_finalize(updateStmt) }

            let delFTS = try prepare(db, Self.deleteFTSSQL)
            defer { sqlite3_finalize(delFTS) }

            let insFTS = try prepare(db, Self.insertFTSSQL)
            defer { sqlite3_finalize(insFTS) }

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

    // MARK: - Vision Enrichment

    /// Persists a single AI Vision analysis into SQLite + FTS5 so it survives restarts and is searchable.
    public func saveVisionResult(_ result: VisionResult) throws {
        try saveVisionResults([result])
    }

    /// Persists a batch of AI Vision analyses in a single SQLite transaction. A photo the index does
    /// not have yet is added first, so that an analysis is never dropped while the library is syncing.
    public func saveVisionResults(_ results: [VisionResult]) throws {
        let valid = results.filter { $0.analysis != nil }
        guard !valid.isEmpty else { return }
        let db = try connection()
        let encoder = JSONEncoder()
        let accountID = try metaValue(for: "user_id")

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

            let delFTS = try prepare(db, Self.deleteFTSSQL)
            defer { sqlite3_finalize(delFTS) }

            let insFTS = try prepare(db, Self.insertFTSSQL)
            defer { sqlite3_finalize(insFTS) }

            for result in valid {
                guard let analysis = result.analysis else { continue }
                let tagsJSON = (try? encoder.encode(analysis.suggestedTags)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                let subjectsJSON = (try? encoder.encode(analysis.subjects)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"

                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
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

                if sqlite3_changes(db) == 0 {
                    // An analysis that outlived a change of accounts must not bring its photo along.
                    let owner = result.photo.ownerID
                    if let accountID, !owner.isEmpty, owner != accountID { continue }
                    // Nor bring back a photo that was deleted while it was being analyzed.
                    if deletionTimes[result.photo.id] != nil { continue }
                    // Dated in the distant past so that sync treats Flickr's copy as the newer one.
                    try writePhotos(db, [result.photo], updatedAt: Date(timeIntervalSince1970: 0), requestedAt: nil)
                    sqlite3_reset(stmt)
                    try stepDone(db, stmt)
                }
                sqlite3_reset(delFTS); bindText(delFTS, 1, result.photo.id); try stepDone(db, delFTS)
                sqlite3_reset(insFTS); bindText(insFTS, 1, result.photo.id); try stepDone(db, insFTS)
            }
        }
    }

    /// Albums whose photos couldn't be read from Flickr since they changed.
    public func staleAlbumIDs() throws -> Set<String> {
        let db = try connection()
        let stmt = try prepare(db, "SELECT id FROM albums WHERE members_stale = 1;")
        defer { sqlite3_finalize(stmt) }
        var ids: Set<String> = []
        while try stepOptionalRow(db, stmt) { ids.insert(columnText(stmt, 0)) }
        return ids
    }

    /// Loads all persisted AI Vision analyses from the local database.
    public func loadVisionResults() throws -> [String: VisionResult] {
        let db = try connection()
        let decoder = JSONDecoder()
        let stmt = try prepare(db, """
            SELECT \(Self.photoColumns), \(Self.visionColumns)
            FROM photos
            WHERE vision_has = 1;
        """)
        defer { sqlite3_finalize(stmt) }

        var results: [String: VisionResult] = [:]
        while try stepOptionalRow(db, stmt) {
            let result = Self.decodeAnalysis(from: stmt, decoder: decoder)
            results[result.photo.id] = result
        }
        return results
    }

    private static let visionColumns = """
        vision_summary, vision_title, vision_tags_json, vision_subjects_json,
        vision_quality, vision_notes, vision_model, vision_input_tokens, vision_output_tokens
    """

    /// Decodes a row of `photoColumns` followed by `visionColumns`.
    private static func decodeAnalysis(from stmt: OpaquePointer, decoder: JSONDecoder) -> VisionResult {
        let base = photoColumnCount
        return VisionResult(
            photo: decodePhoto(from: stmt, decoder: decoder),
            analysis: VisionAnalysis(
                summary: columnText(stmt, base + 0),
                suggestedTitle: columnText(stmt, base + 1),
                suggestedTags: decodeColumn(stmt, base + 2, decoder: decoder, fast: CompactJSON.stringArray) ?? [],
                subjects: decodeColumn(stmt, base + 3, decoder: decoder, fast: CompactJSON.stringArray) ?? [],
                quality: columnText(stmt, base + 4),
                notes: columnText(stmt, base + 5)
            ),
            error: nil,
            model: columnText(stmt, base + 6),
            inputTokens: Int(sqlite3_column_int64(stmt, base + 7)),
            outputTokens: Int(sqlite3_column_int64(stmt, base + 8))
        )
    }

    // MARK: - Tag Queries

    /// Returns every tag in the indexed library sorted by popularity (count descending, then name).
    public func tagCounts() throws -> [TagCount] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT tag_raw, COUNT(*) AS cnt
            FROM photo_tags
            GROUP BY tag_raw
            ORDER BY cnt DESC, tag_raw ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        var results: [TagCount] = []
        while try stepOptionalRow(db, stmt) {
            results.append(TagCount(
                tag: columnText(stmt, 0),
                count: Int(sqlite3_column_int64(stmt, 1))
            ))
        }
        return results
    }

    /// Returns every photo in SQLite carrying at least one tag in `tags` using the indexed `photo_tags`
    /// table (exact match on Flickr's normalized form, so "New York" finds "newyork", in `O(log N)`).
    public func photos(withAnyTag tags: [String], limit: Int = .max) throws -> [Photo] {
        let safeLimit = max(0, limit)
        guard safeLimit > 0 else { return [] }

        let targetLower = Array(Set(
            tags.map(BulkMetadata.normalizedTag).filter { !$0.isEmpty }
        )).sorted()
        guard !targetLower.isEmpty else { return [] }

        let db = try connection()
        let decoder = JSONDecoder()

        if targetLower.count <= Self.inClauseChunkSize {
            let placeholders = Self.placeholders(count: targetLower.count)
            let stmt = try prepare(db, """
                SELECT \(Self.prefixedPhotoColumns)
                FROM photos p
                WHERE p.id IN (SELECT photo_id FROM photo_tags WHERE tag_lower IN (\(placeholders)))
                ORDER BY p.date_taken DESC, p.id DESC
                LIMIT ?;
            """)
            defer { sqlite3_finalize(stmt) }
            for (idx, tag) in targetLower.enumerated() {
                bindText(stmt, Int32(idx + 1), tag)
            }
            sqlite3_bind_int64(stmt, Int32(targetLower.count + 1), Int64(safeLimit))

            var matches: [Photo] = []
            while try stepOptionalRow(db, stmt) {
                matches.append(decodePhoto(from: stmt, decoder: decoder))
            }
            return matches
        }

        // Large tag list (> 500): collect matching photo IDs across chunked IN queries, then fetch photos.
        var matchingIDs = Set<String>()
        for chunk in Self.chunked(targetLower, size: Self.inClauseChunkSize) {
            let placeholders = Self.placeholders(count: chunk.count)
            let stmt = try prepare(db, "SELECT photo_id FROM photo_tags WHERE tag_lower IN (\(placeholders));")
            defer { sqlite3_finalize(stmt) }
            for (idx, tag) in chunk.enumerated() {
                bindText(stmt, Int32(idx + 1), tag)
            }
            while try stepOptionalRow(db, stmt) {
                matchingIDs.insert(columnText(stmt, 0))
            }
        }
        guard !matchingIDs.isEmpty else { return [] }

        var matches: [Photo] = []
        matches.reserveCapacity(min(matchingIDs.count, safeLimit))
        for chunk in Self.chunked(Array(matchingIDs), size: Self.inClauseChunkSize) {
            let placeholders = Self.placeholders(count: chunk.count)
            let stmt = try prepare(db, "SELECT \(Self.photoColumns) FROM photos WHERE id IN (\(placeholders));")
            defer { sqlite3_finalize(stmt) }
            for (idx, id) in chunk.enumerated() {
                bindText(stmt, Int32(idx + 1), id)
            }
            while try stepOptionalRow(db, stmt) {
                matches.append(decodePhoto(from: stmt, decoder: decoder))
            }
        }
        matches.sort { lhs, rhs in
            switch (lhs.dateTaken, rhs.dateTaken) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.id > rhs.id
            }
        }
        if matches.count > safeLimit {
            return Array(matches.prefix(safeLimit))
        }
        return matches
    }

    // MARK: - Places & Map Queries

    /// Returns all geotagged photos stored in SQLite (optionally narrowed by `filter`),
    /// ordered newest capture date first for the interactive Places map workspace.
    public func geotaggedPhotos(
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = .max
    ) throws -> [Photo] {
        var geoFilter = filter
        geoFilter.geo = .tagged
        if geoFilter.sort == nil {
            geoFilter.sort = .dateTakenDesc
        }
        return try search(scope: .all, filter: geoFilter, limit: limit, offset: 0, includeTotal: false).photos
            .filter(\.hasLocation)
    }

    /// Lightweight projection of geotagged photos for map pins (avoids decoding tags, descriptions, and full URL maps).
    public func geotaggedMapPins(
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = .max
    ) throws -> [MapPin] {
        let safeLimit = max(0, limit)
        guard safeLimit > 0 else { return [] }
        let db = try connection()

        var geoFilter = filter
        geoFilter.geo = .tagged
        if geoFilter.sort == nil {
            geoFilter.sort = .dateTakenDesc
        }
        let built = buildSearchQuery(scope: .all, filter: geoFilter)
        let sql = """
            SELECT p.id, p.title, p.latitude, p.longitude, p.date_taken, p.secret, p.server, json_extract(p.urls_json, '$.q')
            FROM photos p
            \(built.joinSQL)
            \(built.whereSQL)
            \(built.orderSQL)
            LIMIT ?;
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt, built.bindings + [.int(Int64(safeLimit))])

        var pins: [MapPin] = []
        while try stepOptionalRow(db, stmt) {
            guard let lat = columnOptionalDouble(stmt, 2),
                  let lon = columnOptionalDouble(stmt, 3),
                  NumericGuards.isValidCoordinate(latitude: lat, longitude: lon)
            else { continue }
            pins.append(MapPin(
                id: columnText(stmt, 0),
                title: columnText(stmt, 1),
                latitude: lat,
                longitude: lon,
                dateTaken: columnOptionalDouble(stmt, 4).map { Date(timeIntervalSince1970: $0) },
                secret: columnText(stmt, 5),
                server: columnText(stmt, 6),
                thumbnailURL: columnOptionalText(stmt, 7)
            ))
        }
        return pins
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
        return try search(scope: .all, filter: noGeoFilter, limit: limit, offset: 0, includeTotal: false).photos
            .filter { !$0.hasLocation }
    }

    /// Every photo without a location captured in `range`, compared as zone-less wall-clock time.
    public func ungeotaggedPhotos(takenIn range: ClosedRange<Date>) throws -> [Photo] {
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE has_geo = 0 AND date_taken BETWEEN ? AND ?
            ORDER BY date_taken DESC, id DESC;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, range.lowerBound.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 2, range.upperBound.timeIntervalSince1970)
        let decoder = JSONDecoder()
        var results: [Photo] = []
        while try stepOptionalRow(db, stmt) {
            results.append(decodePhoto(from: stmt, decoder: decoder))
        }
        return results
    }

    /// Persists reverse-geocoded place names (city/region/country) for photo IDs.
    /// - Parameter coordinates: where each photo was when its place was looked up. A photo that has
    ///   moved since keeps what it has, so it never ends up with the name of its old location.
    public func updatePlaces(
        _ placesByPhotoID: [String: PlaceInfo],
        lookedUpAt coordinates: [String: GeoCoordinate]? = nil
    ) throws {
        guard !placesByPhotoID.isEmpty else { return }
        let db = try connection()
        try transaction(db) {
            let stmt = try prepare(db, """
                UPDATE photos
                SET place_name = ?, place_city = ?, place_region = ?, place_country = ?
                WHERE id = ? AND (?6 IS NULL OR (ABS(latitude - ?6) < 0.00001 AND ABS(longitude - ?7) < 0.00001));
            """)
            defer { sqlite3_finalize(stmt) }
            for (photoID, place) in placesByPhotoID {
                let coordinate = coordinates?[photoID]
                if coordinates != nil, coordinate == nil { continue }
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, place.name)
                bindText(stmt, 2, place.city)
                bindText(stmt, 3, place.region)
                bindText(stmt, 4, place.country)
                bindText(stmt, 5, photoID)
                bindOptionalDouble(stmt, 6, coordinate?.latitude)
                bindOptionalDouble(stmt, 7, coordinate?.longitude)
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
        guard try stepOptionalRow(db, stmt) else { return nil }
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
        var map: [String: String] = [:]
        map.reserveCapacity(photoIDs.count)

        for chunk in Self.chunked(Array(photoIDs), size: Self.inClauseChunkSize) {
            let placeholders = Self.placeholders(count: chunk.count)
            let stmt = try prepare(db, """
                SELECT id, place_name, place_city, place_region, place_country
                FROM photos
                WHERE id IN (\(placeholders))
                  AND has_geo = 1
                  AND (place_name != '' OR place_city != '' OR place_country != '');
            """)
            defer { sqlite3_finalize(stmt) }
            for (idx, id) in chunk.enumerated() {
                bindText(stmt, Int32(idx + 1), id)
            }
            while try stepOptionalRow(db, stmt) {
                let id = columnText(stmt, 0)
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
        }
        return map
    }

    /// Returns geotagged photos that have not yet been reverse-geocoded into place columns.
    public func photosNeedingReverseGeocode(limit: Int = 5_000) throws -> [Photo] {
        let safeLimit = max(0, limit)
        guard safeLimit > 0 else { return [] }
        let db = try connection()
        let stmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE has_geo = 1 AND place_name = '' AND place_city = '' AND place_country = ''
            ORDER BY date_taken DESC, id DESC
            LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(safeLimit))
        let decoder = JSONDecoder()
        var results: [Photo] = []
        while try stepOptionalRow(db, stmt) {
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
        while try stepOptionalRow(db, stmt) {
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

            for (photoID, emb) in embeddings where !emb.vector.isEmpty && emb.vector.allSatisfy(\.isFinite) {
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

    /// Loads cached visual feature embeddings (filtered to `photoIDs` via chunked `IN (...)` if supplied),
    /// decoding SQLite BLOBs directly into `[Float]` and rejecting non-finite or corrupted vectors.
    public func loadEmbeddings(for photoIDs: Set<String>? = nil) throws -> [String: [Float]] {
        let db = try connection()
        var result: [String: [Float]] = [:]

        func decodeEmbeddingRow(_ stmt: OpaquePointer) {
            let id = columnText(stmt, 0)
            guard let ptr = sqlite3_column_blob(stmt, 1) else { return }
            let byteCount = Int(sqlite3_column_bytes(stmt, 1))
            let floatSize = MemoryLayout<Float>.size
            guard byteCount >= floatSize, byteCount % floatSize == 0 else { return }
            let count = byteCount / floatSize
            var vector = [Float](repeating: 0, count: count)
            vector.withUnsafeMutableBytes { dst in
                if let dstBase = dst.baseAddress {
                    memcpy(dstBase, ptr, byteCount)
                }
            }
            guard vector.allSatisfy(\.isFinite) else { return }
            result[id] = vector
        }

        if let photoIDs {
            guard !photoIDs.isEmpty else { return [:] }
            result.reserveCapacity(photoIDs.count)
            for chunk in Self.chunked(Array(photoIDs), size: Self.inClauseChunkSize) {
                let placeholders = Self.placeholders(count: chunk.count)
                let stmt = try prepare(db, "SELECT photo_id, vector FROM photo_embeddings WHERE photo_id IN (\(placeholders));")
                defer { sqlite3_finalize(stmt) }
                for (idx, id) in chunk.enumerated() {
                    bindText(stmt, Int32(idx + 1), id)
                }
                while try stepOptionalRow(db, stmt) {
                    decodeEmbeddingRow(stmt)
                }
            }
            return result
        }

        let stmt = try prepare(db, "SELECT photo_id, vector FROM photo_embeddings;")
        defer { sqlite3_finalize(stmt) }
        while try stepOptionalRow(db, stmt) {
            decodeEmbeddingRow(stmt)
        }
        return result
    }

    /// Returns a map of `photoID -> albumCount` across the library for keeper ranking.
    public func photoAlbumCounts() throws -> [String: Int] {
        let db = try connection()
        let stmt = try prepare(db, "SELECT photo_id, COUNT(*) FROM album_photos GROUP BY photo_id;")
        defer { sqlite3_finalize(stmt) }
        var map: [String: Int] = [:]
        while try stepOptionalRow(db, stmt) {
            map[columnText(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return map
    }

    /// Checks a batch of staged local upload fingerprints against SQLite by capture timestamp
    /// and indexed normalized title range (`title_norm`) to warn before accidental re-uploads.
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
        defer { sqlite3_finalize(byTimeStmt) }

        let byTitleBoundedStmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE title_norm >= ? AND title_norm < ?
            LIMIT 12;
        """)
        defer { sqlite3_finalize(byTitleBoundedStmt) }

        let byTitleLowerStmt = try prepare(db, """
            SELECT \(Self.photoColumns)
            FROM photos
            WHERE title_norm >= ?
            LIMIT 12;
        """)
        defer { sqlite3_finalize(byTitleLowerStmt) }

        var results: [URL: [UploadDuplicateMatch]] = [:]

        for fp in fingerprints {
            var candidates: [String: Photo] = [:]

            if let taken = fp.dateTaken {
                let ts = taken.timeIntervalSince1970
                sqlite3_reset(byTimeStmt)
                sqlite3_clear_bindings(byTimeStmt)
                sqlite3_bind_double(byTimeStmt, 1, ts - 2.5)
                sqlite3_bind_double(byTimeStmt, 2, ts + 2.5)
                while try stepOptionalRow(db, byTimeStmt) {
                    let photo = decodePhoto(from: byTimeStmt, decoder: decoder)
                    candidates[photo.id] = photo
                }
            }

            let normStem = DuplicateFinder.normalizeTitle(fp.titleStem)
            if !normStem.isEmpty {
                if let upper = Self.prefixUpperBound(normStem) {
                    sqlite3_reset(byTitleBoundedStmt)
                    sqlite3_clear_bindings(byTitleBoundedStmt)
                    bindText(byTitleBoundedStmt, 1, normStem)
                    bindText(byTitleBoundedStmt, 2, upper)
                    while try stepOptionalRow(db, byTitleBoundedStmt) {
                        let photo = decodePhoto(from: byTitleBoundedStmt, decoder: decoder)
                        candidates[photo.id] = photo
                    }
                } else {
                    sqlite3_reset(byTitleLowerStmt)
                    sqlite3_clear_bindings(byTitleLowerStmt)
                    bindText(byTitleLowerStmt, 1, normStem)
                    while try stepOptionalRow(db, byTitleLowerStmt) {
                        let photo = decodePhoto(from: byTitleLowerStmt, decoder: decoder)
                        candidates[photo.id] = photo
                    }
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

    private struct BuiltSearchQuery {
        let joinSQL: String
        let whereSQL: String
        let orderSQL: String
        let bindings: [SQLBinding]
    }

    private func buildSearchQuery(
        scope: IndexScope,
        filter: PhotoFilter
    ) -> BuiltSearchQuery {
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

        // 2. FTS5 full-text inclusion terms (rowid join + prefix='2 3' + diacritic folding)
        var usedFTS = false
        if !parsed.includeTerms.isEmpty {
            let ftsExpr = Self.buildFTSMatchExpression(parsed.includeTerms, joiner: " AND ")
            if !ftsExpr.isEmpty {
                usedFTS = true
                joins.append("INNER JOIN photos_fts fts ON fts.rowid = p.rowid")
                clauses.append("photos_fts MATCH ?")
                bindings.append(.text(ftsExpr))
            } else {
                // Only punctuation or emoji, which the tokenizer never indexes: nothing can match.
                clauses.append("0")
            }
        }

        // 3. Excluded text terms (`-wedding -blurry`) combined into one OR-joined FTS5 MATCH query
        if !parsed.excludeTerms.isEmpty {
            let excludeExpr = Self.buildFTSMatchExpression(parsed.excludeTerms, joiner: " OR ")
            if !excludeExpr.isEmpty {
                clauses.append("p.rowid NOT IN (SELECT rowid FROM photos_fts WHERE photos_fts MATCH ?)")
                bindings.append(.text(excludeExpr))
            }
        }

        if parsed.isContradictory || filter.matchesNothing == true { clauses.append("0") }

        // 4. Tag groups from the FilterBar and Smart Views (support `-excluded` tags) + `tag:` tokens
        // from the search box, via indexed `photo_tags`
        var requiredTags = parsed.includeTags.map(BulkMetadata.normalizedTag)
        var excludedTags = parsed.excludeTags.map(BulkMetadata.normalizedTag)
        for group in filter.tagGroups {
            var included: [String] = []
            for rawTag in group.tags {
                let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("-"), trimmed.count > 1 {
                    excludedTags.append(BulkMetadata.normalizedTag(String(trimmed.dropFirst())))
                } else if !trimmed.isEmpty {
                    included.append(BulkMetadata.normalizedTag(trimmed))
                }
            }
            if group.mode == .all || included.count <= 1 {
                requiredTags += included
                continue
            }
            let chunkClauses = Self.chunked(Self.deduplicatedPreservingOrder(included), size: Self.inClauseChunkSize).map { chunk -> String in
                let placeholders = Self.placeholders(count: chunk.count)
                for tag in chunk { bindings.append(.text(tag)) }
                return "p.id IN (SELECT photo_id FROM photo_tags WHERE tag_lower IN (\(placeholders)))"
            }
            clauses.append("(" + chunkClauses.joined(separator: " OR ") + ")")
        }

        for tag in Self.deduplicatedPreservingOrder(requiredTags) where !tag.isEmpty {
            clauses.append("p.id IN (SELECT photo_id FROM photo_tags WHERE tag_lower = ?)")
            bindings.append(.text(tag))
        }
        for chunk in Self.chunked(Self.deduplicatedPreservingOrder(excludedTags.filter { !$0.isEmpty }), size: Self.inClauseChunkSize) {
            let placeholders = Self.placeholders(count: chunk.count)
            clauses.append("NOT EXISTS (SELECT 1 FROM photo_tags pt WHERE pt.photo_id = p.id AND pt.tag_lower IN (\(placeholders)))")
            for tag in chunk { bindings.append(.text(tag)) }
        }

        // 5. Name tokens (`album:"Japan"`, `place:kyoto`, `city:paris`, `country:japan`, `camera:`, `lens:`)
        func addNameClauses(including: [String], excluding: [String], sql: String, placeholderCount: Int = 1) {
            for (names, prefix) in [(including, ""), (excluding, "NOT ")] {
                for name in names {
                    clauses.append("\(prefix)(\(sql))")
                    let isExact = name.count > 1 && name.hasPrefix("=")
                    let escaped = Self.escapeLike(Self.foldCase(isExact ? String(name.dropFirst()) : name))
                    let pattern = SQLBinding.text(isExact ? escaped : "%\(escaped)%")
                    bindings.append(contentsOf: repeatElement(pattern, count: placeholderCount))
                }
            }
        }
        func matches(_ columns: String...) -> String {
            columns.map { "fold_case(\($0)) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ")
        }
        addNameClauses(including: parsed.includeAlbums, excluding: parsed.excludeAlbums, sql: """
            p.id IN (
                SELECT ap.photo_id FROM albums a
                INNER JOIN album_photos ap ON ap.album_id = a.id
                WHERE \(matches("a.title"))
            )
        """)
        addNameClauses(
            including: parsed.includePlaces, excluding: parsed.excludePlaces,
            sql: matches("p.place_name", "p.place_city", "p.place_region", "p.place_country"), placeholderCount: 4
        )
        addNameClauses(
            including: parsed.includeCities, excluding: parsed.excludeCities,
            sql: matches("p.place_city", "p.place_name"), placeholderCount: 2
        )
        addNameClauses(including: parsed.includeCountries, excluding: parsed.excludeCountries, sql: matches("p.place_country"))
        addNameClauses(
            including: parsed.includeCameras, excluding: parsed.excludeCameras,
            sql: "p.exif_has = 1 AND \(matches("p.exif_camera"))"
        )
        addNameClauses(
            including: parsed.includeLenses, excluding: parsed.excludeLenses,
            sql: "p.exif_has = 1 AND \(matches("p.exif_lens"))"
        )

        // 6. Standard FilterBar facets
        for media in [filter.media, parsed.media] {
            switch media {
            case .all, nil: break
            case .photos: clauses.append("p.media = 'photo'")
            case .videos: clauses.append("p.media = 'video'")
            }
        }

        let filterGeo: Bool? = switch filter.geo {
        case .any: nil
        case .tagged: true
        case .untagged: false
        }
        for hasGeo in Set([filterGeo, parsed.hasGeo].compactMap { $0 }) {
            clauses.append("p.has_geo = ?")
            bindings.append(.int(hasGeo ? 1 : 0))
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
            bindings.append(.double(uploadedFrom.startOfDay.timeIntervalSince1970))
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
        func sql(for aspect: ParsedSearchQuery.Aspect) -> String {
            switch aspect {
            case .portrait: return "p.original_height > p.original_width"
            case .landscape: return "p.original_width > p.original_height"
            case .square: return "ABS(p.original_width - p.original_height) <= MAX(p.original_width, p.original_height) * 0.05"
            case .panorama: return "p.original_width >= p.original_height * 2"
            }
        }
        for aspect in parsed.includeAspects { clauses.append(sql(for: aspect)) }
        for aspect in parsed.excludeAspects { clauses.append(Self.negated(sql(for: aspect))) }

        for (filters, column) in [
            (parsed.focalLength, "p.exif_focal"),
            (parsed.aperture, "p.exif_aperture"),
            (parsed.iso, "p.exif_iso"),
            (parsed.year, "p.date_taken_year"),
            (parsed.views, "p.views"),
            (parsed.faves, "p.faves"),
            (parsed.comments, "p.comments"),
            (parsed.width, "p.original_width"),
            (parsed.height, "p.original_height"),
        ] {
            for filter in filters {
                clauses.append(Self.numericClause(filter, column: column, bindings: &bindings))
            }
        }

        // 8. Ordering (NULLs naturally sort last in DESC; NULLS LAST on ASC allows clean index-friendly plans)
        let orderSQL: String
        switch filter.sort {
        case .dateTakenDesc:
            orderSQL = "ORDER BY p.date_taken DESC, p.id DESC"
        case .dateTakenAsc:
            orderSQL = "ORDER BY p.date_taken ASC NULLS LAST, p.id ASC"
        case .datePostedDesc:
            orderSQL = "ORDER BY p.date_uploaded DESC, p.id DESC"
        case .datePostedAsc:
            orderSQL = "ORDER BY p.date_uploaded ASC NULLS LAST, p.id ASC"
        case .interestingnessDesc:
            orderSQL = "ORDER BY p.faves DESC, p.views DESC, p.date_uploaded DESC"
        case .viewsDesc:
            orderSQL = "ORDER BY p.views DESC, p.date_uploaded DESC"
        case .relevance:
            orderSQL = usedFTS
                ? "ORDER BY bm25(photos_fts, 10.0, 4.0, 8.0, 3.0, 3.0, 5.0), p.date_uploaded DESC"
                : "ORDER BY p.date_uploaded DESC, p.id DESC"
        case nil:
            if case .album = scope {
                orderSQL = usedFTS
                    ? "ORDER BY bm25(photos_fts, 10.0, 4.0, 8.0, 3.0, 3.0, 5.0), ap_scope.position ASC"
                    : "ORDER BY ap_scope.position ASC"
            } else if usedFTS {
                orderSQL = "ORDER BY bm25(photos_fts, 10.0, 4.0, 8.0, 3.0, 3.0, 5.0), p.date_uploaded DESC"
            } else {
                orderSQL = "ORDER BY p.date_uploaded DESC, p.id DESC"
            }
        }

        let joinSQL = joins.joined(separator: " ")
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        return BuiltSearchQuery(joinSQL: joinSQL, whereSQL: whereSQL, orderSQL: orderSQL, bindings: bindings)
    }

    /// Executes an instant local SQLite + FTS5 query honoring every filter and structured token,
    /// regardless of whether the scope is Photostream, an Album, or "Not in an album".
    public func search(
        scope: IndexScope = .all,
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = 200,
        offset: Int = 0,
        includeTotal: Bool = true
    ) throws -> LocalSearchResult {
        let start = CFAbsoluteTimeGetCurrent()
        let db = try connection()
        let safeLimit = max(0, limit)
        let safeOffset = max(0, offset)
        let built = buildSearchQuery(scope: scope, filter: filter)

        let total: Int
        if includeTotal {
            let countSQL = "SELECT COUNT(*) FROM photos p \(built.joinSQL) \(built.whereSQL);"
            let countStmt = try prepare(db, countSQL)
            defer { sqlite3_finalize(countStmt) }
            bindAll(countStmt, built.bindings)
            total = (try stepOptionalRow(db, countStmt)) ? Int(sqlite3_column_int64(countStmt, 0)) : 0

            if total == 0 || safeOffset >= total || safeLimit == 0 {
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                return LocalSearchResult(photos: [], total: total, durationMs: elapsedMs)
            }
        } else {
            if safeLimit == 0 {
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                return LocalSearchResult(photos: [], total: 0, durationMs: elapsedMs)
            }
            total = 0
        }

        let selectSQL = """
            SELECT \(Self.prefixedPhotoColumns)
            FROM photos p
            \(built.joinSQL)
            \(built.whereSQL)
            \(built.orderSQL)
            LIMIT ? OFFSET ?;
        """
        let selectStmt = try prepare(db, selectSQL)
        defer { sqlite3_finalize(selectStmt) }
        bindAll(selectStmt, built.bindings + [.int(Int64(safeLimit)), .int(Int64(safeOffset))])

        let decoder = JSONDecoder()
        var photos: [Photo] = []
        photos.reserveCapacity(includeTotal ? min(safeLimit, total) : min(safeLimit, 512))
        while try stepOptionalRow(db, selectStmt) {
            photos.append(decodePhoto(from: selectStmt, decoder: decoder))
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return LocalSearchResult(
            photos: photos,
            total: includeTotal ? total : photos.count,
            durationMs: elapsedMs
        )
    }

    // MARK: - Diagnostics (Internal for Tests)

    internal func schemaVersionValue() throws -> Int32 {
        let db = try connection()
        return Int32(try querySingleInt(db, "PRAGMA user_version;"))
    }

    internal func explainSearchPlan(
        scope: IndexScope = .all,
        filter: PhotoFilter = PhotoFilter(),
        limit: Int = 200,
        offset: Int = 0
    ) throws -> [String] {
        let db = try connection()
        let built = buildSearchQuery(scope: scope, filter: filter)
        let sql = """
            EXPLAIN QUERY PLAN
            SELECT \(Self.prefixedPhotoColumns)
            FROM photos p
            \(built.joinSQL)
            \(built.whereSQL)
            \(built.orderSQL)
            LIMIT ? OFFSET ?;
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        bindAll(stmt, built.bindings + [.int(Int64(max(0, limit))), .int(Int64(max(0, offset)))])
        var details: [String] = []
        while try stepOptionalRow(db, stmt) {
            details.append(columnText(stmt, 3))
        }
        return details
    }

    internal func explainQueryPlan(_ sql: String, textBindings: [String] = []) throws -> [String] {
        let db = try connection()
        let stmt = try prepare(db, "EXPLAIN QUERY PLAN \(sql)")
        defer { sqlite3_finalize(stmt) }
        for (idx, val) in textBindings.enumerated() {
            bindText(stmt, Int32(idx + 1), val)
        }
        var details: [String] = []
        while try stepOptionalRow(db, stmt) {
            details.append(columnText(stmt, 3))
        }
        return details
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
        original_secret, original_format, original_width, original_height, urls_json,
        date_taken_granularity, date_taken_unknown
    """

    private static let prefixedPhotoColumns = """
        p.id, p.owner_id, p.secret, p.server, p.farm, p.title, p.description,
        p.is_public, p.is_friend, p.is_family, p.tags_json,
        p.views, p.faves, p.comments, p.license, p.media,
        p.date_taken, p.date_uploaded, p.latitude, p.longitude,
        p.original_secret, p.original_format, p.original_width, p.original_height, p.urls_json,
        p.date_taken_granularity, p.date_taken_unknown
    """

    private static let photoColumnCount: Int32 = 27

    private func refreshFTS(_ db: OpaquePointer, photoID: String) throws {
        let delFTS = try prepare(db, Self.deleteFTSSQL)
        defer { sqlite3_finalize(delFTS) }
        bindText(delFTS, 1, photoID)
        try stepDone(db, delFTS)

        let insFTS = try prepare(db, Self.insertFTSSQL)
        defer { sqlite3_finalize(insFTS) }
        bindText(insFTS, 1, photoID)
        try stepDone(db, insFTS)
    }

    private func decodeAlbum(from stmt: OpaquePointer, startIndex base: Int32) -> Album {
        Album(
            id: columnText(stmt, base + 0),
            title: columnText(stmt, base + 1),
            description: columnText(stmt, base + 2),
            photoCount: Int(sqlite3_column_int64(stmt, base + 3)),
            videoCount: Int(sqlite3_column_int64(stmt, base + 4)),
            primaryPhotoID: columnText(stmt, base + 5),
            secret: columnText(stmt, base + 6),
            server: columnText(stmt, base + 7),
            dateUpdated: columnOptionalDouble(stmt, base + 8).map { Date(timeIntervalSince1970: $0) }
        )
    }

    private static func buildFTSMatchExpression(_ terms: [String], joiner: String = " AND ") -> String {
        var parts: [String] = []
        for term in terms {
            let cleaned = term
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // A term with no letters or digits ("&" in "Black & White") yields no FTS5 tokens,
            // and ANDing an empty phrase would match nothing at all.
            guard cleaned.unicodeScalars.contains(where: isIndexed) else { continue }
            let escaped = cleaned.replacingOccurrences(of: "\"", with: "\"\"")
            if cleaned.contains(where: \.isWhitespace) {
                parts.append("\"\(escaped)\"")
            } else {
                parts.append("\"\(escaped)\"*")
            }
        }
        return parts.joined(separator: joiner)
    }

    /// Whether FTS5's tokenizer keeps a character. `CharacterSet.alphanumerics` also has combining
    /// marks, such as the invisible one that ends many emoji.
    private static func isIndexed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .privateUse:
            return true
        default:
            return false
        }
    }

    private static func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Computes the smallest string strictly greater than every string starting with `prefix`
    /// under UTF-8 binary collation, enabling indexed `col >= prefix AND col < upper` range scans.
    private static func prefixUpperBound(_ prefix: String) -> String? {
        var scalars = Array(prefix.unicodeScalars)
        while let last = scalars.popLast() {
            var nextValue = last.value + 1
            if nextValue == 0xD800 { nextValue = 0xE000 }
            if nextValue <= 0x10FFFF, let nextScalar = UnicodeScalar(nextValue) {
                scalars.append(nextScalar)
                return String(String.UnicodeScalarView(scalars))
            }
        }
        return nil
    }

    private static func chunked<T>(_ items: [T], size: Int) -> [ArraySlice<T>] {
        guard !items.isEmpty, size > 0 else { return [] }
        var slices: [ArraySlice<T>] = []
        slices.reserveCapacity((items.count + size - 1) / size)
        var start = 0
        while start < items.count {
            let end = min(start + size, items.count)
            slices.append(items[start..<end])
            start = end
        }
        return slices
    }

    private static func placeholders(count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private static func deduplicatedPreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        return items.filter { seen.insert($0).inserted }
    }

    /// SQL that is true whenever `condition` isn't, including when unknown values make it NULL.
    private static func negated(_ condition: String) -> String {
        "NOT COALESCE((\(condition)), 0)"
    }

    private static func numericClause(_ filter: NumericFilter, column: String, bindings: inout [SQLBinding]) -> String {
        func compare(_ sqlOperator: String, _ value: Double) -> String {
            bindings.append(.double(value))
            return "\(column) \(sqlOperator) ?"
        }
        switch filter {
        case let .equal(v): return compare("=", v)
        case let .greaterThan(v): return compare(">", v)
        case let .greaterOrEqual(v): return compare(">=", v)
        case let .lessThan(v): return compare("<", v)
        case let .lessOrEqual(v): return compare("<=", v)
        case let .range(low, high):
            bindings.append(contentsOf: [.double(low), .double(high)])
            return "\(column) BETWEEN ? AND ?"
        case let .not(inner):
            return negated(numericClause(inner, column: column, bindings: &bindings))
        }
    }

    private static func localDayToGMT(_ date: Date, endOfDay: Bool) -> Date {
        let c = localGregorianCalendar.dateComponents([.year, .month, .day], from: date)
        return gmtCalendar.date(from: DateComponents(
            timeZone: .gmt,
            year: c.year, month: c.month, day: c.day,
            hour: endOfDay ? 23 : 0,
            minute: endOfDay ? 59 : 0,
            second: endOfDay ? 59 : 0
        )) ?? date
    }

    private static func extractExifFields(_ entries: [ExifEntry]) -> (camera: String, lens: String, focal: Double?, aperture: Double?, iso: Int?) {
        var make: String?
        var model: String?
        var lens: String?
        var lensPriority = Int.max
        var focalRaw: String?
        var focalPriority = Int.max
        var apertureRaw: String?
        var aperturePriority = Int.max
        var isoRaw: String?
        var isoPriority = Int.max

        for entry in entries {
            switch entry.tag {
            case "Make":
                if make == nil {
                    make = entry.displayValue.trimmingCharacters(in: .whitespaces)
                }
            case "Model":
                if model == nil {
                    model = entry.displayValue.trimmingCharacters(in: .whitespaces)
                }
            case "LensModel":
                if lensPriority > 0 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { lens = val; lensPriority = 0 }
                }
            case "Lens":
                if lensPriority > 1 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { lens = val; lensPriority = 1 }
                }
            case "LensType":
                if lensPriority > 2 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { lens = val; lensPriority = 2 }
                }
            case "LensID":
                if lensPriority > 3 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { lens = val; lensPriority = 3 }
                }
            case "LensSpec":
                if lensPriority > 4 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { lens = val; lensPriority = 4 }
                }
            case "FocalLength":
                if focalPriority > 0 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { focalRaw = val; focalPriority = 0 }
                }
            case "FocalLengthIn35mmFormat":
                if focalPriority > 1 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { focalRaw = val; focalPriority = 1 }
                }
            case "FNumber":
                if aperturePriority > 0 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { apertureRaw = val; aperturePriority = 0 }
                }
            case "ApertureValue":
                if aperturePriority > 1 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { apertureRaw = val; aperturePriority = 1 }
                }
            case "MaxApertureValue":
                if aperturePriority > 2 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { apertureRaw = val; aperturePriority = 2 }
                }
            case "ISO":
                if isoPriority > 0 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { isoRaw = val; isoPriority = 0 }
                }
            case "ISOSpeedRatings":
                if isoPriority > 1 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { isoRaw = val; isoPriority = 1 }
                }
            case "ISOSetting":
                if isoPriority > 2 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { isoRaw = val; isoPriority = 2 }
                }
            case "RecommendedExposureIndex":
                if isoPriority > 3 {
                    let val = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { isoRaw = val; isoPriority = 3 }
                }
            default:
                break
            }
        }

        let modelStr = model ?? ""
        let camera = modelStr.isEmpty ? "" : MetadataAnalyzer.cameraName(make: make ?? "", model: modelStr)
        let focal = focalRaw.flatMap(MetadataAnalyzer.numericValue)
        let aperture = apertureRaw
            .map { $0.replacingOccurrences(of: "f/", with: "", options: .caseInsensitive) }
            .flatMap(MetadataAnalyzer.numericValue)
        let iso = isoRaw.flatMap { Int($0.filter(\.isNumber)) }
        return (camera, lens ?? "", focal, aperture, iso)
    }

    func allPhotoIDs() throws -> Set<String> {
        let db = try connection()
        let stmt = try prepare(db, "SELECT id FROM photos;")
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while try stepOptionalRow(db, stmt) {
            ids.insert(columnText(stmt, 0))
        }
        return ids
    }

    // MARK: - Low-level SQLite wrappers

    private func failure(_ db: OpaquePointer, _ code: Int32, message: String? = nil) -> LibraryIndexError {
        let error = LibraryIndexError.sqlite(code: code, message: message ?? String(cString: sqlite3_errmsg(db)))
        if error.isDamage, fileURL != nil { isDamaged = true }
        return error
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) }
            sqlite3_free(errMsg)
            throw failure(db, rc, message: msg)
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
            throw failure(db, rc)
        }
        return stmt
    }

    private func stepDone(_ db: OpaquePointer, _ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw failure(db, rc)
        }
    }

    /// Steps a prepared statement once, returning `true` for `SQLITE_ROW`, `false` for `SQLITE_DONE`,
    /// and throwing `LibraryIndexError.sqlite` on any error status (`SQLITE_ERROR`, `SQLITE_CORRUPT`, `SQLITE_BUSY`, etc.).
    private func stepOptionalRow(_ db: OpaquePointer, _ stmt: OpaquePointer) throws -> Bool {
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw failure(db, rc)
    }

    private func querySingleInt(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        guard try stepOptionalRow(db, stmt) else { return 0 }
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
        var copy = value
        copy.withUTF8 { buf in
            if let base = buf.baseAddress, !buf.isEmpty {
                base.withMemoryRebound(to: CChar.self, capacity: buf.count) { cPtr in
                    _ = sqlite3_bind_text(stmt, idx, cPtr, Int32(clamping: buf.count), Self.transient)
                }
            } else {
                _ = sqlite3_bind_text(stmt, idx, "", 0, Self.transient)
            }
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
}

// MARK: - Reading Rows

private func decodePhoto(from stmt: OpaquePointer, decoder: JSONDecoder) -> Photo {
    let tags = decodeColumn(stmt, 10, decoder: decoder, fast: CompactJSON.stringArray) ?? []
    let urls = decodeColumn(stmt, 24, decoder: decoder, fast: CompactJSON.stringMap) ?? [:]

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
        dateTakenGranularity: Int(sqlite3_column_int64(stmt, 25)),
        isDateTakenUnknown: sqlite3_column_int64(stmt, 26) != 0,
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

private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
    guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
    let length = Int(sqlite3_column_bytes(stmt, idx))
    guard length > 0 else { return "" }
    let buffer = UnsafeBufferPointer(start: ptr, count: length)
    return String(decoding: buffer, as: UTF8.self)
}

/// Decodes a JSON text column in place, using `JSONDecoder` only when `fast` declines the input.
private func decodeColumn<Value: Decodable>(
    _ stmt: OpaquePointer,
    _ idx: Int32,
    decoder: JSONDecoder,
    fast: (UnsafeBufferPointer<UInt8>) -> Value?
) -> Value? {
    guard let ptr = sqlite3_column_text(stmt, idx) else { return nil }
    let bytes = UnsafeBufferPointer(start: ptr, count: Int(sqlite3_column_bytes(stmt, idx)))
    return fast(bytes) ?? (try? decoder.decode(Value.self, from: Data(bytes)))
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
