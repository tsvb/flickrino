import Foundation

/// The search and filter criteria the UI can express.
///
/// Only `flickr.photos.search` accepts the whole set. `getNotInSet` and
/// `photosets.getPhotos` take a subset, so each filter knows which methods can
/// honor it — see `unsupported(by:)`.
public struct PhotoFilter: Equatable, Hashable, Codable, Sendable {
    public enum Sort: String, CaseIterable, Codable, Sendable {
        case dateTakenDesc = "date-taken-desc"
        case dateTakenAsc = "date-taken-asc"
        case datePostedDesc = "date-posted-desc"
        case datePostedAsc = "date-posted-asc"
        case interestingnessDesc = "interestingness-desc"
        case relevance = "relevance"

        public var label: String {
            switch self {
            case .dateTakenDesc: return "Capture date, newest first"
            case .dateTakenAsc: return "Capture date, oldest first"
            case .datePostedDesc: return "Upload date, newest first"
            case .datePostedAsc: return "Upload date, oldest first"
            case .interestingnessDesc: return "Most interesting"
            case .relevance: return "Relevance"
            }
        }

        public var shortLabel: String {
            switch self {
            case .dateTakenDesc: return "Captured ↓"
            case .dateTakenAsc: return "Captured ↑"
            case .datePostedDesc: return "Uploaded ↓"
            case .datePostedAsc: return "Uploaded ↑"
            case .interestingnessDesc: return "Interesting"
            case .relevance: return "Relevance"
            }
        }
    }

    public enum TagMode: String, CaseIterable, Codable, Sendable {
        case any, all
        public var label: String { self == .any ? "Any of these tags" : "All of these tags" }
    }

    public enum Media: String, CaseIterable, Codable, Sendable {
        case all, photos, videos
        public var label: String {
            switch self {
            case .all: return "Photos and videos"
            case .photos: return "Photos only"
            case .videos: return "Videos only"
            }
        }
    }

    public enum Geo: String, CaseIterable, Codable, Sendable {
        case any, tagged, untagged
        public var label: String {
            switch self {
            case .any: return "Anywhere"
            case .tagged: return "Geotagged only"
            case .untagged: return "Not geotagged"
            }
        }
        /// Flickr's `has_geo` is 1 or 0; absent means no constraint.
        var parameter: String? {
            switch self {
            case .any: return nil
            case .tagged: return "1"
            case .untagged: return "0"
            }
        }
    }

    /// Flickr's `privacy_filter` selects exactly one visibility level.
    public enum Privacy: String, CaseIterable, Codable, Sendable {
        case any, publicOnly, friends, family, friendsAndFamily, privateOnly

        public var label: String {
            switch self {
            case .any: return "Any visibility"
            case .publicOnly: return "Public"
            case .friends: return "Visible to friends"
            case .family: return "Visible to family"
            case .friendsAndFamily: return "Friends and family"
            case .privateOnly: return "Private"
            }
        }

        var parameter: String? {
            switch self {
            case .any: return nil
            case .publicOnly: return "1"
            case .friends: return "2"
            case .family: return "3"
            case .friendsAndFamily: return "4"
            case .privateOnly: return "5"
            }
        }
    }

    public enum ContentType: String, CaseIterable, Codable, Sendable {
        case photo = "0"
        case screenshot = "1"
        case other = "2"
        case virtual = "3"

        public var label: String {
            switch self {
            case .photo: return "Photos"
            case .screenshot: return "Screenshots"
            case .other: return "Other"
            case .virtual: return "Virtual"
            }
        }
    }

    private static let allContentTypes: Set<ContentType> = Set(ContentType.allCases)

