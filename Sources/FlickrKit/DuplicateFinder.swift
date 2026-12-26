import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Vision

/// Classification of a detected duplicate or burst cluster.
public enum DuplicateKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case exactMetadata
    case visualDuplicate
    /// The details suggest copies, but the pictures haven't been compared.
    case possible
    case burst

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .exactMetadata: return "Exact Duplicate"
        case .visualDuplicate: return "Visual Match"
        case .possible: return "Possible Duplicate"
        case .burst: return "Burst Shot"
        }
    }

    public var shortLabel: String {
        switch self {
        case .exactMetadata: return "Exact"
        case .visualDuplicate: return "Visual"
        case .possible: return "Possible"
        case .burst: return "Burst"
        }
    }
}

/// Sensitivity preset for visual feature-print distance thresholds.
public enum DuplicateSensitivity: String, CaseIterable, Codable, Sendable, Identifiable {
    case strict = "Strict"
    case balanced = "Balanced"
    case broad = "Broad"

    public var id: String { rawValue }

    /// Maximum L2 distance between L2-normalized VNFeaturePrint vectors to count as a visual duplicate.
    public var visualDuplicateMaxDistance: Float {
        switch self {
        case .strict: return 0.30
        case .balanced: return 0.42
        case .broad: return 0.54
        }
    }

    /// Maximum L2 distance for frames within the burst time window to cluster as a burst.
    public var burstVisualMaxDistance: Float {
        switch self {
        case .strict: return 0.52
        case .balanced: return 0.66
        case .broad: return 0.78
        }
    }
}

/// Why two photos were matched. Every photo offered for deletion needs one of these to the kept photo.
public struct DuplicateLink: Equatable, Sendable {
    public enum Basis: Equatable, Sendable {
        case timeTitleAndSize
        case titleAndSize
        case appearance
        /// Details that copies share but different photos can too, on photos without a fingerprint.
        case uncompared(Clue)
        /// Separate frames taken this many seconds apart.
        case burst(seconds: Int)
    }

    public enum Clue: Equatable, Sendable {
        case timeAndTitle
        case timeAndSize
        case titleAndSize
    }

    public var basis: Basis
    /// L2 distance between the two fingerprints (0 = identical), or `nil` when either has none yet.
    public var distance: Float?

    public init(basis: Basis, distance: Float? = nil) {
        self.basis = basis
        self.distance = distance
    }

    public var kind: DuplicateKind {
        switch basis {
        case .timeTitleAndSize, .titleAndSize: return .exactMetadata
        case .appearance: return .visualDuplicate
        case .uncompared: return .possible
        case .burst: return .burst
        }
    }

    /// Higher is weaker evidence that the two photos are the same picture.
    fileprivate var weakness: Int {
        switch basis {
        case .timeTitleAndSize: return 0
        case .titleAndSize: return 1
        case .appearance: return 2
        case .uncompared(.timeAndTitle): return 3
        case .uncompared(.timeAndSize): return 4
        case .uncompared(.titleAndSize): return 5
        case .burst: return 6
        }
    }
}

/// A photo to keep plus the copies, or the other burst frames, that match it directly.
public struct DuplicateGroup: Identifiable, Equatable, Sendable {
    /// What can be said about a group once a photo to keep is chosen, judged by its weakest match.
    public struct Match: Equatable, Sendable {
        public var kind: DuplicateKind
        public var reason: String
        public var maxVisualDistance: Float?
        /// False when some match rests on title, time, or size alone.
        public var isVisuallyVerified: Bool

        public var similarityPercent: Int? { maxVisualDistance.flatMap(DuplicateGroup.similarityPercent) }
    }

    public var id: String
    public var kind: DuplicateKind
    /// Photos ordered best-recommended-keeper first.
    public var photos: [Photo]
    public var recommendedKeeperID: String
    /// Largest fingerprint distance between the recommended keeper and any other photo (0 = identical).
    public var maxVisualDistance: Float?
    public var reason: String
    /// Direct matches between members, by photo ID in both directions.
    public var links: [String: [String: DuplicateLink]]

    public init(
        id: String,
        kind: DuplicateKind,
        photos: [Photo],
        recommendedKeeperID: String,
        maxVisualDistance: Float? = nil,
        reason: String,
        links: [String: [String: DuplicateLink]] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.photos = photos
        self.recommendedKeeperID = recommendedKeeperID
        self.maxVisualDistance = maxVisualDistance
        self.reason = reason
        self.links = links
    }

    /// Builds a group around `photos[0]`. Returns `nil` when nothing matches it.
    init?(keeperFirst photos: [Photo], links: [String: [String: DuplicateLink]]) {
        guard let keeper = photos.first else { return nil }
        self.init(
            id: photos.map(\.id).sorted().joined(separator: "|"),
            kind: .burst,
            photos: photos,
            recommendedKeeperID: keeper.id,
            reason: "",
            links: links
        )
        guard let match = match(keeping: keeper.id) else { return nil }
        kind = match.kind
        reason = match.reason
        maxVisualDistance = match.maxVisualDistance
    }

    /// The photos that may be removed when `keeperID` is kept: only those that match it directly.
    /// A copy of a copy can be a different picture.
    public func removable(keeping keeperID: String) -> [Photo] {
        let direct = links[keeperID] ?? [:]
        return photos.filter { $0.id != keeperID && direct[$0.id] != nil }
    }

