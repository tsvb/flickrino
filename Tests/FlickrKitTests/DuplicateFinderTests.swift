import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FlickrKit

@Suite("Visual Duplicate Finder, Burst Clustering, and Pre-Upload Duplicate Check")
struct DuplicateFinderTests {
    // MARK: - Synthetic CGImage Helpers

    private func makeGradientCircleImage(circleRadius: CGFloat = 28) -> CGImage {
        let size = 96
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.95, green: 0.55, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        ctx.setFillColor(red: 1.0, green: 0.92, blue: 0.4, alpha: 1)
        ctx.fillEllipse(in: CGRect(
            x: CGFloat(size) / 2 - circleRadius,
            y: CGFloat(size) / 2 - circleRadius,
            width: circleRadius * 2,
            height: circleRadius * 2
        ))
        return ctx.makeImage()!
    }

    private func makeCheckerboardImage() -> CGImage {
        let size = 96
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cell = 12
        for y in stride(from: 0, to: size, by: cell) {
            for x in stride(from: 0, to: size, by: cell) {
                let dark = ((x / cell) + (y / cell)) % 2 == 0
                ctx.setFillColor(
                    red: dark ? 0.05 : 0.9,
                    green: dark ? 0.15 : 0.95,
                    blue: dark ? 0.45 : 1.0,
                    alpha: 1
                )
                ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
            }
        }
        return ctx.makeImage()!
    }

    // MARK: - Vision VNFeaturePrint Extraction & Vector Serialization

    @Test("VisualFeatureExtractor extracts VNFeaturePrintObservation, separates distinct scenes, and round-trips BLOBs")
    func visionFeaturePrintExtraction() throws {
        let imgA1 = makeGradientCircleImage(circleRadius: 28)
        let imgA2 = makeGradientCircleImage(circleRadius: 28)
        let imgB = makeCheckerboardImage()

        let embA1 = try VisualFeatureExtractor.extract(from: imgA1)
        let embA2 = try VisualFeatureExtractor.extract(from: imgA2)
        let embB = try VisualFeatureExtractor.extract(from: imgB)

        #expect(!embA1.vector.isEmpty)
        #expect(embA1.vector.count == embB.vector.count)

        let sameDist = VisualFeatureExtractor.distance(embA1.vector, embA2.vector)
        let diffDist = VisualFeatureExtractor.distance(embA1.vector, embB.vector)
        #expect(sameDist < 0.001)
        #expect(diffDist > 0.35)

        let encoded = VisualFeatureExtractor.encodeVector(embA1.vector)
        let decoded = VisualFeatureExtractor.decodeVector(encoded)
        #expect(decoded == embA1.vector)
    }

    // MARK: - Metadata + Visual + Burst Clustering & Keeper Scoring

