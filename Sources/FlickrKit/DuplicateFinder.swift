import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Classification of a detected duplicate or burst cluster.
public enum DuplicateKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case exactMetadata
    case visualDuplicate
    case burst

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .exactMetadata: return "Exact Duplicate"
        case .visualDuplicate: return "Visual Match"
        case .burst: return "Burst Shot"
        }
    }

    public var shortLabel: String {
        switch self {
        case .exactMetadata: return "Exact"
        case .visualDuplicate: return "Visual"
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

/// A cluster of exact duplicates, visually identical re-uploads, or near-identical burst frames.
public struct DuplicateGroup: Identifiable, Equatable, Sendable {
    public var id: String
    public var kind: DuplicateKind
    /// Photos ordered best-recommended-keeper first.
    public var photos: [Photo]
    public var recommendedKeeperID: String
    /// Smallest L2 visual feature distance observed between any pair in the group (0 = identical).
    public var minVisualDistance: Float?
    public var reason: String

    public init(
        id: String,
        kind: DuplicateKind,
        photos: [Photo],
        recommendedKeeperID: String,
        minVisualDistance: Float? = nil,
        reason: String
    ) {
        self.id = id
        self.kind = kind
        self.photos = photos
        self.recommendedKeeperID = recommendedKeeperID
        self.minVisualDistance = minVisualDistance
        self.reason = reason
    }

    /// Human-readable similarity percentage derived from normalized L2 distance (`0...sqrt(2)`).
    public var similarityPercent: Int? {
        guard let d = minVisualDistance else { return nil }
        // For L2-normalized vectors, cosine similarity = 1 - d^2 / 2.
        let cosSim = max(0, min(1, 1.0 - (d * d) / 2.0))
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

    /// Extracts an L2-normalized feature vector from raw encoded image bytes (JPEG/PNG/HEIC/etc.).
    public static func extract(from imageData: Data) throws -> Embedding {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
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
        guard !vector.isEmpty else { return [] }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return vector }
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &inv, &out, 1, vDSP_Length(vector.count))
        return out
    }

    /// Fast SIMD Euclidean distance between two equal-length embeddings via Accelerate.
    public static func distance(_ a: [Float], _ b: [Float]) -> Float {
        let n = a.count
        guard n > 0, n == b.count else { return .greatestFiniteMagnitude }
        var distSq: Float = 0
        vDSP_distancesq(a, 1, b, 1, &distSq, vDSP_Length(n))
        return sqrt(max(0, distSq))
    }

    /// Encodes a `[Float]` embedding into compact little-endian bytes for SQLite BLOB storage.
    public static func encodeVector(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { buf in
            Data(buffer: buf)
        }
    }

    /// Decodes a SQLite BLOB back into a `[Float]` embedding.
    public static func decodeVector(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        _ = out.withUnsafeMutableBytes { dst in
            data.copyBytes(to: dst, count: count * MemoryLayout<Float>.size)
        }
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

    /// Finds exact metadata duplicates, visually identical re-uploads, and near-identical bursts.
    public static func findGroups(
        photos: [Photo],
        embeddings: [String: [Float]] = [:],
        albumCounts: [String: Int] = [:],
        options: Options = Options()
    ) -> [DuplicateGroup] {
        guard photos.count >= 2 else { return [] }

        let count = photos.count
        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var curr = x
            while parent[curr] != r {
                let next = parent[curr]
                parent[curr] = r
                curr = next
            }
            return r
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        // Track strongest match reason and minimum visual distance per unordered pair.
        struct PairEvidence {
            var isExactMetadata = false
            var isVisualDuplicate = false
            var isBurst = false
            var distance: Float?
            var reason: String
        }
        var pairEdges: [(Int, Int, PairEvidence)] = []

        let normalizedTitles = photos.map { normalizeTitle($0.title) }

        // 1. Metadata exact duplicate pass (O(N) bucketed by capture second and normalized title)
        var byTakenSecond: [Int64: [Int]] = [:]
        var byNormalizedTitle: [String: [Int]] = [:]

        for i in 0..<count {
            if let taken = photos[i].dateTaken {
                let sec = Int64(taken.timeIntervalSince1970.rounded())
                byTakenSecond[sec, default: []].append(i)
            }
            let title = normalizedTitles[i]
            if !title.isEmpty {
                byNormalizedTitle[title, default: []].append(i)
            }
        }

        for (_, indices) in byTakenSecond where indices.count >= 2 {
            for aIdx in 0..<indices.count {
                for bIdx in (aIdx + 1)..<indices.count {
                    let i = indices[aIdx]
                    let j = indices[bIdx]
                    let p1 = photos[i]
                    let p2 = photos[j]

                    let sameDims = hasMatchingDimensions(p1, p2)
                    let sameTitle = !normalizedTitles[i].isEmpty && normalizedTitles[i] == normalizedTitles[j]
                    let embDist = embeddingDistance(p1.id, p2.id, in: embeddings)

                    // If embeddings exist and strongly disagree (> 0.72), same-second shots from two
                    // different cameras or rapid panning aren't duplicates.
                    if let d = embDist, d > 0.72 { continue }

                    if sameDims || sameTitle {
                        union(i, j)
                        let detail: String
                        if sameTitle && sameDims {
                            detail = "Identical capture time, title & resolution"
                        } else if sameDims {
                            detail = "Identical capture time & resolution"
                        } else {
                            detail = "Identical capture time & title"
                        }
                        pairEdges.append((i, j, PairEvidence(
                            isExactMetadata: true,
                            distance: embDist,
                            reason: detail
                        )))
                    }
                }
            }
        }

        // Same non-generic normalized title + identical dimensions (catches re-uploads whose dates shifted or stripped)
        for (_, indices) in byNormalizedTitle where indices.count >= 2 && indices.count <= 25 {
            for aIdx in 0..<indices.count {
                for bIdx in (aIdx + 1)..<indices.count {
                    let i = indices[aIdx]
                    let j = indices[bIdx]
                    let p1 = photos[i]
                    let p2 = photos[j]
                    guard hasMatchingDimensions(p1, p2) else { continue }
                    let embDist = embeddingDistance(p1.id, p2.id, in: embeddings)
                    if let d = embDist, d > options.sensitivity.visualDuplicateMaxDistance + 0.12 {
                        continue
                    }
                    union(i, j)
                    pairEdges.append((i, j, PairEvidence(
                        isExactMetadata: true,
                        distance: embDist,
                        reason: "Identical title & resolution"
                    )))
                }
            }
        }

        // 2. Burst pass (tight chronological window, visually verified when embeddings are present)
        if options.includeBursts && options.burstWindowSeconds > 0 {
            let datedIndices = (0..<count)
                .filter { photos[$0].dateTaken != nil }
                .sorted { photos[$0].dateTaken! < photos[$1].dateTaken! }

            for idx in 0..<datedIndices.count {
                let i = datedIndices[idx]
                let t1 = photos[i].dateTaken!
                var nextIdx = idx + 1
                while nextIdx < datedIndices.count {
                    let j = datedIndices[nextIdx]
                    let t2 = photos[j].dateTaken!
                    let dt = t2.timeIntervalSince(t1)
                    if dt > options.burstWindowSeconds { break }

                    let embDist = embeddingDistance(photos[i].id, photos[j].id, in: embeddings)
                    if let d = embDist {
                        if d <= options.sensitivity.visualDuplicateMaxDistance {
                            union(i, j)
                            pairEdges.append((i, j, PairEvidence(
                                isVisualDuplicate: true,
                                isBurst: true,
                                distance: d,
                                reason: "Near-identical frames within \(Int(max(1, dt.rounded())))s"
                            )))
                        } else if d <= options.sensitivity.burstVisualMaxDistance {
                            union(i, j)
                            pairEdges.append((i, j, PairEvidence(
                                isBurst: true,
                                distance: d,
                                reason: "Burst sequence within \(Int(max(1, dt.rounded())))s"
                            )))
                        }
                    } else if dt <= min(2.0, options.burstWindowSeconds) && hasMatchingDimensions(photos[i], photos[j]) {
                        // Without visual embeddings yet, only group very tight bursts (<= 2s) of identical dimensions.
                        union(i, j)
                        pairEdges.append((i, j, PairEvidence(
                            isBurst: true,
                            distance: nil,
                            reason: "Rapid burst within \(Int(max(1, dt.rounded())))s"
                        )))
                    }
                    nextIdx += 1
                }
            }
        }

        // 3. Visual similarity pass across all embedded photos (catches re-uploads with different names/dates/resolutions)
        let embeddedIndices = (0..<count).filter { embeddings[photos[$0].id] != nil }
        if embeddedIndices.count >= 2 {
            let vecs = embeddedIndices.map { embeddings[photos[$0].id]! }
            let dupThreshold = options.sensitivity.visualDuplicateMaxDistance

            for a in 0..<embeddedIndices.count {
                let i = embeddedIndices[a]
                let va = vecs[a]
                for b in (a + 1)..<embeddedIndices.count {
                    let vb = vecs[b]
                    guard va.count == vb.count else { continue }
                    let dist = VisualFeatureExtractor.distance(va, vb)
                    if dist <= dupThreshold {
                        let j = embeddedIndices[b]
                        union(i, j)
                        pairEdges.append((i, j, PairEvidence(
                            isVisualDuplicate: true,
                            distance: dist,
                            reason: "Visually identical (\(Int(((1.0 - (dist * dist) / 2.0) * 100).rounded()))% match)"
                        )))
                    }
                }
            }
        }

        // 4. Assemble connected components and rank the recommended keeper in each group.
        var components: [Int: [Int]] = [:]
        for i in 0..<count {
            components[find(i), default: []].append(i)
        }

        var edgesByRoot: [Int: [PairEvidence]] = [:]
        for (i, _, ev) in pairEdges {
            edgesByRoot[find(i), default: []].append(ev)
        }

        var groups: [DuplicateGroup] = []
        for (root, memberIndices) in components where memberIndices.count >= 2 {
            let members = memberIndices.map { photos[$0] }
            let ranked = rankKeepers(members, albumCounts: albumCounts)
            guard let keeper = ranked.first else { continue }

            let evs = edgesByRoot[root] ?? []
            let hasExact = evs.contains(where: \.isExactMetadata)
            let hasVisualDup = evs.contains(where: \.isVisualDuplicate)
            let minDist = evs.compactMap(\.distance).min()

            let kind: DuplicateKind
            if hasExact {
                kind = .exactMetadata
            } else if hasVisualDup {
                kind = .visualDuplicate
            } else {
                kind = .burst
            }

            let reason: String
            if let exactReason = evs.first(where: \.isExactMetadata)?.reason {
                reason = exactReason
            } else if let minDist, kind == .visualDuplicate {
                let pct = Int((max(0, min(1, 1.0 - (minDist * minDist) / 2.0)) * 100).rounded())
                reason = "\(pct)% visual similarity across \(ranked.count) photos"
            } else if let burstReason = evs.first(where: \.isBurst)?.reason {
                reason = "\(ranked.count)-shot \(burstReason.lowercased())"
            } else {
                reason = "\(ranked.count) similar photos"
            }

            let stableID = ranked.map(\.id).sorted().joined(separator: "|")
            groups.append(DuplicateGroup(
                id: stableID,
                kind: kind,
                photos: ranked,
                recommendedKeeperID: keeper.id,
                minVisualDistance: minDist,
                reason: reason
            ))
        }

        // Sort groups: exact duplicates first, then visual matches, then bursts; larger groups first.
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

        return groups
    }

    /// Scores candidates in a duplicate group so the highest-quality, most-curated copy comes first.
    public static func rankKeepers(_ photos: [Photo], albumCounts: [String: Int] = [:]) -> [Photo] {
        photos.sorted { lhs, rhs in
            let lScore = keeperScore(for: lhs, albumCount: albumCounts[lhs.id] ?? 0)
            let rScore = keeperScore(for: rhs, albumCount: albumCounts[rhs.id] ?? 0)
            if lScore != rScore { return lScore > rScore }
            let lUp = lhs.dateUploaded ?? .distantFuture
            let rUp = rhs.dateUploaded ?? .distantFuture
            if lUp != rUp { return lUp < rUp }
            return lhs.id < rhs.id
        }
    }

    public static func keeperScore(for photo: Photo, albumCount: Int) -> Double {
        let megapixels = Double((photo.originalWidth ?? 0) * (photo.originalHeight ?? 0)) / 1_000_000.0
        var score = megapixels * 20.0
        score += Double(albumCount) * 45.0
        score += Double(photo.faves) * 12.0
        score += Double(photo.comments) * 8.0
        score += min(50.0, Double(photo.views) * 0.25)
        score += Double(photo.tags.count) * 3.0
        if !photo.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { score += 12.0 }
        if !photo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { score += 4.0 }
        if photo.hasLocation { score += 8.0 }
        return score
    }

    /// Normalizes a photo title or filename stem for duplicate comparison, ignoring common
    /// extensions and copy suffixes like `" (1)"` or `"_copy"`.
    public static func normalizeTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty, s != "untitled" else { return "" }

        let knownExtensions = [".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".tif", ".tiff", ".webp", ".mov", ".mp4", ".m4v"]
        for ext in knownExtensions where s.hasSuffix(ext) {
            s = String(s.dropLast(ext.count))
            break
        }

        // Strip trailing copy indicators like " (1)", " - copy", "_copy"
        if let regex = try? NSRegularExpression(pattern: #"(\s*\(\d+\)|\s*[-_ ]copy(\s*\d+)?)$"#, options: .caseInsensitive) {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        }

        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count >= 3 ? s : ""
    }

    private static func hasMatchingDimensions(_ a: Photo, _ b: Photo) -> Bool {
        guard let w1 = a.originalWidth, let h1 = a.originalHeight,
              let w2 = b.originalWidth, let h2 = b.originalHeight,
              w1 > 0, h1 > 0, w2 > 0, h2 > 0
        else { return false }
        return w1 == w2 && h1 == h2
    }

    private static func embeddingDistance(_ id1: String, _ id2: String, in embeddings: [String: [Float]]) -> Float? {
        guard let v1 = embeddings[id1], let v2 = embeddings[id2], v1.count == v2.count else { return nil }
        return VisualFeatureExtractor.distance(v1, v2)
    }

    private static func kindPriority(_ kind: DuplicateKind) -> Int {
        switch kind {
        case .exactMetadata: return 0
        case .visualDuplicate: return 1
        case .burst: return 2
        }
    }
}

/// Extracts EXIF capture timestamp and pixel dimensions from local upload files (header-only,
/// without decoding full bitmaps) and matches them against existing library photos.
public enum UploadDuplicateChecker {
    /// Reads lightweight EXIF date taken + pixel dimensions from a local media URL.
    public static func fingerprint(for url: URL) -> LocalUploadFingerprint {
        let stem = url.deletingPathExtension().lastPathComponent
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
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
                guard let localDate = fingerprint.dateTaken, let remoteDate = photo.dateTaken else {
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

            if sameTime && (sameTitle || sameDims) {
                let reason = sameTitle && sameDims
                    ? "Matches capture time, title & resolution"
                    : (sameTitle ? "Matches capture time & title" : "Matches capture time & resolution")
                hits.append(UploadDuplicateMatch(photo: photo, reason: reason, isHighConfidence: true))
            } else if sameTime {
                hits.append(UploadDuplicateMatch(
                    photo: photo,
                    reason: "Same capture timestamp",
                    isHighConfidence: true
                ))
            } else if sameTitle && sameDims {
                hits.append(UploadDuplicateMatch(
                    photo: photo,
                    reason: "Same title & resolution",
                    isHighConfidence: true
                ))
            } else if sameTitle {
                hits.append(UploadDuplicateMatch(
                    photo: photo,
                    reason: "Same title already in library",
                    isHighConfidence: false
                ))
            }
        }

        hits.sort { lhs, rhs in
            if lhs.isHighConfidence != rhs.isHighConfidence { return lhs.isHighConfidence }
            return lhs.photo.views > rhs.photo.views
        }
        return hits
    }
}