    public func match(keeping keeperID: String) -> Match? {
        let direct = links[keeperID] ?? [:]
        let used = photos.compactMap { $0.id == keeperID ? nil : direct[$0.id] }
        guard let weakest = used.max(by: { $0.weakness < $1.weakness }) else { return nil }

        let distances = used.compactMap(\.distance)
        let maxDistance = distances.max()
        let reason: String
        switch weakest.basis {
        case .timeTitleAndSize:
            reason = "Same capture time, title & resolution"
        case .titleAndSize:
            reason = "Same title & resolution"
        case .appearance:
            let percent = maxDistance.flatMap(Self.similarityPercent) ?? 0
            reason = used.count == 1 ? "\(percent)% visual match" : "At least \(percent)% visual match"
        case let .uncompared(clue):
            switch clue {
            case .timeAndTitle: reason = "Same capture time & title, not compared yet"
            case .timeAndSize: reason = "Same capture time & resolution, not compared yet"
            case .titleAndSize: reason = "Same title & resolution, not compared yet"
            }
        case .burst:
            let seconds = used.map { link -> Int in
                if case let .burst(seconds) = link.basis { return seconds }
                return 0
            }.max() ?? 0
            reason = seconds == 0
                ? "\(used.count + 1) frames taken in the same second"
                : "\(used.count + 1) frames taken within \(seconds)s of the kept one"
        }
        return Match(
            kind: weakest.kind,
            reason: reason,
            maxVisualDistance: maxDistance,
            isVisuallyVerified: distances.count == used.count
        )
    }

    /// The group that is left once `ids` are gone, or `nil` when no two remaining photos match.
    /// Keeps this group's ID.
    public func removing(_ ids: Set<String>) -> DuplicateGroup? {
        let remaining = photos.filter { !ids.contains($0.id) }
        var rest = self
        rest.photos = remaining
        for keeper in remaining {
            let matches = rest.removable(keeping: keeper.id)
            if !matches.isEmpty {
                rest = DuplicateGroup(keeperFirst: [keeper] + matches, links: links) ?? rest
                rest.id = id
                return rest
            }
        }
        return nil
    }

    /// Human-readable similarity percentage of the weakest match to the recommended keeper.
    public var similarityPercent: Int? { maxVisualDistance.flatMap(Self.similarityPercent) }

    private static func similarityPercent(_ distance: Float) -> Int? {
        guard distance.isFinite else { return nil }
        // For L2-normalized vectors, cosine similarity = 1 - d^2 / 2.
        let cosSim = max(0, min(1, 1.0 - (distance * distance) / 2.0))
        return Int((cosSim * 100.0).rounded())
    }
}

/// Local image/video metadata extracted cheaply from file headers for pre-upload duplicate checks.
public struct LocalUploadFingerprint: Hashable, Sendable {
    public var url: URL
    public var titleStem: String
    public var dateTaken: Date?
    public var pixelWidth: Int?
    public var pixelHeight: Int?

    public init(
        url: URL,
        titleStem: String,
        dateTaken: Date? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) {
        self.url = url
        self.titleStem = titleStem
        self.dateTaken = dateTaken
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// A potential match between a staged local upload file and an existing photo in the local SQLite index.
public struct UploadDuplicateMatch: Identifiable, Hashable, Sendable {
    public var id: String { photo.id }
    public var photo: Photo
    public var reason: String
    public var isHighConfidence: Bool

    public init(photo: Photo, reason: String, isHighConfidence: Bool) {
        self.photo = photo
        self.reason = reason
        self.isHighConfidence = isHighConfidence
    }
}

/// Extracts Apple Vision `VNFeaturePrintObservation` embeddings locally on Apple Silicon / macOS
/// with zero third-party dependencies.
public enum VisualFeatureExtractor {
    public struct Embedding: Sendable, Equatable {
        public var revision: Int
        public var vector: [Float]

        public init(revision: Int, vector: [Float]) {
            self.revision = revision
            self.vector = vector
        }
    }

    private static let maxAllowedPixels: Int64 = 100_000_000
    private static let maxAllowedDimension: Int = 20_000
    private static let featureThumbnailMaxPixelSize: Int = 512

    /// Extracts an L2-normalized feature vector from raw encoded image bytes (JPEG/PNG/HEIC/etc.),
    /// rejecting decompression bombs and downsampling directly to 512px via ImageIO thumbnail decoding.
    public static func extract(from imageData: Data) throws -> Embedding {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOptions as CFDictionary) else {
            throw VisionError.imageUnreadable
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue {
            guard width > 0,
                  height > 0,
                  width <= maxAllowedDimension,
                  height <= maxAllowedDimension,
                  Int64(width) * Int64(height) <= maxAllowedPixels
            else {
                throw VisionError.imageUnreadable
            }
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: featureThumbnailMaxPixelSize,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw VisionError.imageUnreadable
        }
        return try extract(from: cgImage)
    }

    /// Extracts an L2-normalized feature vector from a `CGImage`.
    public static func extract(from cgImage: CGImage) throws -> Embedding {
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let primary = VNGenerateImageFeaturePrintRequest()
        let activeRequest: VNGenerateImageFeaturePrintRequest

        do {
            try handler.perform([primary])
            activeRequest = primary
        } catch {
            // Fall back to CPU compute device when GPU/IOSurface is unavailable (e.g. headless CI).
            let fallback = VNGenerateImageFeaturePrintRequest()
            if let devices = try? fallback.supportedComputeStageDevices,
               let cpu = devices[.main]?.first(where: {
                   if case .cpu = $0 { return true }
                   return false
               }) {
                fallback.setComputeDevice(cpu, for: .main)
            }
            try handler.perform([fallback])
            activeRequest = fallback
        }

        guard let observation = activeRequest.results?.first as? VNFeaturePrintObservation else {
            throw VisionError.imageUnreadable
        }

        let count = observation.elementCount
        guard count > 0 else {
            throw VisionError.imageUnreadable
        }

        var floats = [Float](repeating: 0, count: count)
        if observation.elementType == .float {
            let expectedBytes = count * MemoryLayout<Float>.size
            guard observation.data.count >= expectedBytes else {
                throw VisionError.imageUnreadable
            }
            _ = floats.withUnsafeMutableBytes { dst in
                observation.data.copyBytes(to: dst, count: expectedBytes)
            }
        } else if observation.elementType == .double {
            let expectedBytes = count * MemoryLayout<Double>.size
            guard observation.data.count >= expectedBytes else {
                throw VisionError.imageUnreadable
            }
            var doubles = [Double](repeating: 0, count: count)
            _ = doubles.withUnsafeMutableBytes { dst in
                observation.data.copyBytes(to: dst, count: expectedBytes)
            }
            floats = doubles.map(Float.init)
        } else {
            throw VisionError.imageUnreadable
        }

        return Embedding(revision: activeRequest.revision, vector: normalizeL2(floats))
    }

    /// L2-normalizes a vector using Accelerate so Euclidean and cosine distances are scale-invariant.
    public static func normalizeL2(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return [] }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        guard sumSq.isFinite else { return [] }
        let norm = sqrt(sumSq)
        guard norm.isFinite else { return [] }
        guard norm > 1e-8 else { return vector }
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &inv, &out, 1, vDSP_Length(vector.count))
        return out.allSatisfy(\.isFinite) ? out : []
    }