    @Test("DuplicateFinder detects exact duplicates, visual matches, and bursts, and ranks the best keeper")
    func duplicateClusteringAndKeeperRanking() throws {
        let t1 = try #require(Photo.parseDateTaken("2024-07-10 18:00:00"))
        let tBurst2 = try #require(Photo.parseDateTaken("2024-07-10 18:00:03"))
        let tOther = try #require(Photo.parseDateTaken("2024-08-01 09:00:00"))

        let photos = [
            // Pair 1: exact metadata duplicate (same timestamp + dims), p1b has higher engagement + album
            Photo(
                id: "p1a",
                title: "IMG_1001",
                views: 5,
                faves: 0,
                dateTaken: t1,
                originalWidth: 6000,
                originalHeight: 4000
            ),
            Photo(
                id: "p1b",
                title: "IMG_1001 (1)",
                description: "Sunset over the bay",
                tags: ["sunset", "bay"],
                views: 120,
                faves: 9,
                dateTaken: t1,
                originalWidth: 6000,
                originalHeight: 4000
            ),
            // Burst shot 3 seconds later with medium visual similarity
            Photo(
                id: "p1c",
                title: "IMG_1002",
                views: 2,
                dateTaken: tBurst2,
                originalWidth: 6000,
                originalHeight: 4000
            ),
            // Pair 2: visual re-upload with completely different title, date, and lower resolution
            Photo(
                id: "p2-hi",
                title: "Kyoto Garden",
                tags: ["kyoto"],
                views: 80,
                dateTaken: tOther,
                originalWidth: 6000,
                originalHeight: 4000
            ),
            Photo(
                id: "p2-lo",
                title: "Export_Web_Small",
                views: 1,
                dateTaken: nil,
                originalWidth: 1200,
                originalHeight: 800
            ),
            // Unrelated photo
            Photo(
                id: "unique",
                title: "Cat Portrait",
                dateTaken: Photo.parseDateTaken("2022-01-01 12:00:00"),
                originalWidth: 4000,
                originalHeight: 3000
            ),
        ]

        // Synthetic L2-normalized vectors in 4D
        let v1 = VisualFeatureExtractor.normalizeL2([1, 0, 0, 0])
        let v1Burst = VisualFeatureExtractor.normalizeL2([0.88, 0.47, 0, 0]) // dist ~0.49 (burst, not exact visual dup)
        let v2a = VisualFeatureExtractor.normalizeL2([0, 0, 1, 0])
        let v2b = VisualFeatureExtractor.normalizeL2([0, 0, 0.99, 0.14])     // dist ~0.14 (visual duplicate!)
        let vUnique = VisualFeatureExtractor.normalizeL2([0, 0, 0, 1])

        let embeddings: [String: [Float]] = [
            "p1a": v1,
            "p1b": v1,
            "p1c": v1Burst,
            "p2-hi": v2a,
            "p2-lo": v2b,
            "unique": vUnique,
        ]

        let groups = DuplicateFinder.findGroups(
            photos: photos,
            embeddings: embeddings,
            albumCounts: ["p1b": 2, "p2-hi": 1],
            options: DuplicateFinder.Options(sensitivity: .balanced, burstWindowSeconds: 5.0, includeBursts: true)
        )

        #expect(groups.count == 3)
        let exactGroup = try #require(groups.first(where: { $0.kind == .exactMetadata }))
        #expect(Set(exactGroup.photos.map(\.id)) == ["p1a", "p1b"])
        #expect(exactGroup.recommendedKeeperID == "p1b")

        // The next frame is a different picture: it only shares a burst with the best copy.
        let burstGroup = try #require(groups.first(where: { $0.kind == .burst }))
        #expect(burstGroup.photos.map(\.id) == ["p1b", "p1c"])

        let visualGroup = try #require(groups.first(where: { $0.kind == .visualDuplicate }))
        #expect(Set(visualGroup.photos.map(\.id)) == ["p2-hi", "p2-lo"])
        #expect(visualGroup.recommendedKeeperID == "p2-hi")
        #expect((visualGroup.similarityPercent ?? 0) >= 95)

        // Disabling bursts leaves p1c out entirely
        let noBursts = DuplicateFinder.findGroups(
            photos: photos,
            embeddings: embeddings,
            albumCounts: ["p1b": 2],
            options: DuplicateFinder.Options(sensitivity: .balanced, burstWindowSeconds: 5.0, includeBursts: false)
        )
        let exactOnly = try #require(noBursts.first(where: { $0.kind == .exactMetadata }))
        #expect(Set(exactOnly.photos.map(\.id)) == ["p1a", "p1b"])
        #expect(!noBursts.contains { $0.photos.contains { $0.id == "p1c" } })

        // Title normalization strips extensions and copy suffixes
        #expect(DuplicateFinder.normalizeTitle("IMG_1001.JPG") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001 (2)") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001_copy") == "img_1001")
    }

    // MARK: - Only direct matches may be offered for deletion

    /// A unit vector `degrees` away from the x-axis. 20° apart is a distance of 0.35, 40° is 0.68.
    private func vector(_ degrees: Double) -> [Float] {
        [Float(cos(degrees * .pi / 180)), Float(sin(degrees * .pi / 180))]
    }

    private func photo(
        _ id: String,
        _ title: String,
        taken: String? = nil,
        views: Int = 0,
        width: Int = 6000,
        height: Int = 4000
    ) -> Photo {
        Photo(id: id, title: title, views: views, dateTaken: Photo.parseDateTaken(taken), originalWidth: width, originalHeight: height)
    }

    @Test("A copy of a copy is not offered for deletion unless it matches the kept photo itself")
    func matchesAreNotChained() throws {
        let photos = [
            photo("a", "Alpha", taken: "2020-01-01 10:00:00", views: 100),
            photo("b", "Beta", taken: "2021-01-01 10:00:00", views: 40),
            photo("c", "Gamma", taken: "2022-01-01 10:00:00"),
        ]
        let embeddings = ["a": vector(0), "b": vector(20), "c": vector(40)]

        let groups = DuplicateFinder.findGroups(photos: photos, embeddings: embeddings)
        #expect(groups.map { $0.photos.map(\.id) } == [["a", "b"]])
    }

