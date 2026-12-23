import Foundation

public enum GPXError: LocalizedError, Equatable {
    case invalidXML
    case noTimestampedPoints

    public var errorDescription: String? {
        switch self {
        case .invalidXML:
            return "Couldn't parse the GPX file — check that it is valid GPX XML."
        case .noTimestampedPoints:
            return "This GPX file contains no track points with timestamps."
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
    public static func parse(url: URL) throws -> GPXTrack {
        let data = try Data(contentsOf: url)
        return try parse(data: data)
    }

    public static func parse(data: Data) throws -> GPXTrack {
        let delegate = GPXXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw GPXError.invalidXML
        }
        guard !delegate.points.isEmpty else {
            throw GPXError.noTimestampedPoints
        }
        return GPXTrack(name: delegate.trackName, points: delegate.points)
    }

    /// Parses RFC 3339 / ISO 8601 UTC and offset timestamps (with or without fractional seconds).
    static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }
}

private final class GPXXMLDelegate: NSObject, XMLParserDelegate {
    var trackName: String?
    var points: [GPXTrackPoint] = []

    private var inPoint = false
    private var inTrackOrMetadata = false
    private var currentLat: Double?
    private var currentLon: Double?
    private var currentEle: Double?
    private var currentTime: Date?
    private var currentElement = ""
    private var textBuffer = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let local = elementName.lowercased()
        currentElement = local
        textBuffer = ""

        if local == "trk" || local == "metadata" {
            inTrackOrMetadata = true
        } else if local == "trkpt" || local == "rtept" || local == "wpt" {
            inPoint = true
            currentLat = attributeDict["lat"].flatMap(Double.init)
            currentLon = attributeDict["lon"].flatMap(Double.init)
            currentEle = nil
            currentTime = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.lowercased()
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if inPoint {
            if local == "ele", let ele = Double(trimmed) {
                currentEle = ele
            } else if local == "time", let date = GPXParser.parseISO8601(trimmed) {
                currentTime = date
            } else if local == "trkpt" || local == "rtept" || local == "wpt" {
                if let lat = currentLat, let lon = currentLon, let time = currentTime,
                   (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) {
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
            if local == "name", trackName == nil, !trimmed.isEmpty {
                trackName = trimmed
            } else if local == "trk" || local == "metadata" {
                inTrackOrMetadata = false
            }
        }

        currentElement = ""
        textBuffer = ""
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
                skippedNoDate: photos.filter { $0.dateTaken == nil }.count,
                unmatchedOutOfRange: photos.filter { $0.dateTaken != nil }.count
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
            guard let wallClock = photo.dateTaken else {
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

    /// Scans integer UTC offsets (-12h...+14h) and returns the offset (in seconds) that matches the
    /// most photos against `track`, breaking ties in favor of `preferredOffsetSeconds`, then UTC.
    public static func suggestCameraUTCOffset(
        for photos: [Photo],
        track: GPXTrack,
        preferredOffsetSeconds: TimeInterval = TimeInterval(TimeZone.current.secondsFromGMT()),
        maxGapSeconds: TimeInterval = 1800
    ) -> TimeInterval? {
        guard !track.points.isEmpty else { return nil }
        let dated = photos.filter { $0.dateTaken != nil }
        guard !dated.isEmpty else { return nil }

        var candidates = (-12...14).map { TimeInterval($0 * 3600) }
        if !candidates.contains(preferredOffsetSeconds) {
            candidates.append(preferredOffsetSeconds)
        }

        var bestOffset: TimeInterval?
        var bestCount = 0
        var bestTotalDelta = Double.greatestFiniteMagnitude

        for offset in candidates {
            let matches = match(
                photos: dated,
                track: track,
                cameraUTCOffsetSeconds: offset,
                maxGapSeconds: maxGapSeconds,
                overwriteExisting: true
            ).matches
            let count = matches.count
            guard count > 0 else { continue }
            let totalDelta = matches.reduce(0.0) { $0 + $1.timeDeltaSeconds }

            if count > bestCount {
                bestCount = count
                bestTotalDelta = totalDelta
                bestOffset = offset
            } else if count == bestCount {
                if totalDelta + 1.0 < bestTotalDelta {
                    bestTotalDelta = totalDelta
                    bestOffset = offset
                } else if abs(totalDelta - bestTotalDelta) <= 1.0, let currentBest = bestOffset {
                    let currentDist = abs(currentBest - preferredOffsetSeconds)
                    let candDist = abs(offset - preferredOffsetSeconds)
                    if candDist < currentDist {
                        bestOffset = offset
                    }
                }
            }
        }

        return bestOffset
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
