import Foundation

public enum GPXError: LocalizedError, Equatable {
    case invalidXML
    case noTimestampedPoints
    case unsupportedFile
    case fileTooLarge(maxBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidXML:
            return "Couldn't parse the GPX file — check that it is valid GPX XML."
        case .noTimestampedPoints:
            return "This GPX file contains no track points with timestamps."
        case .unsupportedFile:
            return "Only regular local GPX files (not symbolic links) can be imported."
        case let .fileTooLarge(maxBytes):
            let mb = max(1, maxBytes / (1024 * 1024))
            return "This GPX file exceeds the \(mb) MB safety limit."
        }
    }
}

/// A single GPS fix parsed from a GPX track (`<trkpt>`, `<rtept>`, or `<wpt>`).
public struct GPXTrackPoint: Equatable, Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var elevation: Double?
    /// Absolute UTC instant from the GPX `<time>` element.
    public var timestamp: Date

    public init(latitude: Double, longitude: Double, elevation: Double? = nil, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.elevation = elevation
        self.timestamp = timestamp
    }

    public var coordinate: GeoCoordinate {
        GeoCoordinate(latitude: latitude, longitude: longitude)
    }
}

/// Parsed, chronologically ordered GPX track.
public struct GPXTrack: Equatable, Sendable {
    public var name: String?
    public var points: [GPXTrackPoint]

    public init(name: String? = nil, points: [GPXTrackPoint]) {
        self.name = name
        self.points = points.sorted { $0.timestamp < $1.timestamp }
    }

    public var startDate: Date? { points.first?.timestamp }
    public var endDate: Date? { points.last?.timestamp }
}

/// One photo matched against a GPX track.
public struct GPXPhotoMatch: Identifiable, Equatable, Sendable {
    public var id: String { photo.id }
    public var photo: Photo
    public var coordinate: GeoCoordinate
    /// Seconds between the photo's adjusted UTC timestamp and the nearest GPS fix (0 if exact).
    public var timeDeltaSeconds: TimeInterval
    /// True when interpolated between two bracketing track points; false when snapped to an endpoint/exact point.
    public var interpolated: Bool

    public init(
        photo: Photo,
        coordinate: GeoCoordinate,
        timeDeltaSeconds: TimeInterval,
        interpolated: Bool
    ) {
        self.photo = photo
        self.coordinate = coordinate
        self.timeDeltaSeconds = timeDeltaSeconds
        self.interpolated = interpolated
    }
}

public struct GPXMatchSummary: Equatable, Sendable {
    public var matches: [GPXPhotoMatch]
    public var skippedAlreadyGeotagged: Int
    public var skippedNoDate: Int
    public var unmatchedOutOfRange: Int

    public init(
        matches: [GPXPhotoMatch],
        skippedAlreadyGeotagged: Int,
        skippedNoDate: Int,
        unmatchedOutOfRange: Int
    ) {
        self.matches = matches
        self.skippedAlreadyGeotagged = skippedAlreadyGeotagged
        self.skippedNoDate = skippedNoDate
        self.unmatchedOutOfRange = unmatchedOutOfRange
    }
}

/// Pure Foundation XML parser for GPX 1.0 / 1.1 track files.
public enum GPXParser {
    public static let maxFileBytes = 50 * 1024 * 1024
    public static let maxTrackPoints = 500_000