    @Test("Choosing another photo to keep re-checks which copies match it")
    func changingTheKeeperRechecksMatches() throws {
        let photos = [
            photo("a", "Alpha", taken: "2020-01-01 10:00:00", views: 40),
            photo("b", "Beta", taken: "2021-01-01 10:00:00", views: 100),
            photo("c", "Gamma", taken: "2022-01-01 10:00:00"),
        ]
        let embeddings = ["a": vector(0), "b": vector(10), "c": vector(30)]
        let group = try #require(DuplicateFinder.findGroups(photos: photos, embeddings: embeddings).first)

        #expect(group.recommendedKeeperID == "b")
        #expect(group.removable(keeping: "b").map(\.id) == ["a", "c"])
        #expect(group.removable(keeping: "a").map(\.id) == ["b"])
        #expect(group.removable(keeping: "missing").isEmpty)

        // The percentage describes the weakest match, not the strongest.
        #expect(group.similarityPercent == 94)
        #expect(group.match(keeping: "a")?.similarityPercent == 98)

        #expect(group.removing(["a"])?.photos.map(\.id) == ["b", "c"])
        #expect(group.removing(["b"]) == nil)
    }

    @Test("Different frames from the same second are a burst, not exact duplicates")
    func sameSecondFramesAreABurst() throws {
        let frames = [
            photo("1", "IMG_0101", taken: "2024-05-01 12:00:00"),
            photo("2", "IMG_0102", taken: "2024-05-01 12:00:00"),
        ]
        #expect(DuplicateFinder.findGroups(photos: frames).map(\.kind) == [.burst])

        // The same title cannot override fingerprints that disagree.
        let titled = [
            photo("1", "Regatta", taken: "2024-05-01 12:00:00"),
            photo("2", "Regatta", taken: "2024-05-01 12:00:00"),
        ]
        #expect(DuplicateFinder.findGroups(photos: titled).map(\.kind) == [.exactMetadata])
        let apart = ["1": vector(0), "2": vector(35)]
        #expect(DuplicateFinder.findGroups(photos: titled, embeddings: apart).map(\.kind) == [.burst])
    }

    @Test("Frames seconds apart stay a burst even when they look alike")
    func alikeFramesStayABurst() {
        let frames = [
            photo("1", "Finish line", taken: "2024-05-01 12:00:00"),
            photo("2", "Finish line", taken: "2024-05-01 12:00:03"),
        ]
        let embeddings = ["1": vector(0), "2": vector(2)]
        #expect(DuplicateFinder.findGroups(photos: frames, embeddings: embeddings).map(\.kind) == [.burst])
        let options = DuplicateFinder.Options(includeBursts: false)
        #expect(DuplicateFinder.findGroups(photos: frames, embeddings: embeddings, options: options).isEmpty)
    }

    @Test("Reused camera file names with different capture dates need a visual match")
    func reusedFileNames() {
        let photos = [
            photo("old", "IMG_0001", taken: "2015-03-01 09:00:00"),
            photo("new", "IMG_0001", taken: "2023-08-01 18:00:00"),
        ]
        let unseen = DuplicateFinder.scan(photos: photos)
        #expect(unseen.groups.isEmpty && unseen.worthComparing == ["old", "new"])
        #expect(DuplicateFinder.findGroups(photos: photos, embeddings: ["old": vector(0), "new": vector(30)]).isEmpty)
        let alike = DuplicateFinder.findGroups(photos: photos, embeddings: ["old": vector(0), "new": vector(5)])
        #expect(alike.map(\.kind) == [.visualDuplicate])

        let undated = [photo("1", "Scan 7"), photo("2", "Scan 7", taken: "2023-08-01 18:00:00")]
        let groups = DuplicateFinder.findGroups(photos: undated)
        #expect(groups.map(\.kind) == [.possible])
        #expect(groups.first?.match(keeping: "1")?.isVisuallyVerified == false)

        // A box of scans: one title, one size, no dates.
        let scans = (1...20).map { id -> Photo in
            var scan = photo("\(id)", "Rome 1998", taken: "2023-08-01 18:00:\(id + 10)")
            scan.isDateTakenUnknown = true
            return scan
        }
        #expect(DuplicateFinder.findGroups(photos: scans).map(\.kind) == [.possible])
        let unlike = Dictionary(uniqueKeysWithValues: scans.enumerated().map { ($1.id, vector(Double($0) * 36)) })
        #expect(DuplicateFinder.findGroups(photos: scans, embeddings: unlike.filter { Int($0.key)! <= 10 }).allSatisfy { $0.kind == .possible })
    }

    @Test("Batch-numbered titles are different photos, and a photo is never its own duplicate")
    func numberedSeriesAndRepeatedPhotos() {
        let series = [photo("1", "Wedding (1)"), photo("2", "Wedding (2)")]
        #expect(DuplicateFinder.findGroups(photos: series).isEmpty)

        let once = photo("1", "Lake", taken: "2024-05-01 12:00:00")
        #expect(DuplicateFinder.findGroups(photos: [once, once]).isEmpty)
    }