    /// Fast SIMD Euclidean distance between two equal-length embeddings via Accelerate.
    public static func distance(_ a: [Float], _ b: [Float]) -> Float {
        let n = a.count
        guard n > 0, n == b.count else { return .greatestFiniteMagnitude }
        var distSq: Float = 0
        vDSP_distancesq(a, 1, b, 1, &distSq, vDSP_Length(n))
        guard distSq.isFinite else { return .greatestFiniteMagnitude }
        if distSq < -1e-5 { return .greatestFiniteMagnitude }
        return sqrt(max(0, distSq))
    }

    /// Encodes a `[Float]` embedding into compact little-endian bytes for SQLite BLOB storage.
    public static func encodeVector(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { buf in
            Data(buffer: buf)
        }
    }

    /// Decodes a SQLite BLOB back into a `[Float]` embedding, rejecting malformed or non-finite payloads.
    public static func decodeVector(_ data: Data) -> [Float] {
        let stride = MemoryLayout<Float>.size
        guard data.count > 0, data.count % stride == 0 else { return [] }
        let count = data.count / stride
        var out = [Float](repeating: 0, count: count)
        _ = out.withUnsafeMutableBytes { dst in
            data.copyBytes(to: dst, count: count * stride)
        }
        guard out.allSatisfy(\.isFinite) else { return [] }
        return out
    }
}

/// Pure, testable duplicate and burst clustering engine combining SQLite metadata with
/// on-device Vision feature-print embeddings.
public enum DuplicateFinder {
    public struct Options: Equatable, Sendable {
        public var sensitivity: DuplicateSensitivity
        public var burstWindowSeconds: TimeInterval
        public var includeBursts: Bool

        public init(
            sensitivity: DuplicateSensitivity = .balanced,
            burstWindowSeconds: TimeInterval = 5.0,
            includeBursts: Bool = true
        ) {
            self.sensitivity = sensitivity
            self.burstWindowSeconds = burstWindowSeconds
            self.includeBursts = includeBursts
        }
    }

    public struct Scan: Sendable {
        public var groups: [DuplicateGroup] = []
        /// Photos to fingerprint first, because details alone suggest that they have a copy. The two
        /// photos of a pair are next to each other, and the likeliest pairs come first.
        public var worthComparing: [String] = []
    }

    public static func findGroups(
        photos: [Photo],
        embeddings: [String: [Float]] = [:],
        albumCounts: [String: Int] = [:],
        options: Options = Options()
    ) -> [DuplicateGroup] {
        scan(photos: photos, embeddings: embeddings, albumCounts: albumCounts, options: options).groups
    }

    /// Finds exact metadata duplicates, visually identical re-uploads, and near-identical bursts.
    ///
    /// Matches are never chained: every photo in a group matches its keeper directly, because the
    /// rest of the group is what gets offered for permanent deletion.
    public static func scan(
        photos allPhotos: [Photo],
        embeddings: [String: [Float]] = [:],
        albumCounts: [String: Int] = [:],
        options: Options = Options()
    ) -> Scan {
        // The same photo listed twice must never look like its own duplicate.
        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(allPhotos.count)
        var photos: [Photo] = []
        photos.reserveCapacity(allPhotos.count)
        for photo in allPhotos where indexByID[photo.id] == nil {
            indexByID[photo.id] = photos.count
            photos.append(photo)
        }
        guard photos.count >= 2 else { return Scan() }

        let count = photos.count
        let normalizedTitles = photos.map { normalizeTitle($0.title) }
        let vectors: [[Float]?] = photos.map { photo in
            guard let vector = embeddings[photo.id], !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return nil }
            return vector
        }
        let burstWindow = options.burstWindowSeconds.isFinite ? max(0, options.burstWindowSeconds) : 0