    private static let gmtCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    fileprivate static let localGregorianCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    private static let gmtMySQLFormatStyle = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
        locale: posixLocale,
        timeZone: .gmt,
        calendar: gmtCalendar
    )

    private static let localMySQLFormatStyle = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
        locale: posixLocale,
        timeZone: .autoupdatingCurrent,
        calendar: localGregorianCalendar
    )

    public var sort: Sort?
    public var text: String = ""
    public var tags: [String] = []
    public var tagMode: TagMode = .any
    public var takenFrom: Date?
    public var takenTo: Date?
    public var uploadedFrom: Date?
    public var uploadedTo: Date?
    public var media: Media = .all
    public var geo: Geo = .any
    public var privacy: Privacy = .any
    public var contentTypes: Set<ContentType> = Self.allContentTypes

    public init() {}

    // MARK: - State

    public var isActive: Bool { activeCount > 0 }

    /// Count of active query constraints (including sort).
    public var activeCount: Int {
        var count = 0
        if sort != nil { count += 1 }
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { count += 1 }
        if !tags.isEmpty { count += 1 }
        if takenFrom != nil || takenTo != nil { count += 1 }
        if uploadedFrom != nil || uploadedTo != nil { count += 1 }
        if media != .all { count += 1 }
        if geo != .any { count += 1 }
        if privacy != .any { count += 1 }
        if contentTypes != Self.allContentTypes { count += 1 }
        return count
    }

    public mutating func reset() { self = PhotoFilter() }

    /// Combines this base filter (e.g. a saved Smart View) with an additional refinement `overlay`.
    public func merged(with overlay: PhotoFilter) -> PhotoFilter {
        var result = self

        if let overlaySort = overlay.sort {
            result.sort = overlaySort
        }

        let baseText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraText = overlay.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !baseText.isEmpty && !extraText.isEmpty {
            result.text = "\(baseText) \(extraText)"
        } else if !extraText.isEmpty {
            result.text = extraText
        } else {
            result.text = baseText
        }

        if !overlay.tags.isEmpty {
            var seen = Set(result.tags.map { $0.lowercased() })
            for tag in overlay.tags {
                if seen.insert(tag.lowercased()).inserted {
                    result.tags.append(tag)
                }
            }
            if tags.isEmpty {
                result.tagMode = overlay.tagMode
            } else if overlay.tagMode == .all {
                result.tagMode = .all
            }
        }

        if let overlayFrom = overlay.takenFrom {
            result.takenFrom = result.takenFrom.map { max($0, overlayFrom) } ?? overlayFrom
        }
        if let overlayTo = overlay.takenTo {
            result.takenTo = result.takenTo.map { min($0, overlayTo) } ?? overlayTo
        }
        if let overlayUpFrom = overlay.uploadedFrom {
            result.uploadedFrom = result.uploadedFrom.map { max($0, overlayUpFrom) } ?? overlayUpFrom
        }
        if let overlayUpTo = overlay.uploadedTo {
            result.uploadedTo = result.uploadedTo.map { min($0, overlayUpTo) } ?? overlayUpTo
        }

        if overlay.media != .all { result.media = overlay.media }
        if overlay.geo != .any { result.geo = overlay.geo }
        if overlay.privacy != .any { result.privacy = overlay.privacy }

        if overlay.contentTypes != Self.allContentTypes {
            let intersection = result.contentTypes.intersection(overlay.contentTypes)
            result.contentTypes = intersection.isEmpty ? overlay.contentTypes : intersection
        }

        return result
    }

    // MARK: - Parameters

    /// Everything `flickr.photos.search` understands.
    public func searchParameters() -> [String: String] {
        var params = dateParameters()
        if let sort { params["sort"] = sort.rawValue }

        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty { params["text"] = trimmedText }

        if !tags.isEmpty {
            params["tags"] = tags.joined(separator: ",")
            params["tag_mode"] = tagMode.rawValue
        }
        if media != .all { params["media"] = media.rawValue }
        if let hasGeo = geo.parameter { params["has_geo"] = hasGeo }
        if let level = privacy.parameter { params["privacy_filter"] = level }
        if contentTypes != Self.allContentTypes {
            params["content_types"] = contentTypes
                .map(\.rawValue)
                .sorted()
                .joined(separator: ",")
        }
        return params
    }

    /// The subset `getNotInSet` accepts: dates, media, and privacy.
    public func notInSetParameters() -> [String: String] {
        var params = dateParameters()
        if media != .all { params["media"] = media.rawValue }
        if let level = privacy.parameter { params["privacy_filter"] = level }
        return params
    }

    /// The subset `photosets.getPhotos` accepts: media and privacy only.
    public func photosetParameters() -> [String: String] {
        var params: [String: String] = [:]
        if media != .all { params["media"] = media.rawValue }
        if let level = privacy.parameter { params["privacy_filter"] = level }
        return params
    }

    /// Taken dates go as MySQL datetimes; upload dates go as Unix timestamps.
    private func dateParameters() -> [String: String] {
        var params: [String: String] = [:]
        if let takenFrom { params["min_taken_date"] = Self.formatMySQLDate(takenFrom) }
        if let takenTo { params["max_taken_date"] = Self.formatMySQLDate(takenTo.endOfDay) }
        if let uploadedFrom { params["min_upload_date"] = String(Int(uploadedFrom.timeIntervalSince1970)) }
        if let uploadedTo { params["max_upload_date"] = String(Int(uploadedTo.endOfDay.timeIntervalSince1970)) }
        return params
    }

    /// Thread-safe MySQL datetime formatter (`yyyy-MM-dd HH:mm:ss`) in the given timezone.
    static func formatMySQLDate(_ date: Date, timeZone: TimeZone = .current) -> String {
        if timeZone == .gmt {
            return gmtMySQLFormatStyle.format(date)
        }
        if timeZone == .current {
            return localMySQLFormatStyle.format(date)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            c.year ?? 0, c.month ?? 0, c.day ?? 0,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// Thread-safe parser for `yyyy-MM-dd HH:mm:ss` in the given timezone (used by tests).
    static func parseMySQLDate(_ string: String, timeZone: TimeZone = .current) -> Date? {
        guard let gmtDate = Photo.parseDateTaken(string) else { return nil }
        if timeZone == .gmt {
            return gmtDate
        }
        var comps = gmtCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: gmtDate)
        comps.timeZone = timeZone
        if timeZone == .current {
            return localGregorianCalendar.date(from: comps)
        }
        var customCalendar = Calendar(identifier: .gregorian)
        customCalendar.timeZone = timeZone
        return customCalendar.date(from: comps)
    }

    // MARK: - Capability reporting

    public enum Method: Sendable {
        case search
        case notInSet
        case photoset
    }

    /// Names the filters the given method silently ignores, so the UI can say so
    /// instead of quietly returning the wrong thing.
    public func unsupported(by method: Method) -> [String] {
        guard method != .search else { return [] }

        var ignored: [String] = []
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { ignored.append("text search") }
        if !tags.isEmpty { ignored.append("tags") }
        if geo != .any { ignored.append("location") }
        if contentTypes != Self.allContentTypes { ignored.append("content type") }

        if method == .photoset {
            if takenFrom != nil || takenTo != nil { ignored.append("capture date range") }
            if uploadedFrom != nil || uploadedTo != nil { ignored.append("upload date range") }
        }
        return ignored
    }

    /// Flickr can only sort in `photos.search`; elsewhere we sort what we hold.
    public func sortIsServerSide(for method: Method) -> Bool {
        sort == nil || method == .search
    }
}

extension Date {
    /// Date pickers give midnight; an inclusive "to" bound needs the whole day.
    var endOfDay: Date {
        PhotoFilter.localGregorianCalendar.date(bySettingHour: 23, minute: 59, second: 59, of: self) ?? self
    }
}

public extension Array where Element == Photo {
    /// Client-side equivalent of Flickr's sort, for the views that lack one.
    func sorted(by sort: PhotoFilter.Sort?) -> [Photo] {
        guard let sort else { return self }
        switch sort {
        case .dateTakenDesc:
            return sorted { ($0.dateTaken ?? .distantPast) > ($1.dateTaken ?? .distantPast) }
        case .dateTakenAsc:
            return sorted { ($0.dateTaken ?? .distantFuture) < ($1.dateTaken ?? .distantFuture) }
        case .datePostedDesc:
            return sorted { ($0.dateUploaded ?? .distantPast) > ($1.dateUploaded ?? .distantPast) }
        case .datePostedAsc:
            return sorted { ($0.dateUploaded ?? .distantFuture) < ($1.dateUploaded ?? .distantFuture) }
        case .interestingnessDesc:
            // No interestingness score is exposed, so views stand in for it.
            return sorted { $0.views > $1.views }
        case .relevance:
            return self
        }
    }
}