    @Test("Photos stamped with one bulk date are not a burst")
    func bulkStampedDatesAreNotABurst() {
        let photos = (0..<150).map { photo("\($0)", "Slide \($0)", taken: "1985-01-01 00:00:00") }
        #expect(DuplicateFinder.findGroups(photos: photos).isEmpty)
    }

    @Test("Details that only the deleted copies have are counted")
    func uniqueDetails() {
        let keeper = Photo(id: "1", title: "Lake", description: "Morning")
        let copies = [
            Photo(id: "2", title: "Lake", description: "Morning"),
            Photo(id: "3", description: "With Grandma", latitude: 45, longitude: 7),
        ]
        let details = DuplicateFinder.uniqueDetails(in: copies, missingFrom: keeper)
        #expect(details.descriptions == 1 && details.locations == 1 && details.titles == 0)
    }

    @Test("The upload check needs more than a shared capture time to call a file a duplicate")
    func uploadMatchNeedsMoreThanTime() {
        let file = LocalUploadFingerprint(
            url: URL(fileURLWithPath: "/tmp/IMG_0002.jpg"),
            titleStem: "IMG_0002",
            dateTaken: Photo.parseDateTaken("2024-05-01 12:00:00"),
            pixelWidth: 6000,
            pixelHeight: 4000
        )
        func match(_ photo: Photo) -> Bool? {
            UploadDuplicateChecker.match(fingerprint: file, against: [photo]).first?.isHighConfidence
        }
        #expect(match(photo("1", "Other camera", taken: "2024-05-01 12:00:01", width: 4000, height: 3000)) == nil)
        #expect(match(photo("1", "IMG_0001", taken: "2024-05-01 12:00:01")) == false)
        #expect(match(photo("1", "IMG_0002", taken: "2019-05-01 12:00:00")) == false)
        #expect(match(photo("1", "IMG_0002", taken: "2024-05-01 12:00:00")) == true)
    }

    @Test("Dates known only to the year or day don't count as the same moment")
    func approximateDates() throws {
        func scan(_ id: String, _ title: String, _ date: String, _ granularity: Int) -> Photo {
            Photo(
                id: id, title: title, dateTaken: Photo.parseDateTaken(date), dateTakenGranularity: granularity,
                originalWidth: 3000, originalHeight: 2000
            )
        }
        func groups(_ a: Photo, _ b: Photo) -> [DuplicateGroup] {
            DuplicateFinder.findGroups(photos: [a, b], embeddings: [:])
        }
        // Different pictures from one year look like a burst if their stand-in dates are taken literally.
        #expect(!groups(scan("1", "Boat", "1965-06-01 10:00:00", 0), scan("2", "Garden", "1965-06-01 10:00:00", 0)).isEmpty)
        #expect(groups(scan("1", "Boat", "1965-01-01 00:00:00", 6), scan("2", "Garden", "1965-01-01 00:00:00", 6)).isEmpty)
        #expect(groups(scan("1", "Boat", "1965-06-01 00:00:00", 0), scan("2", "Garden", "1965-06-01 00:00:00", 0)).isEmpty)

        // The same title still means something, unless the years rule it out.
        #expect(groups(scan("1", "Boat", "1965-01-01 00:00:00", 6), scan("2", "Boat", "1965-07-03 09:30:00", 0)).count == 1)
        #expect(groups(scan("1", "Boat", "1965-01-01 00:00:00", 6), scan("2", "Boat", "1970-01-01 00:00:00", 6)).isEmpty)

        let file = LocalUploadFingerprint(
            url: URL(fileURLWithPath: "/tmp/Boat.jpg"), titleStem: "Boat",
            dateTaken: Photo.parseDateTaken("1970-05-01 12:00:00"), pixelWidth: 3000, pixelHeight: 2000
        )
        let match = UploadDuplicateChecker.match(fingerprint: file, against: [scan("1", "Boat", "1965-01-01 00:00:00", 6)])
        #expect(match.map(\.isHighConfidence) == [false])
        let sameYear = UploadDuplicateChecker.match(fingerprint: file, against: [scan("1", "Boat", "1970-01-01 00:00:00", 6)])
        #expect(sameYear.map(\.isHighConfidence) == [true])
    }

    // MARK: - Copies whose details changed