        var byTakenSecond: [Int64: [Int]] = [:]
        var byNormalizedTitle: [String: [Int]] = [:]
        for i in 0..<count {
            if let second = takenSecond(photos[i]) {
                byTakenSecond[second, default: []].append(i)
            }
            if !normalizedTitles[i].isEmpty {
                byNormalizedTitle[normalizedTitles[i], default: []].append(i)
            }
        }

        // More photos than this in one second means a stamped or stripped clock, not a camera.
        let maxTakenSecondBucket = 100
        let maxTitleBucket = 25

        // Titles without their numbers. "IMG_0101" and "IMG_0102" are a camera's next shot, not a retitled copy.
        let stems = photos.map { photo -> (title: Substring, withoutNumbers: String) in
            let stem = lowercasedStem(photo.title)
            return (stem, stem.filter { !$0.isNumber })
        }
        func areNumberedFrames(_ i: Int, _ j: Int) -> Bool {
            !stems[i].title.isEmpty && !stems[j].title.isEmpty
                && stems[i].withoutNumbers == stems[j].withoutNumbers && stems[i].title != stems[j].title
        }

        var reusedNames: [UInt64] = []
        func classify(_ i: Int, _ j: Int) -> DuplicateLink? {
            let a = photos[i]
            let b = photos[j]
            var distance: Float?
            if let va = vectors[i], let vb = vectors[j], va.count == vb.count {
                distance = VisualFeatureExtractor.distance(va, vb)
            }
            let looksSame = distance.map { $0 <= options.sensitivity.visualDuplicateMaxDistance }
            let sameSize = hasMatchingDimensions(a, b)
            let sameTitle = !normalizedTitles[i].isEmpty
                && normalizedTitles[i] == normalizedTitles[j]
                && !isNumberedSeries(a.title, b.title)
            var secondsApart: Int64?
            if let ta = takenSecond(a), let tb = takenSecond(b) { secondsApart = abs(ta - tb) }

            let hasOtherDate = secondsApart.map { $0 != 0 } ?? (!b.isDateTakenUnknown && b.dateTaken.map {
                a.wasTakenAtAnotherTime(than: $0, granularity: b.dateTakenGranularity)
            } ?? false)

            if sameTitle, sameSize {
                if secondsApart == 0, looksSame ?? true {
                    return DuplicateLink(basis: .timeTitleAndSize, distance: distance)
                }
                // Scans and camera files share names and sizes, so without a shared moment it takes a look.
                if looksSame == true, !hasOtherDate, a.isDateTakenUnknown == b.isDateTakenUnknown {
                    return DuplicateLink(basis: .titleAndSize, distance: distance)
                }
            }

            // Details that a retitled, resized, or stripped copy still shares with the original.
            let isNearInTime = secondsApart.map { TimeInterval($0) <= burstWindow } ?? false
            if distance == nil {
                if secondsApart == 0, let second = takenSecond(a) {
                    if sameTitle { return DuplicateLink(basis: .uncompared(.timeAndTitle)) }
                    let isStampedDate = byTakenSecond[second, default: []].count > maxTakenSecondBucket
                    if sameSize, !isStampedDate, !areNumberedFrames(i, j) {
                        return DuplicateLink(basis: .uncompared(.timeAndSize))
                    }
                } else if sameTitle, sameSize, !isNearInTime {
                    if !hasOtherDate { return DuplicateLink(basis: .uncompared(.titleAndSize)) }
                    // Most are a camera reusing its file names: worth a comparison, but not worth showing.
                    reusedNames.append(UInt64(i) << 32 | UInt64(j))
                    return nil
                }
            }

            // Shots taken seconds apart are different frames, however alike they look.
            if looksSame == true, !(isNearInTime && secondsApart != 0) {
                return DuplicateLink(basis: .appearance, distance: distance)
            }

            guard options.includeBursts, isNearInTime, let secondsApart else { return nil }
            let link = DuplicateLink(basis: .burst(seconds: Int(secondsApart)), distance: distance)
            if let distance {
                return distance <= options.sensitivity.burstVisualMaxDistance ? link : nil
            }
            // Without fingerprints, only group very tight bursts from what looks like one camera.
            guard secondsApart <= 2, sameSize else { return nil }
            if secondsApart == 0, let second = takenSecond(a),
               byTakenSecond[second, default: []].count > maxTakenSecondBucket {
                return nil
            }
            return link
        }

        // Every way of proposing a pair goes through `classify`, so a pair gets the same verdict from all of them.
        var links: [UInt64: DuplicateLink] = [:]
        func consider(_ x: Int, _ y: Int) {
            let i = min(x, y)
            let j = max(x, y)
            let key = UInt64(i) << 32 | UInt64(j)
            guard links[key] == nil, let link = classify(i, j) else { return }
            links[key] = link
        }
        func considerAllPairs(in indices: [Int]) {
            for a in 0..<indices.count {
                for b in (a + 1)..<max(a + 1, indices.count) {
                    consider(indices[a], indices[b])
                }
            }
        }

