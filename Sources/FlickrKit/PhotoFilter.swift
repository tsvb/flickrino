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
        case viewsDesc = "views-desc"
        case relevance = "relevance"

        public var label: String {
            switch self {
            case .dateTakenDesc: return "Capture date, newest first"
            case .dateTakenAsc: return "Capture date, oldest first"
            case .datePostedDesc: return "Upload date, newest first"
            case .datePostedAsc: return "Upload date, oldest first"
            case .interestingnessDesc: return "Most interesting"
            case .viewsDesc: return "Most viewed"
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
            case .viewsDesc: return "Views ↓"
            case .relevance: return "Relevance"
            }
        }
    }

    public enum TagMode: String, CaseIterable, Codable, Sendable {
        case any, all
        public var label: String { self == .any ? "Any of these tags" : "All of these tags" }
    }

    /// Tags that have to match on their own, whatever other tag groups ask for.
    public struct TagGroup: Hashable, Codable, Sendable {
        public var tags: [String]
        public var mode: TagMode

        public init(tags: [String], mode: TagMode) {
            self.tags = tags
            self.mode = mode
        }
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

    // Optional, so Smart Views saved before these existed still decode.

    /// Tag groups added by refining a Smart View. A photo has to match these as well as `tags`.
    public var refiningTagGroups: [TagGroup]?
    /// Set when a refinement rules out everything the Smart View allows, such as photos within videos.
    public var matchesNothing: Bool?

    public init() {}

    /// Every tag group a photo has to match.
    var tagGroups: [TagGroup] {
        (tags.isEmpty ? [] : [TagGroup(tags: tags, mode: tagMode)]) + (refiningTagGroups ?? [])
    }

    // MARK: - State

    public var isActive: Bool { activeCount > 0 }

    /// Count of active query constraints (including sort).
    public var activeCount: Int {
        var count = 0
        if sort != nil { count += 1 }
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { count += 1 }
        if !tagGroups.isEmpty { count += 1 }
        if takenFrom != nil || takenTo != nil { count += 1 }
        if uploadedFrom != nil || uploadedTo != nil { count += 1 }
        if media != .all { count += 1 }
        if geo != .any { count += 1 }
        if privacy != .any { count += 1 }
        if contentTypes != Self.allContentTypes { count += 1 }
        if matchesNothing == true { count += 1 }
        return count
    }

    public mutating func reset() { self = PhotoFilter() }

    /// Combines this base filter (e.g. a saved Smart View) with an additional refinement `overlay`.
    /// The result only ever matches photos that both of them match.
    public func merged(with overlay: PhotoFilter) -> PhotoFilter {
        var result = self

        if let overlaySort = overlay.sort {
            result.sort = overlaySort
        }

        let baseText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraText = overlay.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !baseText.isEmpty && !extraText.isEmpty {
            // An unclosed quote would swallow the first refining token.
            let closing = baseText.count { $0 == "\"" }.isMultiple(of: 2) ? "" : "\""
            result.text = "\(baseText)\(closing) \(extraText)"
        } else if !extraText.isEmpty {
            result.text = extraText
        } else {
            result.text = baseText
        }

        if tags.isEmpty {
            result.tags = overlay.tags
            result.tagMode = overlay.tagMode
        } else if !overlay.tags.isEmpty {
            result.refiningTagGroups = (refiningTagGroups ?? []) + [TagGroup(tags: overlay.tags, mode: overlay.tagMode)]
        }
        if let overlayGroups = overlay.refiningTagGroups {
            result.refiningTagGroups = (result.refiningTagGroups ?? []) + overlayGroups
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

        var isImpossible = matchesNothing == true || overlay.matchesNothing == true
        func narrow<Value: Equatable>(_ field: WritableKeyPath<PhotoFilter, Value>, unrestricted: Value) {
            let refined = overlay[keyPath: field]
            guard refined != unrestricted else { return }
            if self[keyPath: field] != unrestricted, self[keyPath: field] != refined { isImpossible = true }
            result[keyPath: field] = refined
        }
        narrow(\.media, unrestricted: .all)
        narrow(\.geo, unrestricted: .any)
        narrow(\.privacy, unrestricted: .any)

        if overlay.contentTypes != Self.allContentTypes {
            result.contentTypes.formIntersection(overlay.contentTypes)
            if result.contentTypes.isEmpty { isImpossible = true }
        }
        if isImpossible { result.matchesNothing = true }

        return result
    }

    // MARK: - Parameters

    /// Everything `flickr.photos.search` understands.
    public func searchParameters() -> [String: String] {
        var params = dateParameters()
        // Flickr can't sort by views; its interestingness is the closest it has.
        if let sort { params["sort"] = (sort == .viewsDesc ? .interestingnessDesc : sort).rawValue }

        // Tokens such as `is:untagged` mean nothing to Flickr, which would look for them as words.
        let query = ParsedSearchQuery.parse(text)
        let plainText = query.plainText
        if !plainText.isEmpty { params["text"] = plainText }
        if query.isContradictory { params.merge(Self.emptyDateRange) { $1 } }

        let groups = tagGroups
        if !groups.isEmpty {
            params["tags"] = groups.flatMap(\.tags).joined(separator: ",")
            // Flickr takes one group. Asking for every tag can miss photos but never shows wrong ones.
            params["tag_mode"] = groups.count == 1 ? groups[0].mode.rawValue : TagMode.all.rawValue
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
        if let takenFrom { params["min_taken_date"] = Self.formatMySQLDate(takenFrom.startOfDay) }
        if let takenTo { params["max_taken_date"] = Self.formatMySQLDate(takenTo.endOfDay) }
        if let uploadedFrom { params["min_upload_date"] = String(Int(uploadedFrom.startOfDay.timeIntervalSince1970)) }
        if let uploadedTo { params["max_upload_date"] = String(Int(uploadedTo.endOfDay.timeIntervalSince1970)) }
        if matchesNothing == true {
            // Flickr has no way to say "nothing", so ask for a range that is empty.
            params.merge(Self.emptyDateRange) { $1 }
        }
        return params
    }

    private static let emptyDateRange = ["min_upload_date": "2", "max_upload_date": "1"]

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
        var ignored: [String] = []
        if ParsedSearchQuery.parse(text).hasTokens, method == .search {
            ignored.append("search terms like \u{201C}is:\u{201D} and \u{201C}camera:\u{201D}")
        }
        guard method != .search else { return ignored }

        if !text.trimmingCharacters(in: .whitespaces).isEmpty { ignored.append("text search") }
        if !tagGroups.isEmpty { ignored.append("tags") }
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
    /// Date pickers keep the time the date was first set, so a "from" bound has to drop it.
    var startOfDay: Date {
        PhotoFilter.localGregorianCalendar.startOfDay(for: self)
    }

    /// An inclusive "to" bound needs the whole day.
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
        case .interestingnessDesc, .viewsDesc:
            // No interestingness score is exposed, so views stand in for it.
            return sorted { $0.views > $1.views }
        case .relevance:
            return self
        }
    }
}