    /// Two copies of one photo: what differs, and what is known about them before and after a comparison.
    private static let changedCopies: [(what: String, a: Photo, b: Photo, before: DuplicateKind?, after: DuplicateKind)] = {
        func copy(_ id: String, _ title: String, _ taken: String, unknown: Bool = false, width: Int? = 4000) -> Photo {
            Photo(
                id: id, title: title, dateTaken: Photo.parseDateTaken(taken), isDateTakenUnknown: unknown,
                originalWidth: width, originalHeight: width.map { $0 * 3 / 4 }
            )
        }
        let noon = "2015-06-01 12:20:31"
        return [
            ("retitled", copy("1", "IMG_1234", noon), copy("2", "Beach day", noon), .possible, .visualDuplicate),
            ("untitled", copy("1", "", noon), copy("2", "", noon), .possible, .visualDuplicate),
            ("resized", copy("1", "IMG_1234", noon), copy("2", "IMG_1234", noon, width: 2048), .possible, .visualDuplicate),
            ("unknown size", copy("1", "IMG_1234", noon, width: nil), copy("2", "IMG_1234", noon, width: nil), .possible, .visualDuplicate),
            ("clock changed", copy("1", "IMG_1234", noon), copy("2", "IMG_1234", "2015-06-01 13:20:31"), nil, .visualDuplicate),
            ("no date, uploaded years apart", copy("1", "IMG_1234", noon, unknown: true),
             copy("2", "IMG_1234", "2019-08-09 20:21:22", unknown: true), .possible, .exactMetadata),
            ("no date, uploaded together", copy("1", "IMG_1234", noon, unknown: true),
             copy("2", "IMG_1234", "2015-06-01 12:20:34", unknown: true), .possible, .exactMetadata),
            ("date lost in one copy", copy("1", "IMG_1234", noon),
             copy("2", "IMG_1234", "2019-08-09 20:21:22", unknown: true), .possible, .visualDuplicate),
        ]
    }()

    @Test("A copy is still found when its title, size, or date changed", arguments: changedCopies.indices)
    func changedCopy(index: Int) throws {
        let (what, a, b, before, after) = Self.changedCopies[index]
        for (bursts, a, b) in [(true, a, b), (false, b, a)] {
            let options = DuplicateFinder.Options(includeBursts: bursts)
            let first = DuplicateFinder.scan(photos: [a, b], options: options)
            #expect(first.groups.map(\.kind) == [before].compactMap(\.self), "\(what)")
            #expect(first.groups.first?.match(keeping: "1")?.isVisuallyVerified != true)
            #expect(Set(first.worthComparing) == ["1", "2"], "\(what)")

            let alike = DuplicateFinder.scan(photos: [a, b], embeddings: ["1": vector(0), "2": vector(8)], options: options)
            #expect(alike.groups.map(\.kind) == [after], "\(what)")
            #expect(alike.worthComparing.isEmpty)
            let different = DuplicateFinder.scan(photos: [a, b], embeddings: ["1": vector(0), "2": vector(80)], options: options)
            #expect(different.groups.isEmpty, "\(what)")
        }
    }

    @Test("Possible duplicates stay apart from confirmed ones, and only their missing fingerprints are asked for")
    func possibleGroupsAreSeparate() throws {
        let noon = "2024-05-01 12:00:00"
        let photos = [
            photo("best", "Harbor", taken: noon, views: 90), photo("copy", "Harbor at noon", taken: noon),
            photo("unseen", "Boats", taken: noon), photo("else", "Forest", taken: "2020-05-01 12:00:00"),
        ]
        let scan = DuplicateFinder.scan(photos: photos, embeddings: ["best": vector(0), "copy": vector(5)])
        #expect(scan.groups.map(\.kind) == [.visualDuplicate, .possible])
        #expect(scan.groups.map { $0.photos.map(\.id) } == [["best", "copy"], ["best", "unseen"]])
        #expect(scan.worthComparing == ["unseen"])

        // Cameras reuse names, so a shared moment is the better clue, and goes first.
        let mixed = DuplicateFinder.scan(photos: [
            photo("a", "IMG_0001", taken: "2012-05-01 12:00:00"), photo("b", "IMG_0001", taken: "2019-05-01 12:00:00"),
            photo("c", "Lake", taken: noon), photo("d", "Mirror", taken: noon),
        ])
        #expect(mixed.worthComparing == ["c", "d", "a", "b"])
    }