    public static func parse(url: URL) throws -> GPXTrack {
        guard SecureFileIO.isRegularNonSymlinkFile(url) else {
            throw GPXError.unsupportedFile
        }
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize,
           size > maxFileBytes {
            throw GPXError.fileTooLarge(maxBytes: maxFileBytes)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        guard data.count <= maxFileBytes else {
            throw GPXError.fileTooLarge(maxBytes: maxFileBytes)
        }
        return try parse(data: data)
    }

    public static func parse(data: Data) throws -> GPXTrack {
        guard data.count <= maxFileBytes else {
            throw GPXError.fileTooLarge(maxBytes: maxFileBytes)
        }
        // Reject DTD entity declarations up front as defense-in-depth alongside XMLParserDelegate
        // callbacks (Foundation's libxml2 wrapper can suppress foundExternalEntityDeclaration when
        // externalEntityResolvingPolicy is .never).
        if containsEntityDeclaration(data) {
            throw GPXError.invalidXML
        }
        let delegate = GPXXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.abortedForSecurity else {
            throw GPXError.invalidXML
        }
        guard !delegate.points.isEmpty else {
            throw GPXError.noTimestampedPoints
        }
        return GPXTrack(name: delegate.trackName, points: delegate.points)
    }

    private static func containsEntityDeclaration(_ data: Data) -> Bool {
        // Case-insensitive ASCII scan for "<!ENTITY" (8 bytes) without decoding the full buffer to String.
        let pattern: [UInt8] = [0x3C, 0x21, 0x45, 0x4E, 0x54, 0x49, 0x54, 0x59] // "<!ENTITY"
        let count = data.count
        guard count >= pattern.count else { return false }
        return data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let limit = count - pattern.count
            var i = 0
            while i <= limit {
                if bytes[i] == 0x3C && bytes[i + 1] == 0x21 { // "<!"
                    var matched = true
                    for j in 2..<pattern.count {
                        let b = bytes[i + j]
                        let upper = (b >= 0x61 && b <= 0x7A) ? (b - 32) : b
                        if upper != pattern[j] {
                            matched = false
                            break
                        }
                    }
                    if matched { return true }
                }
                i += 1
            }
            return false
        }
    }

