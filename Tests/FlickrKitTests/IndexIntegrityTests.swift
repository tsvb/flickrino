import Foundation
import SQLite3
import Synchronization
import Testing
@testable import FlickrKit

/// Overwrites the first page of the photos table, so that the index opens but can't be read.
func damagePhotosTable(at url: URL) throws {
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    // In case the index still has the file open: this moves everything into it, so that the damage is seen.
    sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
    var statement: OpaquePointer?
    #expect(sqlite3_prepare_v2(db, "SELECT rootpage FROM sqlite_master WHERE name = 'photos';", -1, &statement, nil) == SQLITE_OK)
    #expect(sqlite3_step(statement) == SQLITE_ROW)
    let page = Int(sqlite3_column_int64(statement, 0))
    sqlite3_finalize(statement)
    sqlite3_close(db)

    var bytes = try Data(contentsOf: url)
    let size = Int(bytes[16]) << 8 | Int(bytes[17])
    bytes.replaceSubrange((page - 1) * size..<page * size, with: Data(repeating: 0xFF, count: size))
    try bytes.write(to: url)
}

@Suite("Library index integrity")
struct IndexIntegrityTests {
    private func withDatabase(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder.appendingPathComponent("library.sqlite"))
    }

    private func files(beside url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
    }

    private func analysis(_ photo: Photo) -> VisionResult {
        VisionResult(
            photo: photo,
            analysis: VisionAnalysis(summary: "Paid for", suggestedTitle: "", suggestedTags: [], subjects: [], quality: "", notes: ""),
            error: nil, model: "m", inputTokens: 1, outputTokens: 1
        )
    }

    @Test("A reply requested before a photo was deleted doesn't bring it back")
    func deletedPhotoStaysGone() async throws {
        let index = LibraryIndex(inMemory: true)
        let requestedAt = Date()
        try await index.upsertPhotos([Photo(id: "1"), Photo(id: "2")])
        try await index.deletePhotos(["1"])

        try await index.upsertPhotos([Photo(id: "1"), Photo(id: "2")], requestedAt: requestedAt)
        #expect(try await index.allPhotoIDs() == ["2"])
        try await index.upsertPhotos([Photo(id: "1")], requestedAt: Date())
        #expect(try await index.allPhotoIDs() == ["1", "2"])
    }

    // MARK: Damage

    @Test("A file that is not a database is set aside, replaced, and reported once, even after a relaunch")
    func replacesDamagedFile() async throws {
        try await withDatabase { url in
            let garbage = Data(repeating: 0x5A, count: 8_192)
            try garbage.write(to: url)
            try Data("old log".utf8).write(to: URL(fileURLWithPath: url.path + "-wal"))

            #expect(try await LibraryIndex(fileURL: url).stats().photoCount == 0)
            let index = LibraryIndex(fileURL: url)
            try await index.upsertPhotos([Photo(id: "1")])
            let copy = try #require(try await index.takeDamagedCopyURL())
            #expect(try Data(contentsOf: copy) == garbage)
            #expect(FileManager.default.fileExists(atPath: copy.path + "-wal"))
            #expect(try await index.takeDamagedCopyURL() == nil)
            #expect(try await index.stats().photoCount == 1)
        }
    }

    @Test("Damage found while the index is in use starts a new file the next time")
    func replacesFileDamagedInUse() async throws {
        try await withDatabase { url in
            do {
                let index = LibraryIndex(fileURL: url)
                try await index.upsertPhotos([Photo(id: "1")])
            }
            try damagePhotosTable(at: url)

            let index = LibraryIndex(fileURL: url)
            await #expect(throws: LibraryIndexError.self) { try await index.stats() }
            #expect(try await index.stats().photoCount == 0)
            #expect(try await index.takeDamagedCopyURL() != nil)
        }
    }

    @Test("AI results outside the damaged part are carried over, for the same account only")
    func salvagesAnalyses() async throws {
        try await withDatabase { url in
            let photos = (100..<400).map { Photo(id: String($0), secret: "marker\($0)", description: String(repeating: "x", count: 400)) }
            do {
                let index = LibraryIndex(fileURL: url)
                try await index.upsertPhotos(photos)
                try await index.saveVisionResults(photos.map(analysis))
                try await index.setMetaValue("me", for: "user_id")
                try await index.setMetaValue("100", for: "last_full_sync")
            }
            var bytes = try Data(contentsOf: url)
            let size = Int(bytes[16]) << 8 | Int(bytes[17])
            let page = try #require(bytes.range(of: Data("marker250".utf8))).lowerBound / size
            bytes.replaceSubrange(page * size..<(page + 1) * size, with: Data(repeating: 0xFF, count: size))
            try bytes.write(to: url)

            let index = LibraryIndex(fileURL: url)
            await #expect(throws: LibraryIndexError.self) { try await index.loadVisionResults() }
            let kept = try await index.loadVisionResults()
            #expect(kept["100"]?.analysis?.summary == "Paid for" && kept["399"] != nil)
            #expect(kept["250"] == nil && kept.count > 250)
            #expect(try await index.metaValue(for: LibraryIndex.salvagedUserKey) == "me")
            #expect(try await !index.stats().isPopulated)
        }
    }

    @Test("What is true of one file isn't recorded in the file that replaces it")
    func recordsOnlyInSameFile() async throws {
        try await withDatabase { url in
            let index = LibraryIndex(fileURL: url)
            try await index.upsertPhotos([Photo(id: "1")])
            let revision = await index.fileRevision
            try await index.setMetaValue("1", for: "last_full_sync", ifFileIs: revision)
            #expect(try await index.stats().lastFullSync != nil)

            let reports = Mutex(0)
            await index.setDamageHandler { reports.withLock { $0 += 1 } }
            try damagePhotosTable(at: url)
            await #expect(throws: LibraryIndexError.self) { try await index.stats() }
            #expect(reports.withLock { $0 } == 1)
            do {
                try await index.setMetaValue("1", for: "last_full_sync", ifFileIs: revision)
                Issue.record("Recorded in the new file")
            } catch let error as LibraryIndexError {
                #expect(error.isDamage)
            }
            #expect(try await index.stats().lastFullSync == nil)
        }
    }

    @Test("A locked index is an error, not damage")
    func lockedIsNotDamaged() async throws {
        #expect(!LibraryIndexError.sqlite(code: SQLITE_BUSY, message: "").isDamage)
        #expect(!LibraryIndexError.sqlite(code: SQLITE_FULL, message: "").isDamage)
        #expect(!LibraryIndexError.sqlite(code: SQLITE_IOERR, message: "").isDamage)
        #expect(LibraryIndexError.sqlite(code: SQLITE_CORRUPT, message: "").isDamage)
        #expect(LibraryIndexError.sqlite(code: SQLITE_NOTADB, message: "").isDamage)
    }

    @Test("Clearing removes a damaged file and every copy set aside earlier")
    func clearRemovesDamagedFiles() async throws {
        try await withDatabase { url in
            let secret = Data(String(repeating: "private title ", count: 500).utf8)
            try secret.write(to: url)
            _ = try await LibraryIndex(fileURL: url).stats()
            try secret.write(to: url)
            try? FileManager.default.removeItem(atPath: url.path + "-wal")
            #expect(try files(beside: url).contains { $0.contains("damaged") })

            let index = LibraryIndex(fileURL: url)
            try await index.clear()
            #expect(try !files(beside: url).contains { $0.contains("damaged") })
            for name in try files(beside: url) {
                let data = try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent(name))
                #expect(data.range(of: Data("private title".utf8)) == nil)
            }
            #expect(try await index.takeDamagedCopyURL() == nil)
        }
    }

    // MARK: Writes

    @Test("A page requested before an edit does not undo it, and a wrong clock does not freeze a photo")
    func syncKeepsNewerEdit() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([Photo(id: "1", title: "Old", tags: ["old"])])
        let requestedAt = Date()
        try await Task.sleep(for: .milliseconds(5))
        try await index.updatePhotoMeta(photoID: "1", title: "Edited", description: "")
        try await index.updatePhotoTags(photoID: "1", tags: ["edited"])

        let page = [Photo(id: "1", title: "Old", tags: ["old"]), Photo(id: "2", title: "New")]
        try await index.upsertPhotos(page, requestedAt: requestedAt)
        #expect(try await index.photo(id: "1")?.title == "Edited")
        #expect(try await index.tagCounts().map(\.tag) == ["edited"])
        #expect(try await index.photo(id: "2") != nil)

        try await Task.sleep(for: .milliseconds(5))
        try await index.upsertPhotos([Photo(id: "1", title: "Later")], requestedAt: Date())
        #expect(try await index.photo(id: "1")?.title == "Later")
    }

    /// Runs SQL in a second connection and returns its rows as text, one line per row.
    @discardableResult
    private func query(_ url: URL, _ sql: String) throws -> [String] {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, "\(sql)")
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        while true {
            let result = sqlite3_step(statement)
            guard result == SQLITE_ROW else {
                #expect(result == SQLITE_DONE, "\(sql)")
                return rows
            }
            rows.append((0..<sqlite3_column_count(statement)).map {
                sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? "NULL"
            }.joined(separator: "|"))
        }
    }

    /// Everything that is derived from what Flickr says about a photo.
    private func derivedRows(_ url: URL) throws -> [String] {
        try query(url, """
            SELECT p.id, p.title_norm, p.tags_text, p.tag_count, p.date_taken_year, p.has_geo, p.views, p.faves, p.comments,
                   f.title, f.description, f.tags
            FROM photos p LEFT JOIN photos_fts f ON f.rowid = p.rowid ORDER BY p.id;
        """) + query(url, "SELECT photo_id, tag_lower, tag_raw FROM photo_tags ORDER BY 1, 2;")
    }

    @Test("Updating photos leaves the same index as storing them for the first time")
    func updatesLikeFreshIndex() async throws {
        try await withDatabase { url in
            let index = LibraryIndex(fileURL: url)
            var library: [String: Photo] = [:]
            for _ in 1...60 {
                var batch: [Photo] = []
                for id in 1...20 where Int.random(in: 0..<3) > 0 {
                    var photo = library["\(id)"] ?? Photo(id: "\(id)", originalSecret: "o", originalFormat: "jpg")
                    for _ in 0..<Int.random(in: 0...2) {
                        switch Int.random(in: 0..<11) {
                        case 0: photo.title = ["Boat", "boat ", "IMG_0001.jpg", ""].randomElement()!
                        case 1: photo.description = ["", "Low tide", "High tide"].randomElement()!
                        case 2: photo.tags = [["sea"], ["Sea", "sea"], ["sea", "new york"], [], ["!!", " "]].randomElement()!
                        case 3: photo.views += 1
                        case 4: photo.faves += 1
                        case 5: photo.comments += 1
                        case 6: photo.dateTaken = [nil, Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 1e9)].randomElement()!
                        case 7: (photo.latitude, photo.longitude) = [(nil, nil), (1, 2), (3, 4)].randomElement()!
                        case 8: photo.isPublic.toggle()
                        case 9: photo.urls = [[:], ["z": "https://live.staticflickr.com/1/1_a_z.jpg"]].randomElement()!
                        default: photo.isDateTakenUnknown.toggle()
                        }
                    }
                    library[photo.id] = photo
                    // Flickr leaves the original out for some replies, and it is kept.
                    if Bool.random() { (photo.originalSecret, photo.originalFormat) = (nil, nil) }
                    batch.append(photo)
                }
                try await index.upsertPhotos(batch, requestedAt: Date())
            }

            let freshURL = url.deletingLastPathComponent().appendingPathComponent("fresh.sqlite")
            let fresh = LibraryIndex(fileURL: freshURL)
            try await fresh.upsertPhotos(Array(library.values))
            #expect(try derivedRows(url) == derivedRows(freshURL))
            for photo in library.values { #expect(try await index.photo(id: photo.id) == photo) }
            try query(url, "INSERT INTO photos_fts(photos_fts) VALUES('integrity-check');")
        }
    }

    @Test("Reading an unchanged photo again repairs its search data", arguments: [
        "DELETE FROM photos_fts;",
        "UPDATE photos_fts SET title = 'Wrong';",
        "UPDATE photos_fts SET vision_text = 'Wrong';",
        "DELETE FROM photo_tags;",
        "UPDATE photo_tags SET tag_lower = 'wrong' WHERE tag_lower = 'sea';",
        "INSERT INTO photo_tags VALUES ('extra', 'extra', '1');",
        "UPDATE photos SET title_norm = 'wrong', tags_text = 'wrong';",
        "UPDATE photos SET date_taken_year = NULL;",
        "UPDATE photos SET tag_count = 9, has_geo = 0;",
    ])
    func repairsSearchData(damage: String) async throws {
        try await withDatabase { url in
            let photo = Photo(
                id: "1", title: "Boat", description: "Low tide", tags: ["Sea", "new york"],
                dateTaken: Date(timeIntervalSince1970: 1e9), latitude: 1, longitude: 2
            )
            let index = LibraryIndex(fileURL: url)
            try await index.upsertPhotos([photo])
            try await index.saveVisionResult(analysis(photo))
            let search = "SELECT * FROM photos_fts;"
            let before = try derivedRows(url) + query(url, search)
            try query(url, damage)
            #expect(try derivedRows(url) + query(url, search) != before)

            try await index.upsertPhotos([photo], requestedAt: Date())
            #expect(try derivedRows(url) + query(url, search) == before)
        }
    }

    @Test("Reading photos again whose counts alone changed doesn't write their search data, which is slow")
    func skipsUnchangedSearchData() async throws {
        try await withDatabase { url in
            let index = LibraryIndex(fileURL: url)
            var photos = (1...50).map { Photo(id: "\($0)", title: "Boat \($0)", tags: ["sea", "tag\($0)"]) }
            try await index.upsertPhotos(photos)
            // Every write to the search index changes its blocks.
            let blocks = "SELECT id, hex(block) FROM photos_fts_data ORDER BY id;"
            let before = try query(url, blocks)
            for i in photos.indices { photos[i].views += 1 }
            try await index.upsertPhotos(photos, requestedAt: Date())
            #expect(try query(url, blocks) == before)
            #expect(try await index.photo(id: "50")?.views == 1)

            photos[0].title = "Ship"
            try await index.upsertPhotos(photos, requestedAt: Date())
            #expect(try query(url, blocks) != before)
        }
    }

    @Test("Reading an unchanged photo again still protects it from older replies and from pruning")
    func unchangedPhotoCountsAsRead() async throws {
        let index = LibraryIndex(inMemory: true)
        let photo = Photo(id: "1", title: "Current")
        try await index.upsertPhotos([photo])
        try await Task.sleep(for: .milliseconds(5))
        let earlier = Date()
        try await Task.sleep(for: .milliseconds(5))
        try await index.upsertPhotos([photo], requestedAt: Date())
        #expect(try await index.photoIDs(notIn: [], lastWrittenBefore: earlier).isEmpty)

        try await index.upsertPhotos([Photo(id: "1", title: "Older")], requestedAt: earlier)
        #expect(try await index.photo(id: "1")?.title == "Current")
        // Counts obey the same rule.
        var seen = photo
        seen.views = 7
        try await index.upsertPhotos([seen], requestedAt: earlier)
        #expect(try await index.photo(id: "1")?.views == 0)
        try await index.upsertPhotos([seen], requestedAt: Date())
        #expect(try await index.photo(id: "1")?.views == 7)
    }

    @Test("A row dated in the future is still refreshed and pruned")
    func ignoresFutureDates() async throws {
        try await withDatabase { url in
            let index = LibraryIndex(fileURL: url)
            try await index.upsertPhotos([Photo(id: "1", title: "Old")])
            var db: OpaquePointer?
            #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
            #expect(sqlite3_exec(db, "UPDATE photos SET updated_at = 9999999999;", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)

            #expect(try await index.photoIDs(notIn: [], lastWrittenBefore: Date()) == ["1"])
            try await index.upsertPhotos([Photo(id: "1", title: "New")], requestedAt: Date())
            #expect(try await index.photo(id: "1")?.title == "New")
        }
    }

    @Test("An analysis of a photo the index lacks is kept, without passing for the library or outranking sync")
    func savesAnalysisOfUnknownPhoto() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([Photo(id: "2", title: "Current")])
        try await index.saveVisionResults([
            analysis(Photo(id: "1", title: "Not indexed yet")), analysis(Photo(id: "2", title: "Older copy")),
        ])
        #expect(try await Set(index.loadVisionResults().keys) == ["1", "2"])
        #expect(try await index.photo(id: "2")?.title == "Current")
        #expect(try await !index.stats().isPopulated)

        try await index.upsertPhotos([Photo(id: "1", title: "From sync")], requestedAt: Date().addingTimeInterval(-60))
        #expect(try await index.photo(id: "1")?.title == "From sync")
        #expect(try await index.loadVisionResults()["1"]?.analysis?.summary == "Paid for")
    }

    @Test("An analysis from another account does not bring its photo along")
    func ignoresOtherAccountsAnalysis() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.setMetaValue("me", for: "user_id")
        try await index.saveVisionResults([analysis(Photo(id: "1", ownerID: "other"))])
        #expect(try await index.photo(id: "1") == nil)
    }

    @Test("A photo's fingerprint is dropped when its image changes, and only then")
    func dropsStaleFingerprint() async throws {
        let index = LibraryIndex(inMemory: true)
        let original = Photo(id: "1", secret: "aaa", server: "9", urls: ["n": "https://live.staticflickr.com/9/1_aaa_n.jpg"])
        try await index.upsertPhotos([original])
        try await index.saveEmbeddings(["1": .init(revision: 2, vector: [1, 0])])

        var renamed = original
        renamed.title = "Renamed"
        renamed.urls = [:] // As returned by getInfo; the address is then built from the same parts.
        try await index.upsertPhotos([renamed])
        #expect(try await index.loadEmbeddings().count == 1)

        var replaced = original
        replaced.secret = "bbb"
        replaced.urls = ["n": "https://live.staticflickr.com/9/1_bbb_n.jpg"]
        try await index.upsertPhotos([replaced])
        #expect(try await index.loadEmbeddings().isEmpty)
    }

    @Test("A place name is saved only where the photo still is")
    func placeOfMovedPhoto() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "1", latitude: 35.0, longitude: 135.7), Photo(id: "2", latitude: 48.85, longitude: 2.35), Photo(id: "3"),
        ])
        let kyoto = PlaceInfo(city: "Kyoto", country: "Japan")
        let lookedUp = GeoCoordinate(latitude: 35.0, longitude: 135.7)
        try await index.updatePlaces(
            ["1": kyoto, "2": kyoto, "3": kyoto], lookedUpAt: ["1": lookedUp, "2": lookedUp, "3": lookedUp]
        )
        #expect(try await index.placeInfo(for: "1") == kyoto)
        #expect(try await index.placeInfo(for: "2") == nil)
        #expect(try await index.placeInfo(for: "3") == nil)
    }

    @Test("How exact a capture date is survives a round trip and a date edit")
    func storesGranularity() async throws {
        let listed = Photo(json: JSONValue(["id": "1", "datetaken": "1965-01-01 00:00:00", "datetakengranularity": "6"]))
        let info = Photo(infoJSON: JSONValue([
            "id": "1", "dates": ["taken": "1965-01-01 00:00:00", "takengranularity": 8],
        ] as [String: Any]))
        #expect(listed.dateTakenGranularity == 6)
        #expect(info.dateTakenGranularity == 8)

        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([listed])
        #expect(try await index.photo(id: "1") == listed)
        try await index.updatePhotoDates(photoID: "1", dateTaken: Date(timeIntervalSince1970: 0))
        #expect(try await index.photo(id: "1")?.dateTakenGranularity == 6)
        try await index.updatePhotoDates(photoID: "1", dateTaken: Date(timeIntervalSince1970: 0), dateTakenGranularity: 0)
        #expect(try await index.photo(id: "1")?.dateTakenGranularity == 0)
    }

    // MARK: Migration

    @Test("An index from an earlier version keeps everything but outdated fingerprints", arguments: [5, 6, 7])
    func migratesOlderIndex(version: Int) async throws {
        try await withDatabase { url in
            do {
                let index = LibraryIndex(fileURL: url)
                try await index.upsertPhotos([Photo(id: "1", title: "Kept", tags: ["tag"])])
                try await index.saveVisionResults([analysis(Photo(id: "1"))])
                try await index.replaceAlbums([Album(id: "a", title: "Album", photoCount: 1)])
                try await index.replaceAlbumMembership(albumID: "a", photoIDs: ["1"])
                try await index.saveEmbeddings(["1": .init(revision: 2, vector: [1, 0])])
                try await index.setMetaValue("100", for: "last_full_sync")
                try await index.setMetaValue("me", for: "user_id")
            }
            var db: OpaquePointer?
            #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
            let before7 = """
                ALTER TABLE photos DROP COLUMN date_taken_granularity;
                ALTER TABLE albums DROP COLUMN date_update;
                ALTER TABLE albums DROP COLUMN members_date_update;
                ALTER TABLE albums DROP COLUMN members_checked_at;
                ALTER TABLE albums DROP COLUMN members_stale;
            """
            #expect(sqlite3_exec(db, """
                ALTER TABLE photos DROP COLUMN date_taken_unknown;
                \(version < 7 ? before7 : "")
                PRAGMA user_version = \(version);
            """, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)

            let index = LibraryIndex(fileURL: url)
            #expect(try await index.photo(id: "1")?.title == "Kept")
            #expect(try await index.loadVisionResults()["1"]?.analysis?.summary == "Paid for")
            #expect(try await index.photoIDs(inAlbum: "a") == ["1"])
            #expect(try await index.loadEmbeddings().isEmpty == (version < 7))
            let stats = try await index.stats()
            // Read again in full, to learn how exact each capture date is.
            #expect(stats.isPopulated && stats.lastFullSync == nil && stats.staleAlbumCount == 0)
            #expect(try await index.takeDamagedCopyURL() == nil)
        }
    }
}
