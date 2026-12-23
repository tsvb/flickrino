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

        #expect(groups.count == 2)
        let exactGroup = try #require(groups.first(where: { $0.kind == .exactMetadata }))
        #expect(Set(exactGroup.photos.map(\.id)) == ["p1a", "p1b", "p1c"])
        #expect(exactGroup.recommendedKeeperID == "p1b")

        let visualGroup = try #require(groups.first(where: { $0.kind == .visualDuplicate }))
        #expect(Set(visualGroup.photos.map(\.id)) == ["p2-hi", "p2-lo"])
        #expect(visualGroup.recommendedKeeperID == "p2-hi")
        #expect((visualGroup.similarityPercent ?? 0) >= 95)

        // Disabling bursts keeps p1c out of the exact duplicate group
        let noBursts = DuplicateFinder.findGroups(
            photos: photos,
            embeddings: embeddings,
            albumCounts: ["p1b": 2],
            options: DuplicateFinder.Options(sensitivity: .balanced, burstWindowSeconds: 5.0, includeBursts: false)
        )
        let exactOnly = try #require(noBursts.first(where: { $0.kind == .exactMetadata }))
        #expect(Set(exactOnly.photos.map(\.id)) == ["p1a", "p1b"])

        // Title normalization strips extensions and copy suffixes
        #expect(DuplicateFinder.normalizeTitle("IMG_1001.JPG") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001 (2)") == "img_1001")
        #expect(DuplicateFinder.normalizeTitle("IMG_1001_copy") == "img_1001")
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
            minVisualDistance: .nan,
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