    @Test("A photo without a capture date doesn't have the time of its upload as one")
    func unknownCaptureDate() async throws {
        let listed = Photo(json: JSONValue([
            "id": "1", "title": "Boat", "datetaken": "2015-06-01 12:20:31", "datetakengranularity": 0,
            "datetakenunknown": "1", "o_width": "3000", "o_height": "2000",
        ] as [String: Any]))
        let info = Photo(infoJSON: JSONValue([
            "id": "1", "dates": ["taken": "2015-06-01 12:20:31", "takengranularity": 0, "takenunknown": 1],
        ] as [String: Any]))
        #expect(listed.isDateTakenUnknown && listed.momentTaken == nil)
        #expect(info.isDateTakenUnknown)
        #expect(!Photo(json: JSONValue(["id": "1", "datetakenunknown": "0"])).isDateTakenUnknown)

        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([listed])
        #expect(try await index.photo(id: "1") == listed)
        try await index.updatePhotoDates(photoID: "1", dateUploaded: Date(timeIntervalSince1970: 5))
        #expect(try await index.photo(id: "1")?.isDateTakenUnknown == true)
        try await index.updatePhotoDates(photoID: "1", dateTaken: listed.dateTaken, dateTakenGranularity: 0)
        #expect(try await index.photo(id: "1")?.isDateTakenUnknown == false)

        // The file does have a date, so a photo without one may come from another file.
        let file = LocalUploadFingerprint(
            url: URL(fileURLWithPath: "/tmp/Boat.jpg"), titleStem: "Boat",
            dateTaken: Photo.parseDateTaken("1970-05-01 12:00:00"), pixelWidth: 3000, pixelHeight: 2000
        )
        #expect(UploadDuplicateChecker.match(fingerprint: file, against: [listed]).map(\.isHighConfidence) == [false])
    }

    // MARK: - SQLite v3 Embeddings & Pre-Upload Duplicate Detection

