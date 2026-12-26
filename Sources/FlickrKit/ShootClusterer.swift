import Foundation

/// An automatically grouped shoot/trip of unfiled photos based on capture time gaps and GPS proximity.
public struct PhotoShoot: Identifiable, Equatable, Sendable {
    public var id: String
    public var suggestedTitle: String
    /// Photos ordered chronologically (oldest first, natural album order).
    public var photos: [Photo]
    public var startDate: Date
    public var endDate: Date
    public var placeLabel: String?
    public var dateRangeLabel: String

    public init(
        id: String,
        suggestedTitle: String,
        photos: [Photo],
        startDate: Date,
        endDate: Date,
        placeLabel: String? = nil,
        dateRangeLabel: String
    ) {
        self.id = id
        self.suggestedTitle = suggestedTitle
        self.photos = photos
        self.startDate = startDate
        self.endDate = endDate
        self.placeLabel = placeLabel
        self.dateRangeLabel = dateRangeLabel
    }
}

/// Groups unfiled photos into logical shoots/trips by capture time gaps and GPS jumps
/// for one-click "Create Album from Shoot" curation.
public enum ShootClusterer {
    public struct Options: Equatable, Sendable {
        /// Maximum gap between consecutive shots before starting a new shoot.
        public var maxTimeGapHours: Double
        /// Maximum distance (km) between consecutive geotagged shots before splitting shoots.
        public var maxLocationJumpKm: Double
        /// Minimum photo count required to surface a shoot card.
        public var minPhotosPerShoot: Int

        public init(
            maxTimeGapHours: Double = 6.0,
            maxLocationJumpKm: Double = 40.0,
            minPhotosPerShoot: Int = 3
        ) {
            self.maxTimeGapHours = maxTimeGapHours.isFinite ? max(0.5, maxTimeGapHours) : 6.0
            self.maxLocationJumpKm = maxLocationJumpKm.isFinite ? max(1.0, maxLocationJumpKm) : 40.0
            self.minPhotosPerShoot = max(2, minPhotosPerShoot)
        }
    }

    public static func group(
        photos: [Photo],
        placeLabels: [String: String] = [:],
        options: Options = Options()
    ) -> [PhotoShoot] {
        let dated = photos
            // "Sometime in 1998" says nothing about which photos were taken together.
            .filter { $0.dateTaken != nil && $0.dateTakenPrecision == nil }
            .sorted { lhs, rhs in
                let lt = lhs.dateTaken!
                let rt = rhs.dateTaken!
                if lt != rt { return lt < rt }
                return lhs.id < rhs.id
            }

        guard dated.count >= options.minPhotosPerShoot else { return [] }

        let maxGapSeconds = options.maxTimeGapHours * 3600.0
        var clusters: [[Photo]] = []
        var current: [Photo] = [dated[0]]
        var lastGeo: (lat: Double, lon: Double)? = {
            if let lat = dated[0].latitude, let lon = dated[0].longitude,
               NumericGuards.isValidCoordinate(latitude: lat, longitude: lon) {
                return (lat, lon)
            }
            return nil
        }()

        for photo in dated.dropFirst() {
            let prev = current[current.count - 1]
            let dt = photo.dateTaken!.timeIntervalSince(prev.dateTaken!)

            let validGeo: (lat: Double, lon: Double)? = {
                if let lat = photo.latitude, let lon = photo.longitude,
                   NumericGuards.isValidCoordinate(latitude: lat, longitude: lon) {
                    return (lat, lon)
                }
                return nil
            }()

            var shouldSplit = dt > maxGapSeconds
            if !shouldSplit,
               let geo = validGeo,
               let prevGeo = lastGeo {
                let km = haversineKm(lat1: prevGeo.lat, lon1: prevGeo.lon, lat2: geo.lat, lon2: geo.lon)
                if km > options.maxLocationJumpKm {
                    shouldSplit = true
                }
            }

            if shouldSplit {
                clusters.append(current)
                current = [photo]
                lastGeo = validGeo
            } else {
                current.append(photo)
                if let geo = validGeo {
                    lastGeo = geo
                }
            }
        }
        clusters.append(current)

        let shoots: [PhotoShoot] = clusters.compactMap { group in
            guard group.count >= options.minPhotosPerShoot,
                  let start = group.first?.dateTaken,
                  let end = group.last?.dateTaken
            else { return nil }

            let place = dominantPlaceLabel(in: group, placeLabels: placeLabels)
            let rangeText = formatDateRange(start: start, end: end)
            let suggestedTitle: String
            if let place, !place.isEmpty {
                suggestedTitle = "\(place) · \(rangeText)"
            } else {
                suggestedTitle = rangeText
            }
            let id = "\(group[0].id)-\(group[group.count - 1].id)-\(group.count)"

            return PhotoShoot(
                id: id,
                suggestedTitle: suggestedTitle,
                photos: group,
                startDate: start,
                endDate: end,
                placeLabel: place,
                dateRangeLabel: rangeText
            )
        }

        // Most recent shoots first
        return shoots.sorted { $0.startDate > $1.startDate }
    }

    /// Great-circle distance in kilometers between two WGS-84 coordinates.
    public static func haversineKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6371.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0)
            * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(max(0, 1 - a)))
        return r * c
    }

    private static func dominantPlaceLabel(in photos: [Photo], placeLabels: [String: String]) -> String? {
        var counts: [String: Int] = [:]
        for photo in photos {
            if let label = placeLabels[photo.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                counts[label, default: 0] += 1
            }
        }
        return counts.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key
    }

    private static let gmtCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        return cal
    }()

    private static let fullDateStyle: Date.FormatStyle = {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = .gmt
        return style
    }()

    private static let monthDayStyle: Date.FormatStyle = {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.timeZone = .gmt
        return style
    }()

    /// Formats a GMT camera wall-clock date range concisely (`Oct 12, 2024` or `Oct 12 – 15, 2024`).
    public static func formatDateRange(start: Date, end: Date) -> String {
        let s = gmtCalendar.dateComponents([.year, .month, .day], from: start)
        let e = gmtCalendar.dateComponents([.year, .month, .day], from: end)

        if s.year == e.year && s.month == e.month && s.day == e.day {
            return start.formatted(fullDateStyle)
        }
        if s.year == e.year && s.month == e.month, let dayEnd = e.day, let year = s.year {
            return "\(start.formatted(monthDayStyle))–\(dayEnd), \(year)"
        }
        if s.year == e.year, let year = s.year {
            return "\(start.formatted(monthDayStyle)) – \(end.formatted(monthDayStyle)), \(year)"
        }
        return "\(start.formatted(fullDateStyle)) – \(end.formatted(fullDateStyle))"
    }
}
