import Foundation
import Testing
@testable import FlickrKit

/// True when Rosetta is translating this process, which makes it too slow for these time limits.
private let isTranslated: Bool = {
    var translated: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
}()

@Suite("Performance Regression Benchmarks", .enabled(if: !isTranslated, "Time limits assume native code"))
struct PerformanceRegressionTests {

    private static func makeSyntheticPhotos(count: Int) -> [Photo] {
        var photos: [Photo] = []
        photos.reserveCapacity(count)
        let baseUpload = 1_700_000_000.0
        for i in 0..<count {
            let lat = 35.0 + Double(i % 100) * 0.05
            let lon = -122.0 + Double((i / 100) % 100) * 0.05
            let photo = Photo(json: JSONValue([
                "id": String(10_000_000 + i),
                "owner": "99999@N01",
                "secret": "sec\(i)",
                "server": "65535",
                "title": "Photo Sunset Hike \(i)",
                "description": ["_content": "Golden hour landscape shot number \(i)"],
                "ispublic": i % 2,
                "tags": "landscape nature hike_\(i % 40) sunset",
                "views": i % 5000,
                "count_faves": i % 200,
                "datetaken": String(format: "2024-%02d-%02d %02d:%02d:%02d", (i % 12) + 1, (i % 28) + 1, i % 24, i % 60, i % 60),
                "dateupload": String(Int(baseUpload) + i * 10),
                "latitude": String(format: "%.5f", lat),
                "longitude": String(format: "%.5f", lon),
                "o_width": 4000,
                "o_height": 3000,
                "url_q": "https://live.staticflickr.com/65535/\(10_000_000 + i)_sec\(i)_q.jpg",
            ] as [String: Any]))
            photos.append(photo)
        }
        return photos
    }

    @Test("SQLite LibraryIndex scales cleanly to 10,000 photos with O(log N) FTS5, tags, and indexed search")
    func sqliteTenThousandPhotoScale() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-perf-db-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let index = LibraryIndex(fileURL: tmpDir.appendingPathComponent("library.sqlite"))
        let photos = Self.makeSyntheticPhotos(count: 10_000)

        let t0 = CFAbsoluteTimeGetCurrent()
        try await index.upsertPhotos(photos)
        let upsertElapsed = CFAbsoluteTimeGetCurrent() - t0
        #expect(upsertElapsed < 10.0, "Upserting 10k photos with FTS5 + photo_tags took \(upsertElapsed)s")

        let t1 = CFAbsoluteTimeGetCurrent()
        let browse = try await index.search(scope: .all, filter: PhotoFilter(), limit: 200, offset: 0)
        let browseElapsed = CFAbsoluteTimeGetCurrent() - t1
        #expect(browse.total == 10_000)
        #expect(browse.photos.count == 200)
        #expect(browseElapsed < 0.5, "Default browse query took \(browseElapsed)s")

        let t2 = CFAbsoluteTimeGetCurrent()
        var ftsFilter = PhotoFilter()
        ftsFilter.text = "sunset tag:hike_7"
        let fts = try await index.search(scope: .all, filter: ftsFilter, limit: 100, offset: 0)
        let ftsElapsed = CFAbsoluteTimeGetCurrent() - t2
        #expect(fts.total == 250)
        #expect(ftsElapsed < 0.5, "FTS5 + normalized tag query took \(ftsElapsed)s")

        let t3 = CFAbsoluteTimeGetCurrent()
        let counts = try await index.tagCounts()
        let tagElapsed = CFAbsoluteTimeGetCurrent() - t3
        #expect(counts.count == 43)
        #expect(tagElapsed < 0.5, "Normalized tagCounts() took \(tagElapsed)s")