        // 1. Metadata passes, bucketed by capture second and by title to stay close to O(N)
        for (_, indices) in byTakenSecond where indices.count >= 2 {
            if indices.count <= maxTakenSecondBucket {
                considerAllPairs(in: indices)
            } else {
                for (_, sameTitle) in Dictionary(grouping: indices, by: { normalizedTitles[$0] })
                    where sameTitle.count >= 2 && sameTitle.count <= maxTitleBucket {
                    considerAllPairs(in: sameTitle)
                }
            }
        }
        for (_, indices) in byNormalizedTitle where indices.count >= 2 && indices.count <= maxTitleBucket {
            considerAllPairs(in: indices)
        }

        // 2. Burst pass (tight chronological window)
        if options.includeBursts && burstWindow > 0 {
            let dated = (0..<count)
                .filter { photos[$0].momentTaken != nil }
                .sorted { photos[$0].dateTaken! < photos[$1].dateTaken! }
            let maxBurstFanOut = 32
            for position in dated.indices {
                let start = photos[dated[position]].dateTaken!
                for next in dated[(position + 1)...].prefix(maxBurstFanOut) {
                    guard photos[next].dateTaken!.timeIntervalSince(start) <= burstWindow else { break }
                    consider(dated[position], next)
                }
            }
        }

        // 3. Visual pass across all fingerprints (catches re-uploads with different names, dates, or resolutions)
        var embeddedByDim: [Int: [Int]] = [:]
        for index in 0..<count {
            if let vector = vectors[index] { embeddedByDim[vector.count, default: []].append(index) }
        }
        for (dim, indices) in embeddedByDim where indices.count >= 2 {
            if indices.count < 64 {
                considerAllPairs(in: indices)
            } else {
                for (i, j, _) in findVisualPairsBLAS(
                    photoIndices: indices,
                    dim: dim,
                    photos: photos,
                    embeddings: embeddings,
                    dupThreshold: options.sensitivity.visualDuplicateMaxDistance
                ) {
                    consider(i, j)
                }
            }
        }

        // 4. Build groups around the best photos first, taking only direct matches of each.
        var duplicateNeighbors: [Int: [Int]] = [:]
        var possibleNeighbors: [Int: [Int]] = [:]
        var burstNeighbors: [Int: [Int]] = [:]
        var uncompared: [(weakness: Int, key: UInt64)] = []
        for (key, link) in links {
            let i = Int(key >> 32)
            let j = Int(key & 0xFFFF_FFFF)
            if link.distance == nil, link.kind != .burst { uncompared.append((link.weakness, key)) }
            switch link.kind {
            case .exactMetadata, .visualDuplicate:
                duplicateNeighbors[i, default: []].append(j)
                duplicateNeighbors[j, default: []].append(i)
            case .possible:
                possibleNeighbors[i, default: []].append(j)
                possibleNeighbors[j, default: []].append(i)
            case .burst:
                burstNeighbors[i, default: []].append(j)
                burstNeighbors[j, default: []].append(i)
            }
        }

        var worthComparing: [String] = []
        var isListed = Set<Int>()
        uncompared.sort { ($0.weakness, $0.key) < ($1.weakness, $1.key) }
        for key in uncompared.map(\.key) + reusedNames.sorted() {
            for index in [Int(key >> 32), Int(key & 0xFFFF_FFFF)]
                where vectors[index] == nil && isListed.insert(index).inserted {
                worthComparing.append(photos[index].id)
            }
        }

        let linked = Set(duplicateNeighbors.keys).union(possibleNeighbors.keys).union(burstNeighbors.keys)
        let ranked = rankKeepers(linked.map { photos[$0] }, albumCounts: albumCounts).map { indexByID[$0.id]! }
        var rank = [Int](repeating: .max, count: count)
        for (position, index) in ranked.enumerated() { rank[index] = position }

        // Large enough for any real set of copies, small enough to review.
        let maxGroupSize = 200

        func collectGroups(from neighbors: [Int: [Int]], unavailable: inout Set<Int>) -> [DuplicateGroup] {
            var groups: [DuplicateGroup] = []
            for keeper in ranked where !unavailable.contains(keeper) {
                let matches = (neighbors[keeper] ?? [])
                    .filter { !unavailable.contains($0) }
                    .sorted { rank[$0] < rank[$1] }
                    .prefix(maxGroupSize - 1)
                guard !matches.isEmpty else { continue }
                let members = [keeper] + matches
                unavailable.formUnion(members)

                let memberSet = Set(members)
                var memberLinks: [String: [String: DuplicateLink]] = [:]
                for member in members {
                    for other in neighbors[member] ?? [] where memberSet.contains(other) {
                        let key = UInt64(min(member, other)) << 32 | UInt64(max(member, other))
                        memberLinks[photos[member].id, default: [:]][photos[other].id] = links[key]
                    }
                }
                if let group = DuplicateGroup(keeperFirst: members.map { photos[$0] }, links: memberLinks) {
                    groups.append(group)
                }
            }
            return groups
        }

        var grouped = Set<Int>()
        let duplicateGroups = collectGroups(from: duplicateNeighbors, unavailable: &grouped)
        // The best copy stands in for its duplicates in the later groups, so no photo is offered for deletion twice.
        for group in duplicateGroups { grouped.remove(indexByID[group.recommendedKeeperID]!) }
        let possibleGroups = collectGroups(from: possibleNeighbors, unavailable: &grouped)
        for group in possibleGroups { grouped.remove(indexByID[group.recommendedKeeperID]!) }
        var groups = duplicateGroups + possibleGroups + collectGroups(from: burstNeighbors, unavailable: &grouped)