    /// Zero-allocation RFC 3339 / ISO 8601 parser supporting `YYYY-MM-DDTHH:MM:SS(.frac)?(Z|[+-]HH:MM)`.
    static func parseISO8601(_ raw: String) -> Date? {
        let utf8 = raw.utf8
        if let parsed = utf8.withContiguousStorageIfAvailable({ parseISO8601Buffer($0) }) {
            return parsed
        }
        let copy = Array(utf8)
        return copy.withUnsafeBufferPointer { parseISO8601Buffer($0) }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    private static func parseISO8601Buffer(_ buf: UnsafeBufferPointer<UInt8>) -> Date? {
        var start = 0
        var end = buf.count
        while start < end && isASCIIWhitespace(buf[start]) { start += 1 }
        while end > start && isASCIIWhitespace(buf[end - 1]) { end -= 1 }

        // Minimum valid timestamp: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes)
        guard end - start >= 20 else { return nil }

        func digits(_ offset: Int, _ length: Int) -> Int? {
            let pos = start + offset
            guard pos + length <= end else { return nil }
            var value = 0
            for idx in pos..<(pos + length) {
                let c = buf[idx]
                guard c >= 48 && c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }

        let tSep = buf[start + 10]
        guard buf[start + 4] == 45, // '-'
              buf[start + 7] == 45, // '-'
              (tSep == 84 || tSep == 116), // 'T' or 't'
              buf[start + 13] == 58, // ':'
              buf[start + 16] == 58, // ':'
              let year = digits(0, 4),
              let month = digits(5, 2),
              let day = digits(8, 2),
              let hour = digits(11, 2),
              let minute = digits(14, 2),
              let second = digits(17, 2)
        else { return nil }

        var idx = start + 19
        var fractionalSeconds = 0.0

        // Optional fractional seconds `.frac`
        if idx < end && buf[idx] == 46 { // '.'
            idx += 1
            var fracDigits = 0
            var nanos: Int64 = 0
            var scale = 1.0
            while idx < end {
                let c = buf[idx]
                guard c >= 48 && c <= 57 else { break }
                if fracDigits < 9 {
                    nanos = nanos * 10 + Int64(c - 48)
                    scale *= 10.0
                }
                fracDigits += 1
                idx += 1
            }
            guard fracDigits > 0 else { return nil }
            fractionalSeconds = Double(nanos) / scale
        }

        // Required timezone designator: `Z`/`z` or `[+-]HH:MM` (also tolerates `[+-]HHMM`)
        guard idx < end else { return nil }
        let tzIndicator = buf[idx]
        let utcOffsetSeconds: Int
        if tzIndicator == 90 || tzIndicator == 122 { // 'Z' or 'z'
            idx += 1
            guard idx == end else { return nil }
            utcOffsetSeconds = 0
        } else if tzIndicator == 43 || tzIndicator == 45 { // '+' or '-'
            let sign = tzIndicator == 43 ? 1 : -1
            idx += 1
            guard idx + 2 <= end else { return nil }
            let h1 = buf[idx]
            let h2 = buf[idx + 1]
            guard h1 >= 48 && h1 <= 57, h2 >= 48 && h2 <= 57 else { return nil }
            let tzHour = Int(h1 - 48) * 10 + Int(h2 - 48)
            idx += 2
            if idx < end && buf[idx] == 58 { // ':'
                idx += 1
            }
            guard idx + 2 == end else { return nil }
            let m1 = buf[idx]
            let m2 = buf[idx + 1]
            guard m1 >= 48 && m1 <= 57, m2 >= 48 && m2 <= 57 else { return nil }
            let tzMin = Int(m1 - 48) * 10 + Int(m2 - 48)
            guard (0...23).contains(tzHour), (0...59).contains(tzMin) else { return nil }
            utcOffsetSeconds = sign * (tzHour * 3_600 + tzMin * 60)
        } else {
            return nil
        }

        return Photo.makeGMTDate(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            fractionalSeconds: fractionalSeconds,
            utcOffsetSeconds: utcOffsetSeconds
        )
    }
}

private final class GPXXMLDelegate: NSObject, XMLParserDelegate {
    private static let maxScalarBytes = 256
    private static let maxNameBytes = 4_096

    var trackName: String?
    var points: [GPXTrackPoint] = []
    var abortedForSecurity = false

    private var inPoint = false
    private var inTrackOrMetadata = false
    private var currentLat: Double?
    private var currentLon: Double?
    private var currentEle: Double?
    private var currentTime: Date?
    private var currentElement = ""
    private var textBuffer = ""
    private var textLimit = 0
    private var textOverflowed = false

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        abortedForSecurity = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        abortedForSecurity = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) {
        abortedForSecurity = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?) {
        abortedForSecurity = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        abortedForSecurity = true
        parser.abortParsing()
        return nil
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let local = elementName.lowercased()
        currentElement = local
        textBuffer.removeAll(keepingCapacity: true)
        textOverflowed = false

        if local == "trk" || local == "metadata" {
            inTrackOrMetadata = true
            textLimit = 0
        } else if local == "trkpt" || local == "rtept" || local == "wpt" {
            inPoint = true
            currentLat = attributeDict["lat"].flatMap(Double.init)
            currentLon = attributeDict["lon"].flatMap(Double.init)
            currentEle = nil
            currentTime = nil
            textLimit = 0
        } else if inPoint && (local == "ele" || local == "time") {
            textLimit = Self.maxScalarBytes
        } else if inTrackOrMetadata && !inPoint && local == "name" && trackName == nil {
            textLimit = Self.maxNameBytes
        } else {
            textLimit = 0
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard textLimit > 0, !textOverflowed else { return }
        let remaining = textLimit - textBuffer.utf8.count
        guard remaining > 0 else {
            if textLimit == Self.maxScalarBytes {
                textOverflowed = true
            }
            return
        }
        if string.utf8.count <= remaining {
            textBuffer.append(string)
        } else if textLimit == Self.maxScalarBytes {
            textOverflowed = true
        } else {
            // Bounded append for track name without reading unbounded bytes
            var collected = ""
            collected.reserveCapacity(remaining)
            var used = 0
            for ch in string {
                let len = ch.utf8.count
                if used + len > remaining { break }
                collected.append(ch)
                used += len
            }
            textBuffer.append(collected)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.lowercased()

        if inPoint {
            if local == "ele" {
                if !textOverflowed {
                    let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let ele = Double(trimmed), ele.isFinite {
                        currentEle = ele
                    }
                }
            } else if local == "time" {
                if !textOverflowed, let date = GPXParser.parseISO8601(textBuffer) {
                    currentTime = date
                }
            } else if local == "trkpt" || local == "rtept" || local == "wpt" {
                if points.count < GPXParser.maxTrackPoints,
                   let lat = currentLat, let lon = currentLon, let time = currentTime,
                   NumericGuards.isValidCoordinate(latitude: lat, longitude: lon) {
                    points.append(GPXTrackPoint(
                        latitude: lat,
                        longitude: lon,
                        elevation: currentEle,
                        timestamp: time
                    ))
                }
                inPoint = false
                currentLat = nil
                currentLon = nil
                currentEle = nil
                currentTime = nil
            }
        } else if inTrackOrMetadata {
            if local == "name", trackName == nil {
                let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    trackName = trimmed
                }
            } else if local == "trk" || local == "metadata" {
                inTrackOrMetadata = false
            }
        }

        currentElement = ""
        textLimit = 0
        textOverflowed = false
        textBuffer.removeAll(keepingCapacity: true)
    }
}

/// Matches photos' capture timestamps against a GPX track using binary search and linear interpolation.
public enum GPXMatcher {
    /// Matches `photos` to `track`.
    ///
    /// Because Flickr's `dateTaken` is stored as zone-less camera wall-clock time in GMT,
    /// `cameraUTCOffsetSeconds` specifies the timezone the camera clock was set to (e.g. `-14400`
    /// for UTC-4 EDT, `+32400` for UTC+9 JST). The true UTC capture instant is computed as
    /// `dateTaken - cameraUTCOffsetSeconds`.
    public static func match(
        photos: [Photo],
        track: GPXTrack,
        cameraUTCOffsetSeconds: TimeInterval = 0,
        maxGapSeconds: TimeInterval = 1800,
        overwriteExisting: Bool = false
    ) -> GPXMatchSummary {
        let pts = track.points
        guard !pts.isEmpty else {
            return GPXMatchSummary(
                matches: [],
                skippedAlreadyGeotagged: 0,
                skippedNoDate: photos.filter { $0.momentTaken == nil }.count,
                unmatchedOutOfRange: photos.filter { $0.momentTaken != nil }.count
            )
        }

        var matches: [GPXPhotoMatch] = []
        var skippedGeo = 0
        var skippedNoDate = 0
        var unmatched = 0

        for photo in photos {
            if !overwriteExisting && photo.hasLocation {
                skippedGeo += 1
                continue
            }
            guard let wallClock = photo.momentTaken else {
                skippedNoDate += 1
                continue
            }
            let utcTime = wallClock.addingTimeInterval(-cameraUTCOffsetSeconds)

            if let resolved = interpolate(utcTime: utcTime, in: pts, maxGapSeconds: maxGapSeconds) {
                matches.append(GPXPhotoMatch(
                    photo: photo,
                    coordinate: resolved.coordinate,
                    timeDeltaSeconds: resolved.timeDelta,
                    interpolated: resolved.interpolated
                ))
            } else {
                unmatched += 1
            }
        }

        return GPXMatchSummary(
            matches: matches,
            skippedAlreadyGeotagged: skippedGeo,
            skippedNoDate: skippedNoDate,
            unmatchedOutOfRange: unmatched
        )
    }

    public struct CameraOffsetSuggestion: Equatable, Sendable {
        public let offsetSeconds: TimeInterval
        /// Another offset is about as likely, so someone has to check this one.
        public let isAmbiguous: Bool
    }

    /// The UTC offsets in use that aren't whole hours, such as India's and Nepal's.
    private static let partHourOffsets: [TimeInterval] =
        [-9.5, -3.5, -2.5, 3.5, 4.5, 5.5, 5.75, 6.5, 8.75, 9.5, 10.5, 12.75, 13.75].map { $0 * 3600 }

    /// Scans the world's UTC offsets for the one that matches the most photos against `track`.
    /// `preferredOffsetSeconds` wins when it matches as many as the best whole hour. It defaults to this Mac's
    /// offset on the day of the track, which can differ from today's because of daylight saving time.
    public static func suggestCameraUTCOffset(
        for photos: [Photo],
        track: GPXTrack,
        preferredOffsetSeconds: TimeInterval? = nil,
        maxGapSeconds: TimeInterval = 1800
    ) -> CameraOffsetSuggestion? {
        let pts = track.points
        let preferredOffsetSeconds = preferredOffsetSeconds ?? localUTCOffset(on: track)
        guard !pts.isEmpty, maxGapSeconds.isFinite, preferredOffsetSeconds.isFinite else { return nil }

        let trackTimes = pts.map { $0.timestamp.timeIntervalSince1970 }
        let trackStart = trackTimes[0]
        let trackEnd = trackTimes[trackTimes.count - 1]

        var candidates = (-12...14).map { TimeInterval($0 * 3600) } + partHourOffsets
        if !candidates.contains(preferredOffsetSeconds) {
            candidates.append(preferredOffsetSeconds)
        }

        let minOffset = min(-14 * 3600.0, candidates.min() ?? (-12 * 3600.0))
        let maxOffset = max(14 * 3600.0, candidates.max() ?? (14 * 3600.0))
        let windowLower = trackStart + minOffset - maxGapSeconds
        let windowUpper = trackEnd + maxOffset + maxGapSeconds

        var photoTimes: [TimeInterval] = []
        photoTimes.reserveCapacity(min(photos.count, 256))
        for photo in photos {
            if let taken = photo.momentTaken {
                let ts = taken.timeIntervalSince1970
                if ts >= windowLower && ts <= windowUpper {
                    photoTimes.append(ts)
                }
            }
        }
        guard !photoTimes.isEmpty else { return nil }

        var results: [(offset: TimeInterval, count: Int, totalDelta: TimeInterval)] = []
        for offset in candidates {
            var count = 0
            var totalDelta = 0.0

            for wallClock in photoTimes {
                let utc = wallClock - offset
                if let delta = nearestMatchDelta(utcSeconds: utc, in: trackTimes, maxGapSeconds: maxGapSeconds) {
                    count += 1
                    totalDelta += delta
                }
            }
            results.append((offset, count, totalDelta))
        }

        func best(of results: [(offset: TimeInterval, count: Int, totalDelta: TimeInterval)])
            -> (offset: TimeInterval, count: Int, totalDelta: TimeInterval)? {
            guard let bestCount = results.map(\.count).max(), bestCount > 0 else { return nil }
            let best = results.filter { $0.count == bestCount }
            // Distances to the nearest track point are mostly noise, so they only decide without the preferred offset.
            return best.first { $0.offset == preferredOffsetSeconds } ?? best.min { $0.totalDelta < $1.totalDelta }
        }

        // A part-hour offset is so close to its neighbors that a photo or two taken before or after the
        // track can make it win. It has to fit far more photos than any other, and is never certain.
        let isUnusual = { (offset: TimeInterval) in partHourOffsets.contains(offset) && offset != preferredOffsetSeconds }
        let usual = best(of: results.filter { !isUnusual($0.offset) })
        if let unusual = best(of: results.filter { isUnusual($0.offset) }), unusual.count * 4 > (usual?.count ?? 0) * 5 {
            return CameraOffsetSuggestion(offsetSeconds: unusual.offset, isAmbiguous: true)
        }
        guard let usual else { return nil }
        let isAmbiguous = results.contains {
            guard $0.offset != usual.offset else { return false }
            // The preferred offset is likely even when a few photos don't fit it.
            return $0.count >= usual.count || ($0.offset == preferredOffsetSeconds && $0.count * 10 >= usual.count * 9)
        }
        return CameraOffsetSuggestion(offsetSeconds: usual.offset, isAmbiguous: isAmbiguous)
    }

    /// This Mac's UTC offset, in seconds, on the day `track` was recorded.
    public static func localUTCOffset(on track: GPXTrack, timeZone: TimeZone = .current) -> TimeInterval {
        TimeInterval(timeZone.secondsFromGMT(for: track.startDate ?? Date()))
    }

    private static func nearestMatchDelta(
        utcSeconds: TimeInterval,
        in trackTimes: [TimeInterval],
        maxGapSeconds: TimeInterval
    ) -> TimeInterval? {
        var low = 0
        var high = trackTimes.count
        while low < high {
            let mid = (low + high) >> 1
            if trackTimes[mid] < utcSeconds {
                low = mid + 1
            } else {
                high = mid
            }
        }

        if low == 0 {
            let delta = abs(trackTimes[0] - utcSeconds)
            return delta <= maxGapSeconds ? delta : nil
        }

        if low >= trackTimes.count {
            let delta = abs(utcSeconds - trackTimes[trackTimes.count - 1])
            return delta <= maxGapSeconds ? delta : nil
        }

        let before = trackTimes[low - 1]
        let after = trackTimes[low]
        let span = after - before
        let distBefore = abs(utcSeconds - before)
        let distAfter = abs(after - utcSeconds)
        if distAfter == 0 || distBefore == 0 {
            return 0
        }
        let nearestDelta = min(distBefore, distAfter)
        if (span > 0 && span <= maxGapSeconds) || nearestDelta <= maxGapSeconds {
            return nearestDelta
        }
        return nil
    }

    private static func interpolate(
        utcTime: Date,
        in points: [GPXTrackPoint],
        maxGapSeconds: TimeInterval
    ) -> (coordinate: GeoCoordinate, timeDelta: TimeInterval, interpolated: Bool)? {
        // Binary search for first index where points[idx].timestamp >= utcTime
        var low = 0
        var high = points.count
        while low < high {
            let mid = (low + high) / 2
            if points[mid].timestamp < utcTime {
                low = mid + 1
            } else {
                high = mid
            }
        }

        // Before or at first point
        if low == 0 {
            let first = points[0]
            let delta = abs(first.timestamp.timeIntervalSince(utcTime))
            guard delta <= maxGapSeconds else { return nil }
            return (first.coordinate, delta, false)
        }

        // After last point
        if low >= points.count {
            let last = points[points.count - 1]
            let delta = abs(utcTime.timeIntervalSince(last.timestamp))
            guard delta <= maxGapSeconds else { return nil }
            return (last.coordinate, delta, false)
        }

        let before = points[low - 1]
        let after = points[low]
        let span = after.timestamp.timeIntervalSince(before.timestamp)
        let distBefore = abs(utcTime.timeIntervalSince(before.timestamp))
        let distAfter = abs(after.timestamp.timeIntervalSince(utcTime))
        let nearestDelta = min(distBefore, distAfter)

        if distAfter == 0 {
            return (after.coordinate, 0, false)
        }
        if distBefore == 0 {
            return (before.coordinate, 0, false)
        }

        // If the gap between bracketing fixes is within tolerance, linearly interpolate.
        if span > 0 && span <= maxGapSeconds {
            let t = utcTime.timeIntervalSince(before.timestamp) / span
            let lat = before.latitude + (after.latitude - before.latitude) * t
            let lon = interpolateLongitude(from: before.longitude, to: after.longitude, t: t)
            return (GeoCoordinate(latitude: lat, longitude: lon), nearestDelta, true)
        }

        // Otherwise, snap to whichever endpoint is within tolerance.
        if nearestDelta <= maxGapSeconds {
            let chosen = distBefore <= distAfter ? before : after
            return (chosen.coordinate, nearestDelta, false)
        }

        return nil
    }

    /// Handles antimeridian wrap cleanly when interpolating across ±180° longitude.
    private static func interpolateLongitude(from lon1: Double, to lon2: Double, t: Double) -> Double {
        var delta = lon2 - lon1
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        var result = lon1 + delta * t
        if result > 180 { result -= 360 }
        if result < -180 { result += 360 }
        return result
    }
}