    @Test("LibraryIndex persists embeddings, cleans up on delete, and detects pre-upload duplicates via EXIF & title")
    func sqliteEmbeddingsAndPreUploadCheck() async throws {
        let index = LibraryIndex(inMemory: true)
        let existingTaken = try #require(Photo.parseDateTaken("2024-06-15 20:30:00"))
        let existing = Photo(
            id: "lib-1",
            title: "Harbour_Sunset",
            views: 40,
            dateTaken: existingTaken,
            originalWidth: 96,
            originalHeight: 96
        )
        let other = Photo(
            id: "lib-2",
            title: "Mountain_Morning",
            views: 10,
            dateTaken: Photo.parseDateTaken("2023-04-01 07:15:00"),
            originalWidth: 4000,
            originalHeight: 3000
        )
        try await index.upsertPhotos([existing, other])

        // 1. Embeddings round-trip & deletion cleanup
        let vec = VisualFeatureExtractor.normalizeL2([0.3, 0.4, 0.5, 0.7])
        try await index.saveEmbeddings([
            "lib-1": VisualFeatureExtractor.Embedding(revision: 2, vector: vec),
            "lib-2": VisualFeatureExtractor.Embedding(revision: 2, vector: vec),
        ])
        #expect(try await index.stats().embeddingIndexedCount == 2)
        let loaded = try await index.loadEmbeddings(for: ["lib-1"])
        #expect(loaded["lib-1"] == vec)
        #expect(loaded["lib-2"] == nil)

        try await index.deletePhotos(["lib-2"])
        #expect(try await index.stats().embeddingIndexedCount == 1)

        // 2. Write a real local JPEG with EXIF DateTimeOriginal matching lib-1
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-dup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dupURL = tempDir.appendingPathComponent("Harbour_Sunset.jpg")
        let freshURL = tempDir.appendingPathComponent("Brand_New_Shot.jpg")

        let img = makeGradientCircleImage()
        let dest1 = try #require(CGImageDestinationCreateWithURL(dupURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let exifProps: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2024:06:15 20:30:00",
            ],
        ]
        CGImageDestinationAddImage(dest1, img, exifProps as CFDictionary)
        #expect(CGImageDestinationFinalize(dest1))

        let dest2 = try #require(CGImageDestinationCreateWithURL(freshURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let freshExif: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2025:11:11 11:11:11",
            ],
        ]
        CGImageDestinationAddImage(dest2, img, freshExif as CFDictionary)
        #expect(CGImageDestinationFinalize(dest2))

        let fpDup = UploadDuplicateChecker.fingerprint(for: dupURL)
        #expect(fpDup.dateTaken == existingTaken)
        #expect(fpDup.pixelWidth == 96)
        #expect(fpDup.pixelHeight == 96)

        let fpFresh = UploadDuplicateChecker.fingerprint(for: freshURL)
        let matches = try await index.findPotentialUploadDuplicates(for: [fpDup, fpFresh])

        #expect(matches[dupURL]?.first?.photo.id == "lib-1")
        #expect(matches[dupURL]?.first?.isHighConfidence == true)
        #expect(matches[freshURL] == nil)

        // Symlink to a valid photo must be ignored by fingerprint(for:) (SEC-8)
        let symlinkURL = tempDir.appendingPathComponent("Symlink_Harbour.jpg")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: dupURL)
        let fpSym = UploadDuplicateChecker.fingerprint(for: symlinkURL)
        #expect(fpSym.dateTaken == nil)
        #expect(fpSym.pixelWidth == nil)
        #expect(fpSym.pixelHeight == nil)
    }

    // MARK: - Security & Performance Hardening Tests

    @Test("VisualFeatureExtractor guards NaN/Infinity vectors and rejects decompression bombs before decoding")
    func vectorFiniteGuardsAndDecompressionBombRejection() throws {
        // Non-finite distance & normalization guards (SEC-11)
        #expect(VisualFeatureExtractor.distance([.nan, 0], [0, 0]) == .greatestFiniteMagnitude)
        #expect(VisualFeatureExtractor.distance([.infinity, 0], [.infinity, 0]) == .greatestFiniteMagnitude)
        #expect(VisualFeatureExtractor.distance([], []) == .greatestFiniteMagnitude)
        #expect(VisualFeatureExtractor.distance([1, 0], [1, 0]) == 0)

        #expect(VisualFeatureExtractor.normalizeL2([.nan, 1]).isEmpty)
        #expect(VisualFeatureExtractor.normalizeL2([.infinity, 1]).isEmpty)
        #expect(VisualFeatureExtractor.normalizeL2([-.infinity, 0]).isEmpty)

        // Corrupted BLOB decoding rejects non-finite floats and truncated lengths
        let nanBlob = VisualFeatureExtractor.encodeVector([0.5, .nan, 0.5])
        #expect(VisualFeatureExtractor.decodeVector(nanBlob).isEmpty)
        let infBlob = VisualFeatureExtractor.encodeVector([0.5, .infinity])
        #expect(VisualFeatureExtractor.decodeVector(infBlob).isEmpty)
        #expect(VisualFeatureExtractor.decodeVector(Data([0x01, 0x02, 0x03])).isEmpty)

        // DuplicateGroup.similarityPercent handles non-finite distance safely
        let badGroup = DuplicateGroup(
            id: "g",
            kind: .visualDuplicate,
            photos: [],
            recommendedKeeperID: "",
            maxVisualDistance: .nan,
            reason: ""
        )
        #expect(badGroup.similarityPercent == nil)

        // Minimal PNG header advertising 25,000 x 25,000 (625 MP > 100 MP, side > 20,000 px)
        func makeSyntheticPNGHeader(width: UInt32, height: UInt32) -> Data {
            var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) // PNG signature
            var ihdrPayload = Data()
            var wBE = width.bigEndian
            var hBE = height.bigEndian
            ihdrPayload.append(Data(bytes: &wBE, count: 4))
            ihdrPayload.append(Data(bytes: &hBE, count: 4))
            ihdrPayload.append(contentsOf: [8, 2, 0, 0, 0]) // 8-bit RGB, deflate, standard filter, non-interlaced

            var lenBE = UInt32(ihdrPayload.count).bigEndian
            data.append(Data(bytes: &lenBE, count: 4))
            data.append(contentsOf: "IHDR".utf8)
            data.append(ihdrPayload)
            data.append(contentsOf: [0, 0, 0, 0]) // placeholder CRC (ImageIO reads dimensions from IHDR)
            data.append(contentsOf: [0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]) // IEND
            return data
        }

        let bomb25k = makeSyntheticPNGHeader(width: 25_000, height: 25_000)
        #expect(throws: VisionError.self) {
            _ = try VisualFeatureExtractor.extract(from: bomb25k)
        }

        let wide20kPlus = makeSyntheticPNGHeader(width: 20_001, height: 100)
        #expect(throws: VisionError.self) {
            _ = try VisualFeatureExtractor.extract(from: wide20kPlus)
        }
    }

    @Test("Tiled parallel cblas_sgemm visual pass matches cross-tile duplicates, ignores NaN, and handles mixed dims")
    func blasVisualSimilarityPass() throws {
        // 600 photos forces multiple 512x512 BLAS tiles: (0,0), (0,1), and (1,1)
        let count = 600
        let dim = 64
        var photos: [Photo] = []
        var embeddings: [String: [Float]] = [:]

        // Deterministic SplitMix64 PRNG so 64-D unit vectors are genuinely well-separated (~sqrt(2) apart)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextFloat() -> Float {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z = z ^ (z >> 31)
            return Float(Double(z >> 11) / Double(1 << 53)) * 2.0 - 1.0
        }

        for i in 0..<count {
            let id = String(format: "p%04d", i)
            photos.append(Photo(id: id, title: "Shot \(i)"))
            let vec = (0..<dim).map { _ in nextFloat() }
            embeddings[id] = VisualFeatureExtractor.normalizeL2(vec)
        }

        // Inject 3 planted visual duplicate pairs: within tile 0, across tile 0 & tile 1, and within tile 1
        func perturb(_ base: [Float], eps: Float) -> [Float] {
            var v = base
            v[0] += eps
            return VisualFeatureExtractor.normalizeL2(v)
        }
        embeddings["p0010"] = perturb(embeddings["p0005"]!, eps: 0.05)   // same tile (0,0)
        embeddings["p0550"] = perturb(embeddings["p0007"]!, eps: 0.05)   // cross tile (0,1)
        embeddings["p0580"] = perturb(embeddings["p0540"]!, eps: 0.05)   // same tile (1,1)

        // Inject a corrupt NaN embedding (must be safely ignored)
        photos.append(Photo(id: "corrupt-nan", title: "Corrupt"))
        embeddings["corrupt-nan"] = [Float](repeating: .nan, count: dim)

        // Inject a matching pair in a different embedding dimension (8-D)
        photos.append(Photo(id: "alt-a", title: "Alt A"))
        photos.append(Photo(id: "alt-b", title: "Alt B"))
        embeddings["alt-a"] = VisualFeatureExtractor.normalizeL2([1, 0, 0, 0, 0, 0, 0, 0])
        embeddings["alt-b"] = VisualFeatureExtractor.normalizeL2([0.99, 0.1, 0, 0, 0, 0, 0, 0])

        let groups = DuplicateFinder.findGroups(
            photos: photos,
            embeddings: embeddings,
            options: DuplicateFinder.Options(sensitivity: .strict, includeBursts: false)
        )

        let memberSets = Set(groups.map { Set($0.photos.map(\.id)) })
        #expect(memberSets == [
            ["p0005", "p0010"],
            ["p0007", "p0550"],
            ["p0540", "p0580"],
            ["alt-a", "alt-b"],
        ])
        #expect(!groups.contains(where: { $0.photos.contains(where: { $0.id == "corrupt-nan" }) }))
    }

    @Test("keeperScore prevents Int overflow, normalizeTitle runs linearly without ReDoS, and dense timestamp buckets cap fan-out")
    func keeperOverflowLinearTitleAndDenseTimestampCap() throws {
        // Int.max * Int.max dimensions must not trap (SEC-11)
        let giant = Photo(id: "big", title: "Big", description: "Desc", originalWidth: Int.max, originalHeight: Int.max)
        let small = Photo(id: "small", title: "   ", description: "\n\t", originalWidth: 100, originalHeight: 100)
        let bigScore = DuplicateFinder.keeperScore(for: giant, albumCount: 0)
        let smallScore = DuplicateFinder.keeperScore(for: small, albumCount: 0)
        #expect(bigScore.isFinite)
        #expect(bigScore > smallScore)
        #expect(DuplicateFinder.rankKeepers([small, giant]).map(\.id) == ["big", "small"])

        // Linear-time normalizeTitle edge cases & ReDoS resistance
        #expect(DuplicateFinder.normalizeTitle("IMG_1001.JPG") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001 (2)") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001(12)") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001_copy") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001_copy 3") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001-copy2") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001 copy") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001 ()") == "img_1001 ()")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001 (abc)") == "img_1001 (abc)")
        #expect(DuplicateFinder.normalizeTitle("Untitled") == "")

        let adversarial = String(repeating: " ", count: 20_000) + "photo_name" + String(repeating: " ", count: 20_000) + "1"
        #expect(DuplicateFinder.normalizeTitle(adversarial).hasPrefix("photo_name"))

        // Dense timestamp bucket (> 100 photos sharing exact second): avoids O(K^2) merging of unrelated photos,
        // while still catching true same-title duplicates in the bucket.
        let sameTime = try #require(Photo.parseDateTaken("2020-01-01 00:00:00"))
        var densePhotos = (0..<120).map { i in
            Photo(id: "d\(i)", title: "Unique_\(i)", dateTaken: sameTime, originalWidth: 4000, originalHeight: 3000)
        }
        densePhotos.append(Photo(id: "dup-copy", title: "Unique_42 (1)", dateTaken: sameTime, originalWidth: 4000, originalHeight: 3000))

        let denseGroups = DuplicateFinder.findGroups(
            photos: densePhotos,
            options: DuplicateFinder.Options(includeBursts: false)
        )
        #expect(denseGroups.count == 1)
        #expect(Set(denseGroups[0].photos.map(\.id)) == ["d42", "dup-copy"])
    }
}