        let t4 = CFAbsoluteTimeGetCurrent()
        let pins = try await index.geotaggedMapPins(limit: 10_000)
        let pinElapsed = CFAbsoluteTimeGetCurrent() - t4
        #expect(pins.count == 10_000)
        #expect(pinElapsed < 1.0, "Lightweight MapPin projection took \(pinElapsed)s")
    }

    @Test("DuplicateFinder tiled parallel cblas_sgemm handles 1,000 x 512 embeddings rapidly")
    func duplicateFinderBLASScale() {
        let count = 1_000
        let dims = 512
        let photos = Self.makeSyntheticPhotos(count: count)
        var embeddings: [String: [Float]] = [:]
        embeddings.reserveCapacity(count)

        // Generate 1,000 distinct pseudo-random L2-normalized vectors + 5 planted near-duplicates
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextFloat() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let bits = UInt32((state >> 32) & 0xFFFF)
            return (Float(bits) / 32768.0) - 1.0
        }

        for i in 0..<count {
            var v = [Float](repeating: 0, count: dims)
            for d in 0..<dims { v[d] = nextFloat() }
            embeddings[photos[i].id] = VisualFeatureExtractor.normalizeL2(v)
        }
        // Plant exact visual duplicate across tiles
        embeddings[photos[700].id] = embeddings[photos[10].id]
        embeddings[photos[950].id] = embeddings[photos[25].id]

        let t0 = CFAbsoluteTimeGetCurrent()
        let groups = DuplicateFinder.findGroups(
            photos: photos,
            embeddings: embeddings,
            options: DuplicateFinder.Options(sensitivity: .balanced, includeBursts: false)
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        #expect(elapsed < 3.0, "1,000x512 BLAS duplicate scan took \(elapsed)s")
        #expect(groups.contains { g in
            let ids = Set(g.photos.map(\.id))
            return ids.contains(photos[10].id) && ids.contains(photos[700].id)
        })
        #expect(groups.contains { g in
            let ids = Set(g.photos.map(\.id))
            return ids.contains(photos[25].id) && ids.contains(photos[950].id)
        })
    }

    @Test("PhotoMapClusterer clusters 50,000 geotagged photos within interactive frame budget")
    func mapClustererFiftyThousandScale() {
        let photos = Self.makeSyntheticPhotos(count: 50_000)
        let t0 = CFAbsoluteTimeGetCurrent()
        let clusters = PhotoMapClusterer.cluster(
            photos: photos,
            visibleRegion: GeoRegion.world,
            gridColumns: 13,
            gridRows: 9
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        #expect(!clusters.isEmpty)
        #expect(clusters.reduce(0) { $0 + $1.photos.count } == 50_000)
        #expect(elapsed < 1.5, "Clustering 50k photos took \(elapsed)s")
    }

    @Test("GPXParser and GPXMatcher handle 50,000 track points without ISO8601DateFormatter churn")
    func gpxFiftyThousandPointsScale() throws {
        var xml = "<?xml version=\"1.0\"?><gpx version=\"1.1\"><trk><name>Long Hike</name><trkseg>\n"
        xml.reserveCapacity(50_000 * 96)
        for i in 0..<50_000 {
            let day = 1 + (i / 86_400)
            let rem = i % 86_400
            let h = rem / 3600
            let m = (rem % 3600) / 60
            let s = rem % 60
            xml += "<trkpt lat=\"37.\(1000 + (i % 8999))\" lon=\"-122.\(1000 + (i % 8999))\"><time>2025-05-\(day < 10 ? "0\(day)" : "\(day)")T\(h < 10 ? "0\(h)" : "\(h)"):\(m < 10 ? "0\(m)" : "\(m)"):\(s < 10 ? "0\(s)" : "\(s)")Z</time></trkpt>\n"
        }
        xml += "</trkseg></trk></gpx>"

        let data = Data(xml.utf8)
        let t0 = CFAbsoluteTimeGetCurrent()
        let track = try GPXParser.parse(data: data)
        let parseElapsed = CFAbsoluteTimeGetCurrent() - t0
        #expect(track.points.count == 50_000)
        #expect(parseElapsed < 3.0, "Parsing 50k GPX points took \(parseElapsed)s")

        let photos = Self.makeSyntheticPhotos(count: 2_000)
        let t1 = CFAbsoluteTimeGetCurrent()
        _ = GPXMatcher.suggestCameraUTCOffset(for: photos, track: track, maxGapSeconds: 300)
        let offsetElapsed = CFAbsoluteTimeGetCurrent() - t1
        #expect(offsetElapsed < 1.0, "suggestCameraUTCOffset on 50k track x 2k photos took \(offsetElapsed)s")
    }

    @Test("TagTaxonomy.findVariantGroups scales cleanly to 4,000 unique tags")
    func tagTaxonomyFourThousandScale() {
        var tags: [TagCount] = []
        tags.reserveCapacity(4_000)
        for i in 0..<2_000 {
            tags.append(TagCount(tag: "location_\(i)", count: 10))
            tags.append(TagCount(tag: "mountain\(i)", count: 5))
        }
        tags.append(TagCount(tag: "sunset", count: 100))
        tags.append(TagCount(tag: "sunsets", count: 20))

        let t0 = CFAbsoluteTimeGetCurrent()
        let groups = TagTaxonomy.findVariantGroups(in: tags)
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        // Generous, because a debug build needs about 2 seconds next to the other speed tests.
        #expect(elapsed < 5.0, "TagTaxonomy over 4,002 tags took \(elapsed)s")
        #expect(groups.contains { Set($0.tags.map(\.tag)).isSuperset(of: ["sunset", "sunsets"]) })
    }

    @Test("BackupExporter incremental skip scales O(N) across 1,500 existing files")
    func backupExporterIncrementalCacheScale() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-backup-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let count = 1_500
        let photos = Self.makeSyntheticPhotos(count: count)
        let dummyBytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
        for p in photos {
            let name = BackupExporter.canonicalFilename(for: p, extension: "jpg")
            try dummyBytes.write(to: tmpDir.appendingPathComponent(name))
        }

        let plan = BackupExporter.buildPlan(photos: photos, organizeIntoAlbumFolders: false)
        let client = FlickrClient(app: FlickrAppCredentials(key: "k", secret: "s"))
        let exporter = BackupExporter(client: client)

        let t0 = CFAbsoluteTimeGetCurrent()
        let summary = await exporter.export(
            plan: plan,
            into: tmpDir,
            options: BackupOptions(
                size: .thumbnail,
                skipExisting: true,
                writeJSONSidecars: false,
                writeManifest: false,
                organizeIntoAlbumFolders: false,
                maxConcurrent: 4
            )
        ) { _ in }
        let elapsed = CFAbsoluteTimeGetCurrent() - t0

        #expect(summary.skipped == count)
        #expect(summary.downloaded == 0)
        #expect(summary.failures.isEmpty)
        #expect(elapsed < 2.0, "Incremental skip of 1,500 existing files took \(elapsed)s")
    }
}