        // Sort groups: exact duplicates, visual matches, possible duplicates, then bursts; larger groups first.
        groups.sort { lhs, rhs in
            let lOrder = kindPriority(lhs.kind)
            let rOrder = kindPriority(rhs.kind)
            if lOrder != rOrder { return lOrder < rOrder }
            if lhs.photos.count != rhs.photos.count { return lhs.photos.count > rhs.photos.count }
            let lDate = lhs.photos.first?.dateTaken ?? lhs.photos.first?.dateUploaded ?? .distantPast
            let rDate = rhs.photos.first?.dateTaken ?? rhs.photos.first?.dateUploaded ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.id < rhs.id
        }

        return Scan(groups: groups, worthComparing: worthComparing)
    }

    /// What deleting `copies` would lose for good, because only tags and albums can be merged.
    public struct UniqueDetails: Equatable, Sendable {
        public var titles = 0
        public var descriptions = 0
        public var locations = 0
    }

    public static func uniqueDetails(in copies: [Photo], missingFrom keeper: Photo) -> UniqueDetails {
        func text(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        var details = UniqueDetails()
        for copy in copies {
            if text(keeper.title).isEmpty, !text(copy.title).isEmpty { details.titles += 1 }
            if !text(copy.description).isEmpty, text(copy.description) != text(keeper.description) {
                details.descriptions += 1
            }
            if copy.hasLocation, !keeper.hasLocation { details.locations += 1 }
        }
        return details
    }

    private static func takenSecond(_ photo: Photo) -> Int64? {
        photo.momentTaken.map { Int64($0.timeIntervalSince1970.rounded()) }
    }

    /// Tiled parallel `cblas_sgemm` visual similarity search over a contiguous `N × D` row-major matrix.
    private static func findVisualPairsBLAS(
        photoIndices: [Int],
        dim: Int,
        photos: [Photo],
        embeddings: [String: [Float]],
        dupThreshold: Float
    ) -> [(Int, Int, Float)] {
        let n = photoIndices.count
        var matrix = [Float](repeating: 0, count: n * dim)
        var normsSq = [Float](repeating: 0, count: n)
        var allUnit = true

        matrix.withUnsafeMutableBufferPointer { dst in
            let base = dst.baseAddress!
            for row in 0..<n {
                let vec = embeddings[photos[photoIndices[row]].id]!
                var sumSq: Float = 0
                vDSP_svesq(vec, 1, &sumSq, vDSP_Length(dim))
                normsSq[row] = sumSq
                if abs(sumSq - 1.0) > 1e-3 {
                    allUnit = false
                }
                vec.withUnsafeBufferPointer { src in
                    base.advanced(by: row * dim).update(from: src.baseAddress!, count: dim)
                }
            }
        }

        let tileSize = 512
        let numTiles = (n + tileSize - 1) / tileSize
        var tiles: [(ti: Int, tj: Int)] = []
        tiles.reserveCapacity((numTiles * (numTiles + 1)) / 2)
        for ti in 0..<numTiles {
            for tj in ti..<numTiles {
                tiles.append((ti, tj))
            }
        }

        let dupThresholdSq = dupThreshold * dupThreshold
        let dotScreen = 1.0 - dupThresholdSq / 2.0 - 1e-4
        let distSqScreen = dupThresholdSq + 2e-4
        let sharedMatrix = matrix
        let sharedNormsSq = normsSq
        let sharedAllUnit = allUnit
        let sharedTiles = tiles
        let collected = Mutex<[(Int, Int, Float)]>([])

        DispatchQueue.concurrentPerform(iterations: sharedTiles.count) { tileIdx in
            let (ti, tj) = sharedTiles[tileIdx]
            let rowStart = ti * tileSize
            let rowEnd = min(rowStart + tileSize, n)
            let rowsA = rowEnd - rowStart
            let colStart = tj * tileSize
            let colEnd = min(colStart + tileSize, n)
            let rowsB = colEnd - colStart

            var cBuf = [Float](repeating: 0, count: rowsA * rowsB)
            var localHits: [(Int, Int, Float)] = []

            sharedMatrix.withUnsafeBufferPointer { matPtr in
                let aPtr = matPtr.baseAddress!.advanced(by: rowStart * dim)
                let bPtr = matPtr.baseAddress!.advanced(by: colStart * dim)

                cBuf.withUnsafeMutableBufferPointer { cPtr in
                    cblas_sgemm(
                        CblasRowMajor,
                        CblasNoTrans,
                        CblasTrans,
                        Int32(rowsA),
                        Int32(rowsB),
                        Int32(dim),
                        1.0,
                        aPtr,
                        Int32(dim),
                        bPtr,
                        Int32(dim),
                        0.0,
                        cPtr.baseAddress!,
                        Int32(rowsB)
                    )
                }

                for r in 0..<rowsA {
                    let globalA = rowStart + r
                    let cStart = (ti == tj) ? (r + 1) : 0
                    let rowOffset = r * rowsB
                    let normA = sharedNormsSq[globalA]
                    for c in cStart..<rowsB {
                        let dot = cBuf[rowOffset + c]
                        guard dot.isFinite else { continue }
                        let globalB = colStart + c
                        let passesScreen: Bool
                        if sharedAllUnit {
                            passesScreen = dot >= dotScreen
                        } else {
                            passesScreen = (normA + sharedNormsSq[globalB] - 2.0 * dot) <= distSqScreen
                        }
                        if passesScreen {
                            var distSq: Float = 0
                            vDSP_distancesq(
                                aPtr.advanced(by: r * dim), 1,
                                bPtr.advanced(by: c * dim), 1,
                                &distSq,
                                vDSP_Length(dim)
                            )
                            guard distSq.isFinite, distSq >= -1e-5 else { continue }
                            let dist = sqrt(max(0, distSq))
                            if dist <= dupThreshold {
                                localHits.append((photoIndices[globalA], photoIndices[globalB], dist))
                            }
                        }
                    }
                }
            }

            if !localHits.isEmpty {
                collected.withLock { $0.append(contentsOf: localHits) }
            }
        }

        var hits = collected.withLock { $0 }
        hits.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
        return hits
    }

    /// Scores candidates in a duplicate group so the highest-quality, most-curated copy comes first.
    public static func rankKeepers(_ photos: [Photo], albumCounts: [String: Int] = [:]) -> [Photo] {
        let scored = photos.map { photo in
            (photo: photo, score: keeperScore(for: photo, albumCount: albumCounts[photo.id] ?? 0))
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let lUp = lhs.photo.dateUploaded ?? .distantFuture
            let rUp = rhs.photo.dateUploaded ?? .distantFuture
            if lUp != rUp { return lUp < rUp }
            return lhs.photo.id < rhs.photo.id
        }.map(\.photo)
    }

    public static func keeperScore(for photo: Photo, albumCount: Int) -> Double {
        let width = max(0, photo.originalWidth ?? 0)
        let height = max(0, photo.originalHeight ?? 0)
        let megapixels = (Double(width) * Double(height)) / 1_000_000.0
        var score = megapixels * 20.0
        score += Double(albumCount) * 45.0
        score += Double(photo.faves) * 12.0
        score += Double(photo.comments) * 8.0
        score += min(50.0, Double(photo.views) * 0.25)
        score += Double(photo.tags.count) * 3.0
        if !photo.description.allSatisfy(\.isWhitespace) { score += 12.0 }
        if !photo.title.allSatisfy(\.isWhitespace) { score += 4.0 }
        if photo.hasLocation { score += 8.0 }
        return score
    }

    private static let knownTitleExtensions = [
        ".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".tif", ".tiff", ".webp", ".mov", ".mp4", ".m4v",
    ]

    /// Normalizes a photo title or filename stem for duplicate comparison, ignoring common
    /// extensions and copy suffixes like `" (1)"` or `"_copy"` in linear time without regex backtracking.
    public static func normalizeTitle(_ raw: String) -> String {
        let lower = lowercasedStem(raw)
        guard !lower.isEmpty, lower != "untitled" else { return "" }

        // Linear-time trailing-suffix strip equivalent to `(\s*\(\d+\)|\s*[-_ ]copy(\s*\d+)?)$`.
        var sub = stripTrailingCopySuffix(lower)

        while let first = sub.first, first.isWhitespace {
            sub = sub.dropFirst()
        }
        while let last = sub.last, last.isWhitespace {
            sub = sub.dropLast()
        }
        return sub.count >= 3 ? String(sub) : ""
    }

    private static func lowercasedStem(_ raw: String) -> Substring {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()[...]
        let ext = knownTitleExtensions.first { lower.hasSuffix($0) }
        return lower.dropLast(ext?.count ?? 0)
    }

    /// True for titles like "Wedding (1)" and "Wedding (2)". Batch renaming numbers different photos
    /// this way, so only a photo without a suffix can be the original of one with it.
    private static func isNumberedSeries(_ a: String, _ b: String) -> Bool {
        let stemA = lowercasedStem(a)
        let stemB = lowercasedStem(b)
        return stemA != stemB
            && stripTrailingCopySuffix(stemA) != stemA
            && stripTrailingCopySuffix(stemB) != stemB
    }

    private static func stripTrailingCopySuffix(_ sub: Substring) -> Substring {
        guard !sub.isEmpty else { return sub }
        let start = sub.startIndex

        // Pattern 1: `\s*\(\d+\)$`
        if sub.last == ")" {
            var idx = sub.index(before: sub.endIndex)
            var digitCount = 0
            while idx > start {
                let prev = sub.index(before: idx)
                let ch = sub[prev]
                if ch.isASCII && ch.isNumber {
                    digitCount += 1
                    idx = prev
                } else {
                    break
                }
            }
            if digitCount > 0 && idx > start {
                let parenIdx = sub.index(before: idx)
                if sub[parenIdx] == "(" {
                    var wsIdx = parenIdx
                    while wsIdx > start {
                        let prev = sub.index(before: wsIdx)
                        if sub[prev].isWhitespace {
                            wsIdx = prev
                        } else {
                            break
                        }
                    }
                    return sub[start..<wsIdx]
                }
            }
        }

        // Pattern 2: `\s*[-_ ]copy(\s*\d+)?$`
        var idx = sub.endIndex
        var trailingDigits = 0
        while idx > start {
            let prev = sub.index(before: idx)
            let ch = sub[prev]
            if ch.isASCII && ch.isNumber {
                trailingDigits += 1
                idx = prev
            } else {
                break
            }
        }
        if trailingDigits > 0 {
            while idx > start {
                let prev = sub.index(before: idx)
                if sub[prev].isWhitespace {
                    idx = prev
                } else {
                    break
                }
            }
        }

        let beforeCopy = sub[start..<idx]
        if beforeCopy.hasSuffix("copy") {
            let copyStart = sub.index(idx, offsetBy: -4)
            if copyStart > start {
                let sepIdx = sub.index(before: copyStart)
                let sep = sub[sepIdx]
                if sep == "-" || sep == "_" || sep == " " {
                    var wsIdx = sepIdx
                    while wsIdx > start {
                        let prev = sub.index(before: wsIdx)
                        if sub[prev].isWhitespace {
                            wsIdx = prev
                        } else {
                            break
                        }
                    }
                    return sub[start..<wsIdx]
                }
            }
        }

        return sub
    }

    private static func hasMatchingDimensions(_ a: Photo, _ b: Photo) -> Bool {
        guard let w1 = a.originalWidth, let h1 = a.originalHeight,
              let w2 = b.originalWidth, let h2 = b.originalHeight,
              w1 > 0, h1 > 0, w2 > 0, h2 > 0
        else { return false }
        return w1 == w2 && h1 == h2
    }

    private static func kindPriority(_ kind: DuplicateKind) -> Int {
        switch kind {
        case .exactMetadata: return 0
        case .visualDuplicate: return 1
        case .possible: return 2
        case .burst: return 3
        }
    }
}

/// Extracts EXIF capture timestamp and pixel dimensions from local upload files (header-only,
/// without decoding full bitmaps) and matches them against existing library photos.
public enum UploadDuplicateChecker {
    /// Reads lightweight EXIF date taken + pixel dimensions from a local media URL.
    public static func fingerprint(for url: URL) -> LocalUploadFingerprint {
        let stem = url.deletingPathExtension().lastPathComponent
        guard SecureFileIO.isRegularNonSymlinkFile(url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            return LocalUploadFingerprint(url: url, titleStem: stem)
        }

        let width = props[kCGImagePropertyPixelWidth] as? Int
        let height = props[kCGImagePropertyPixelHeight] as? Int

        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let rawDate = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)

        let parsedDate = parseExifDate(rawDate)
        return LocalUploadFingerprint(
            url: url,
            titleStem: stem,
            dateTaken: parsedDate,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    /// Parses EXIF's `YYYY:MM:DD HH:MM:SS` wall-clock string into the same GMT `Date` format
    /// used by `Photo.dateTaken`.
    public static func parseExifDate(_ raw: String?) -> Date? {
        guard let raw, raw.count >= 19 else { return nil }
        let prefix = String(raw.prefix(19))
        let chars = Array(prefix)
        guard chars.count == 19 else { return nil }
        var normalized = chars
        if normalized[4] == ":" { normalized[4] = "-" }
        if normalized[7] == ":" { normalized[7] = "-" }
        return Photo.parseDateTaken(String(normalized))
    }

    /// Pure matching helper comparing a local upload fingerprint against candidate library photos.
    public static func match(
        fingerprint: LocalUploadFingerprint,
        against libraryPhotos: [Photo]
    ) -> [UploadDuplicateMatch] {
        let normalizedStem = DuplicateFinder.normalizeTitle(fingerprint.titleStem)
        var hits: [UploadDuplicateMatch] = []

        for photo in libraryPhotos {
            let sameTime: Bool = {
                guard let localDate = fingerprint.dateTaken, let remoteDate = photo.momentTaken else {
                    return false
                }
                return abs(localDate.timeIntervalSince(remoteDate)) <= 2.0
            }()

            let sameTitle: Bool = {
                guard !normalizedStem.isEmpty else { return false }
                let remoteStem = DuplicateFinder.normalizeTitle(photo.title)
                return !remoteStem.isEmpty && remoteStem == normalizedStem
            }()

            let sameDims: Bool = {
                guard let lw = fingerprint.pixelWidth, let lh = fingerprint.pixelHeight,
                      let rw = photo.originalWidth, let rh = photo.originalHeight
                else { return false }
                return (lw == rw && lh == rh) || (lw == rh && lh == rw)
            }()

            let isDateMissing = photo.isDateTakenUnknown && fingerprint.dateTaken != nil
            let datesDiffer = !sameTime && fingerprint.dateTaken.map { photo.wasTakenAtAnotherTime(than: $0) } ?? false

            // Capture time alone says nothing: burst frames and other cameras share it.
            let match: (reason: String, isHighConfidence: Bool)
            switch (sameTime, sameTitle, sameDims) {
            case (true, true, true): match = ("Matches capture time, title & resolution", true)
            case (true, true, false): match = ("Matches capture time & title", true)
            case (true, false, true): match = ("Same capture time & resolution, different title", false)
            case (false, true, true) where datesDiffer:
                match = ("Same title & resolution, different capture time", false)
            case (false, true, true) where isDateMissing:
                match = ("Same title & resolution, but Flickr has no capture time", false)
            case (false, true, true): match = ("Same title & resolution", true)
            case (false, true, false): match = ("Same title already in library", false)
            case (_, false, _): continue
            }
            hits.append(UploadDuplicateMatch(
                photo: photo,
                reason: match.reason,
                isHighConfidence: match.isHighConfidence
            ))
        }

        hits.sort { lhs, rhs in
            if lhs.isHighConfidence != rhs.isHighConfidence { return lhs.isHighConfidence }
            return lhs.photo.views > rhs.photo.views
        }
        return hits
    }
}
