import Foundation

public struct Photo: Identifiable, Hashable, Sendable {
    public let id: String
    public var ownerID: String
    public var secret: String
    public var server: String
    public var farm: Int
    public var title: String
    public var description: String
    public var isPublic: Bool
    public var isFriend: Bool
    public var isFamily: Bool
    public var tags: [String]
    public var views: Int
    public var faves: Int
    public var comments: Int
    public var license: String
    public var media: String
    public var dateTaken: Date?
    /// How exact `dateTaken` is, in Flickr's terms: 0 to the second, 4 month, 6 year, 8 "circa".
    public var dateTakenGranularity: Int
    /// Flickr knows no capture date, and `dateTaken` is only the time of the upload.
    public var isDateTakenUnknown: Bool
    public var dateUploaded: Date?
    public var latitude: Double?
    public var longitude: Double?
    public var originalSecret: String?
    public var originalFormat: String?
    public var originalWidth: Int?
    public var originalHeight: Int?
    /// Direct URLs Flickr handed us via `extras`, keyed by size suffix ("q", "z", "l", "o").
    public var urls: [String: String]

    public init(
        id: String,
        ownerID: String = "",
        secret: String = "",
        server: String = "",
        farm: Int = 0,
        title: String = "",
        description: String = "",
        isPublic: Bool = true,
        isFriend: Bool = false,
        isFamily: Bool = false,
        tags: [String] = [],
        views: Int = 0,
        faves: Int = 0,
        comments: Int = 0,
        license: String = "",
        media: String = "photo",
        dateTaken: Date? = nil,
        dateTakenGranularity: Int = 0,
        isDateTakenUnknown: Bool = false,
        dateUploaded: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        originalSecret: String? = nil,
        originalFormat: String? = nil,
        originalWidth: Int? = nil,
        originalHeight: Int? = nil,
        urls: [String: String] = [:]
    ) {
        self.id = id
        self.ownerID = ownerID
        self.secret = secret
        self.server = server
        self.farm = farm
        self.title = title
        self.description = description
        self.isPublic = isPublic
        self.isFriend = isFriend
        self.isFamily = isFamily
        self.tags = tags
        self.views = views
        self.faves = faves
        self.comments = comments
        self.license = license
        self.media = media
        self.dateTaken = dateTaken
        self.dateTakenGranularity = dateTakenGranularity
        self.isDateTakenUnknown = isDateTakenUnknown
        self.dateUploaded = dateUploaded
        self.latitude = latitude
        self.longitude = longitude
        self.originalSecret = originalSecret
        self.originalFormat = originalFormat
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
        self.urls = urls
    }

    public init(json: JSONValue) {
        id = json["id"].string ?? ""
        ownerID = json["owner"].string ?? ""
        secret = json["secret"].string ?? ""
        server = json["server"].string ?? ""
        farm = json["farm"].int ?? 0
        title = json["title"].content ?? ""
        description = json["description"].content ?? ""
        isPublic = json["ispublic"].bool ?? true
        isFriend = json["isfriend"].bool ?? false
        isFamily = json["isfamily"].bool ?? false
        tags = (json["tags"].string ?? "")
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }
        views = json["views"].int ?? 0
        faves = json["count_faves"].int ?? 0
        comments = json["count_comments"].int ?? 0
        license = json["license"].string ?? ""
        media = json["media"].string ?? "photo"
        dateTaken = Photo.parseDateTaken(json["datetaken"].string)
        dateTakenGranularity = json["datetakengranularity"].int ?? 0
        isDateTakenUnknown = json["datetakenunknown"].bool ?? false
        dateUploaded = json["dateupload"].double.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }

        // Flickr signals "no location" by returning both latitude and longitude as 0.
        // Checking them together preserves valid photos taken on the equator or prime meridian.
        let rawLat = json["latitude"].double
        let rawLon = json["longitude"].double
        if let rawLat, let rawLon,
           NumericGuards.isValidCoordinate(latitude: rawLat, longitude: rawLon),
           !(rawLat == 0 && rawLon == 0) {
            latitude = rawLat
            longitude = rawLon
        } else {
            latitude = nil
            longitude = nil
        }

        originalSecret = json["originalsecret"].string
        originalFormat = json["originalformat"].string
        originalWidth = json["o_width"].int ?? json["width_o"].int
        originalHeight = json["o_height"].int ?? json["height_o"].int

        var collected: [String: String] = [:]
        for (key, value) in json.dictionary where key.hasPrefix("url_") {
            if let url = value.string { collected[String(key.dropFirst(4))] = url }
        }
        urls = collected
    }

    /// Parses the richer nested shape returned by `flickr.photos.getInfo`.
    public init(infoJSON json: JSONValue) {
        id = json["id"].string ?? ""
        ownerID = json["owner"]["nsid"].string ?? json["owner"].string ?? ""
        secret = json["secret"].string ?? ""
        server = json["server"].string ?? ""
        farm = json["farm"].int ?? 0
        title = json["title"].content ?? ""
        description = json["description"].content ?? ""

        let vis = json["visibility"]
        // Never call a photo public on Flickr's silence.
        isPublic = vis["ispublic"].bool ?? json["ispublic"].bool ?? false
        isFriend = vis["isfriend"].bool ?? json["isfriend"].bool ?? false
        isFamily = vis["isfamily"].bool ?? json["isfamily"].bool ?? false

        tags = json["tags"]["tag"].array
            .compactMap { entry -> String? in
                let raw = (entry["raw"].string ?? entry.content ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return raw.isEmpty ? nil : raw
            }

        views = json["views"].int ?? 0
        faves = json["count_faves"].int ?? 0
        comments = json["comments"].content.flatMap(Int.init) ?? json["comments"].int ?? 0
        license = json["license"].string ?? ""
        media = json["media"].string ?? "photo"
        dateTaken = Photo.parseDateTaken(json["dates"]["taken"].string)
        dateTakenGranularity = json["dates"]["takengranularity"].int ?? 0
        isDateTakenUnknown = json["dates"]["takenunknown"].bool ?? false
        dateUploaded = json["dates"]["posted"].double.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }

        let loc = json["location"]
        let rawLat = loc["latitude"].double
        let rawLon = loc["longitude"].double
        if let rawLat, let rawLon,
           NumericGuards.isValidCoordinate(latitude: rawLat, longitude: rawLon),
           !(rawLat == 0 && rawLon == 0) {
            latitude = rawLat
            longitude = rawLon
        } else {
            latitude = nil
            longitude = nil
        }

        originalSecret = json["originalsecret"].string
        originalFormat = json["originalformat"].string
        originalWidth = json["o_width"].int ?? json["width_o"].int
        originalHeight = json["o_height"].int ?? json["height_o"].int
        urls = [:]
    }

    static let gmtCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static let gmtAbbreviatedFormatStyle: Date.FormatStyle = {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = .gmt
        return style
    }()

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's proleptic Gregorian `days_from_civil` algorithm returning days since 1970-01-01.
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let d = Int64(day)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func makeGMTDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
        fractionalSeconds: Double = 0,
        utcOffsetSeconds: Int = 0
    ) -> Date? {
        guard (1...9999).contains(year),
              (1...12).contains(month),
              day >= 1 && day <= daysInMonth(year: year, month: month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second)
        else { return nil }
        let days = daysFromCivil(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400
            + Int64(hour) * 3_600
            + Int64(minute) * 60
            + Int64(second)
            - Int64(utcOffsetSeconds)
        return Date(timeIntervalSince1970: TimeInterval(wholeSeconds) + fractionalSeconds)
    }

    private static func parseDateTakenBuffer(_ buf: UnsafeBufferPointer<UInt8>) -> Date? {
        guard buf.count >= 19,
              buf[4] == 45, buf[7] == 45, buf[10] == 32, buf[13] == 58, buf[16] == 58
        else { return nil }

        func digits(_ start: Int, _ length: Int) -> Int? {
            var value = 0
            for idx in start..<(start + length) {
                let c = buf[idx]
                guard c >= 48 && c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }

        guard let year = digits(0, 4),
              let month = digits(5, 2),
              let day = digits(8, 2),
              let hour = digits(11, 2),
              let minute = digits(14, 2),
              let second = digits(17, 2)
        else { return nil }

        return makeGMTDate(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    private static func parseDateTakenCollection(_ utf8: String.UTF8View) -> Date? {
        var idx = utf8.startIndex
        let end = utf8.endIndex

        func readByte() -> UInt8? {
            guard idx < end else { return nil }
            let b = utf8[idx]
            utf8.formIndex(after: &idx)
            return b
        }
        func readDigits(_ length: Int) -> Int? {
            var value = 0
            for _ in 0..<length {
                guard let c = readByte(), c >= 48 && c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }

        guard let year = readDigits(4), readByte() == 45,
              let month = readDigits(2), readByte() == 45,
              let day = readDigits(2), readByte() == 32,
              let hour = readDigits(2), readByte() == 58,
              let minute = readDigits(2), readByte() == 58,
              let second = readDigits(2)
        else { return nil }

        return makeGMTDate(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    /// The capture time, or `nil` when it is unknown or only the year, month, or day is known. Flickr gives
    /// those a time of midnight, which says nothing about when in the day, or in what order, photos were taken.
    var momentTaken: Date? {
        guard !isDateTakenUnknown, dateTakenGranularity == 0, let dateTaken,
              Int64(dateTaken.timeIntervalSince1970.rounded()) % 86_400 != 0 else { return nil }
        return dateTaken
    }

    /// Whether this photo can't have been taken on `other`, going by the less exact of the two dates.
    func wasTakenAtAnotherTime(than other: Date, granularity: Int = 0) -> Bool {
        guard let dateTaken, !isDateTakenUnknown else { return false }
        let otherPhoto = Photo(id: "", dateTaken: other, dateTakenGranularity: granularity)
        if momentTaken != nil, otherPhoto.momentTaken != nil { return dateTaken != other }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        switch max(dateTakenGranularity, granularity) {
        case 0: return !calendar.isDate(dateTaken, equalTo: other, toGranularity: .day)
        case ...4: return !calendar.isDate(dateTaken, equalTo: other, toGranularity: .month)
        case ...6: return !calendar.isDate(dateTaken, equalTo: other, toGranularity: .year)
        default: return false
        }
    }

    /// Thread-safe, zero-allocation parser for Flickr's `yyyy-MM-dd HH:mm:ss` zone-less wall-clock string.
    ///
    /// Stored in GMT so hour/day components remain identical to the camera's local clock
    /// regardless of the viewer's current timezone.
    public static func parseDateTaken(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let utf8 = raw.utf8
        if let result = utf8.withContiguousStorageIfAvailable({ parseDateTakenBuffer($0) }) {
            return result
        }
        return parseDateTakenCollection(utf8)
    }

    /// Formats a GMT wall-clock `dateTaken` back to Flickr's `yyyy-MM-dd HH:mm:ss` format.
    public static func formatDateTaken(_ date: Date) -> String {
        let c = gmtCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            locale: posixLocale,
            c.year ?? 0, c.month ?? 0, c.day ?? 0,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// How exact `dateTaken` is, if it isn't: Flickr fills in the rest with January, the 1st, or midnight.
    enum DatePrecision: String {
        case month, year, approximate
    }

    var dateTakenPrecision: DatePrecision? {
        switch dateTakenGranularity {
        case ...0: nil
        case ...4: .month
        case ...6: .year
        default: .approximate
        }
    }

    /// Formats `dateTaken` without shifting the camera's wall-clock time by the local UTC offset, and
    /// without showing more than is known.
    public var formattedDateTaken: String? {
        guard let dateTaken else { return nil }
        let style = Date.FormatStyle(timeZone: .gmt)
        return switch dateTakenPrecision {
        case nil: dateTaken.formatted(Self.gmtAbbreviatedFormatStyle)
        case .month: dateTaken.formatted(style.month(.abbreviated).year())
        case .year: dateTaken.formatted(style.year())
        case .approximate: "about \(dateTaken.formatted(style.year()))"
        }
    }

    /// The address Flickr's photo lists gave for `size`.
    func listedURL(size: PhotoSize) -> URL? {
        guard let known = urls[size.extrasKey], let url = URL(string: known),
              URLValidator.isValidFlickrMediaURL(url) else { return nil }
        return url
    }

    /// The original, if it is no larger than `size`. Flickr makes no enlarged copies.
    func originalIfNoLarger(than size: PhotoSize) -> URL? {
        guard let limit = size.longEdge, let originalWidth, let originalHeight,
              max(originalWidth, originalHeight) <= limit else { return nil }
        return listedURL(size: .original)
    }

    /// The best picture up to `size`, or a constructed address if Flickr hasn't said which sizes there are.
    public func url(size: PhotoSize) -> URL? {
        if let known = listedURL(size: size) { return known }
        if let original = originalIfNoLarger(than: size) { return original }
        // The list leaves out sizes that don't exist, which are those larger than the photo.
        let smaller: [PhotoSize] = switch size {
        case .large: [.medium, .small]
        case .medium: [.small]
        case .small, .thumbnail, .original: []
        }
        for size in smaller {
            if let known = listedURL(size: size) { return known }
        }

        guard NumericGuards.isSafeFlickrPathComponent(server),
              NumericGuards.isSafeFlickrPathComponent(id)
        else { return nil }

        if size == .original {
            guard let originalSecret,
                  let originalFormat,
                  NumericGuards.isSafeFlickrPathComponent(originalSecret)
            else { return nil }
            let trimmedFormat = originalFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanFormat = SecureFileIO.sanitizedExtension(trimmedFormat, fallback: "")
            guard !cleanFormat.isEmpty, cleanFormat == trimmedFormat else { return nil }
            var comps = URLComponents()
            comps.scheme = "https"
            comps.host = "live.staticflickr.com"
            comps.path = "/\(server)/\(id)_\(originalSecret)_o.\(cleanFormat)"
            guard let built = comps.url, URLValidator.isValidFlickrMediaURL(built) else { return nil }
            return built
        }

        guard NumericGuards.isSafeFlickrPathComponent(secret) else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "live.staticflickr.com"
        comps.path = "/\(server)/\(id)_\(secret)_\(size.suffix).jpg"
        guard let built = comps.url, URLValidator.isValidFlickrMediaURL(built) else { return nil }
        return built
    }

    /// Canonical Flickr web page for this photo.
    public func webURL(fallbackOwner: String? = nil) -> URL? {
        let owner = !ownerID.isEmpty ? ownerID : (fallbackOwner ?? "")
        if !owner.isEmpty {
            return URLValidator.buildFlickrPhotoWebURL(owner: owner, photoID: id)
        }
        guard NumericGuards.isNumericID(id) else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "www.flickr.com"
        comps.path = "/photo.gne"
        comps.queryItems = [URLQueryItem(name: "id", value: id)]
        guard let url = comps.url, URLValidator.isValidFlickrWebURL(url) else { return nil }
        return url
    }

    public var webURL: URL? { webURL(fallbackOwner: nil) }

    public var hasLocation: Bool { latitude != nil && longitude != nil }

    public var visibility: PhotoVisibility {
        PhotoVisibility(isPublic: isPublic, isFriend: isFriend, isFamily: isFamily)
    }
}

/// Flickr's five mutually-exclusive visibility combinations.
public enum PhotoVisibility: String, CaseIterable, Sendable, Hashable {
    case publicAll
    case friends
    case family
    case friendsAndFamily
    case privateOnly

    public var label: String {
        switch self {
        case .publicAll: return "Public"
        case .friends: return "Friends only"
        case .family: return "Family only"
        case .friendsAndFamily: return "Friends & family"
        case .privateOnly: return "Private"
        }
    }

    /// Whether switching to this from `other` lets anyone see the photo who couldn't before.
    public func reachesMorePeople(than other: PhotoVisibility) -> Bool {
        guard other != .publicAll else { return false }
        return isPublic || (isFriend && !other.isFriend) || (isFamily && !other.isFamily)
    }

    public var isPublic: Bool { self == .publicAll }
    public var isFriend: Bool { self == .friends || self == .friendsAndFamily }
    public var isFamily: Bool { self == .family || self == .friendsAndFamily }

    public init(isPublic: Bool, isFriend: Bool, isFamily: Bool) {
        if isPublic {
            self = .publicAll
        } else if isFriend && isFamily {
            self = .friendsAndFamily
        } else if isFriend {
            self = .friends
        } else if isFamily {
            self = .family
        } else {
            self = .privateOnly
        }
    }
}

/// Standard Flickr license IDs used by `flickr.photos.licenses.setLicense`.
public enum FlickrLicense: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case allRightsReserved = "0"
    case ccByNcSa = "1"
    case ccByNc = "2"
    case ccByNcNd = "3"
    case ccBy = "4"
    case ccBySa = "5"
    case ccByNd = "6"
    case noKnownRestrictions = "7"
    case usGovWork = "8"
    case cc0 = "9"
    case publicDomainMark = "10"

    /// Whether this lets other people reuse the photo, which can't be taken back from those who
    /// already have a copy.
    public var permitsReuse: Bool { self != .allRightsReserved }

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .allRightsReserved: return "All Rights Reserved"
        case .ccByNcSa: return "Attribution-NonCommercial-ShareAlike (CC BY-NC-SA)"
        case .ccByNc: return "Attribution-NonCommercial (CC BY-NC)"
        case .ccByNcNd: return "Attribution-NonCommercial-NoDerivs (CC BY-NC-ND)"
        case .ccBy: return "Attribution (CC BY)"
        case .ccBySa: return "Attribution-ShareAlike (CC BY-SA)"
        case .ccByNd: return "Attribution-NoDerivs (CC BY-ND)"
        case .noKnownRestrictions: return "No known copyright restrictions"
        case .usGovWork: return "United States Government Work"
        case .cc0: return "Public Domain Dedication (CC0)"
        case .publicDomainMark: return "Public Domain Mark"
        }
    }

    public var shortLabel: String {
        switch self {
        case .allRightsReserved: return "All Rights Reserved"
        case .ccByNcSa: return "CC BY-NC-SA"
        case .ccByNc: return "CC BY-NC"
        case .ccByNcNd: return "CC BY-NC-ND"
        case .ccBy: return "CC BY"
        case .ccBySa: return "CC BY-SA"
        case .ccByNd: return "CC BY-ND"
        case .noKnownRestrictions: return "No Known Restrictions"
        case .usGovWork: return "US Gov Work"
        case .cc0: return "CC0 Public Domain"
        case .publicDomainMark: return "Public Domain"
        }
    }
}

/// Content type codes accepted by `flickr.photos.setContentType` (1-based on write API).
public enum FlickrContentType: Int, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case photo = 1
    case screenshot = 2
    case other = 3

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .photo: return "Photo"
        case .screenshot: return "Screenshot"
        case .other: return "Other (Art / Illustration)"
        }
    }
}

/// Safety level codes accepted by `flickr.photos.setSafetyLevel`.
public enum FlickrSafetyLevel: Int, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case safe = 1
    case moderate = 2
    case restricted = 3

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .safe: return "Safe"
        case .moderate: return "Moderate"
        case .restricted: return "Restricted"
        }
    }
}

/// Pure, testable transformations used by bulk metadata editing.
public enum BulkMetadata {
    public enum DescriptionMode: String, CaseIterable, Sendable, Identifiable {
        case fillEmpty = "Fill empty"
        case append = "Append"
        case replace = "Replace"

        public var id: String { rawValue }
    }

    /// Computes the updated tag list for a single photo when adding and removing tags.
    /// Returns `nil` if the resulting tag list is unchanged so callers can skip redundant API writes.
    public static func updatedTags(
        existing: [String],
        adding: [String],
        removing: [String]
    ) -> [String]? {
        updatedRawTags(existing: existing, adding: adding, removing: removing)
    }

    /// Flickr's normalized form of a tag: lowercase letters and digits only ("New York" → "newyork").
    /// Machine tags (`ns:key=value`) keep their punctuation, and so do tags with nothing else ("+++").
    public static func normalizedTag(_ tag: String) -> String {
        let lower = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .precomposedStringWithCanonicalMapping
        if lower.contains(":"), lower.contains("=") { return lower }
        let letters = lower.unicodeScalars.filter(CharacterSet.alphanumerics.contains)
        return letters.isEmpty ? lower : String(String.UnicodeScalarView(letters))
    }

    /// Computes the raw tag list to send after a removal, matching on Flickr's normalized form because
    /// list endpoints (and so the local index) only ever report that. Untouched tags keep the
    /// spelling the owner typed. Removals come first, so a tag can be respelled by removing "newyork"
    /// and adding "New York". Returns `nil` when nothing changes.
    static func updatedRawTags(existing: [String], adding: [String], removing: [String]) -> [String]? {
        let removeKeys = Set(removing.map(normalizedTag)).subtracting([""])
        var result = existing.filter { !removeKeys.contains(normalizedTag($0)) }
        var present = Set(result.map(normalizedTag))
        for tag in adding {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, present.insert(normalizedTag(trimmed)).inserted else { continue }
            result.append(trimmed)
        }
        return result == existing ? nil : result
    }

    /// Computes the updated description for a single photo under `mode`.
    /// Returns `nil` when no change is needed so callers can skip redundant API writes.
    public static func updatedDescription(
        existing: String,
        mode: DescriptionMode,
        text: String
    ) -> String? {
        let trimmedExisting = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .fillEmpty:
            guard trimmedExisting.isEmpty, !text.isEmpty else { return nil }
            return text
        case .append:
            guard !text.isEmpty else { return nil }
            if trimmedExisting.isEmpty { return text }
            if existing.hasSuffix("\n") { return existing + text }
            return existing + "\n" + text
        case .replace:
            return existing == text ? nil : text
        }
    }

    /// Relative offset used to fix camera clock or timezone drift across a shoot.
    public struct DateShift: Equatable, Hashable, Sendable {
        public enum Direction: String, CaseIterable, Sendable, Identifiable {
            case forward = "+"
            case backward = "−"

            public var id: String { rawValue }
            public var label: String { self == .forward ? "Forward (+)" : "Backward (−)" }
        }

        public var direction: Direction
        public var days: Int
        public var hours: Int
        public var minutes: Int
        public var seconds: Int

        public init(
            direction: Direction = .forward,
            days: Int = 0,
            hours: Int = 0,
            minutes: Int = 0,
            seconds: Int = 0
        ) {
            self.direction = direction
            self.days = max(0, days)
            self.hours = max(0, hours)
            self.minutes = max(0, minutes)
            self.seconds = max(0, seconds)
        }

        private static let maxOffsetSeconds: TimeInterval = 365_000.0 * 86_400.0

        public init(offsetSeconds: TimeInterval) {
            guard offsetSeconds.isFinite else {
                direction = .forward
                days = 0
                hours = 0
                minutes = 0
                seconds = 0
                return
            }
            let clamped = max(-Self.maxOffsetSeconds, min(Self.maxOffsetSeconds, offsetSeconds)).rounded()
            direction = clamped >= 0 ? .forward : .backward
            let total = Int(clamped < 0 ? -clamped : clamped)
            days = total / 86_400
            let remDays = total % 86_400
            hours = remDays / 3_600
            let remHours = remDays % 3_600
            minutes = remHours / 60
            seconds = remHours % 60
        }

        public static func between(from oldDate: Date, to newDate: Date) -> DateShift {
            DateShift(offsetSeconds: newDate.timeIntervalSince(oldDate))
        }

        public var magnitudeSeconds: TimeInterval {
            TimeInterval(days) * 86_400.0
                + TimeInterval(hours) * 3_600.0
                + TimeInterval(minutes) * 60.0
                + TimeInterval(seconds)
        }

        public var offsetSeconds: TimeInterval {
            direction == .forward ? magnitudeSeconds : -magnitudeSeconds
        }

        public var isZero: Bool { magnitudeSeconds == 0 }

        public func applying(to date: Date) -> Date {
            date.addingTimeInterval(offsetSeconds)
        }

        public var summary: String {
            guard !isZero else { return "No change" }
            var parts: [String] = []
            if days > 0 { parts.append("\(days)d") }
            if hours > 0 { parts.append("\(hours)h") }
            if minutes > 0 { parts.append("\(minutes)m") }
            if seconds > 0 { parts.append("\(seconds)s") }
            return "\(direction.rawValue)\(parts.joined(separator: " "))"
        }
    }

    public struct DateShiftEntry: Sendable, Equatable {
        public var photo: Photo
        public var oldDate: Date
        public var newDate: Date

        public init(photo: Photo, oldDate: Date, newDate: Date) {
            self.photo = photo
            self.oldDate = oldDate
            self.newDate = newDate
        }
    }

    /// Computes capture-date shifts for all photos that have an existing `dateTaken`.
    /// Returns an empty list if `shift.isZero`.
    public static func dateShiftPlan(for photos: [Photo], shift: DateShift) -> [DateShiftEntry] {
        guard !shift.isZero else { return [] }
        return photos.compactMap { photo in
            guard let oldDate = photo.dateTaken else { return nil }
            return DateShiftEntry(photo: photo, oldDate: oldDate, newDate: shift.applying(to: oldDate))
        }
    }
}

public enum PhotoSize: String, CaseIterable, Sendable {
    case thumbnail
    case small
    case medium
    case large
    case original

    var suffix: String {
        switch self {
        case .thumbnail: return "q"   // 150x150 square
        case .small: return "n"       // 320 on the long edge
        case .medium: return "z"      // 640
        case .large: return "b"       // 1024
        case .original: return "o"
        }
    }

    var extrasKey: String {
        switch self {
        case .thumbnail: return "q"
        case .small: return "n"
        case .medium: return "z"
        case .large: return "l"
        case .original: return "o"
        }
    }

    /// Pixels on the long edge, for sizes that keep the photo's shape.
    var longEdge: Int? {
        switch self {
        case .thumbnail, .original: return nil
        case .small: return 320
        case .medium: return 640
        case .large: return 1024
        }
    }

    public var label: String {
        switch self {
        case .thumbnail: return "Thumbnail (150px)"
        case .small: return "Small (320px)"
        case .medium: return "Medium (640px)"
        case .large: return "Large (1024px)"
        case .original: return "Original"
        }
    }
}

public struct Album: Identifiable, Hashable, Sendable {
    public let id: String
    public var title: String
    public var description: String
    public var photoCount: Int
    public var videoCount: Int
    public var primaryPhotoID: String
    public var secret: String
    public var server: String
    /// When the album last changed on Flickr.
    public var dateUpdated: Date?

    public init(
        id: String,
        title: String,
        description: String = "",
        photoCount: Int = 0,
        videoCount: Int = 0,
        primaryPhotoID: String = "",
        secret: String = "",
        server: String = "",
        dateUpdated: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.photoCount = photoCount
        self.videoCount = videoCount
        self.primaryPhotoID = primaryPhotoID
        self.secret = secret
        self.server = server
        self.dateUpdated = dateUpdated
    }

    public init(json: JSONValue) {
        id = json["id"].string ?? ""
        title = json["title"].content ?? ""
        description = json["description"].content ?? ""
        photoCount = json["photos"].int ?? 0
        videoCount = json["videos"].int ?? 0
        primaryPhotoID = json["primary"].string ?? ""
        secret = json["secret"].string ?? ""
        server = json["server"].string ?? ""
        dateUpdated = json["date_update"].double.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
    }

    public var coverURL: URL? {
        guard NumericGuards.isSafeFlickrPathComponent(server),
              NumericGuards.isSafeFlickrPathComponent(primaryPhotoID),
              NumericGuards.isSafeFlickrPathComponent(secret)
        else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "live.staticflickr.com"
        comps.path = "/\(server)/\(primaryPhotoID)_\(secret)_q.jpg"
        guard let url = comps.url, URLValidator.isValidFlickrMediaURL(url) else { return nil }
        return url
    }

    public var totalCount: Int { photoCount + videoCount }
}

public struct ExifEntry: Hashable, Sendable, Codable {
    public var tagspace: String
    public var tag: String
    public var label: String
    public var raw: String
    public var clean: String?

    public init(tagspace: String = "", tag: String, label: String = "", raw: String, clean: String? = nil) {
        self.tagspace = tagspace
        self.tag = tag
        self.label = label
        self.raw = raw
        self.clean = clean
    }

    public init(json: JSONValue) {
        tagspace = json["tagspace"].string ?? ""
        tag = json["tag"].string ?? ""
        label = json["label"].string ?? ""
        raw = json["raw"].content ?? ""
        clean = json["clean"].content
    }

    public var displayValue: String { clean ?? raw }

    /// Stable identifier that avoids collisions when multiple EXIF tagspaces share a tag name.
    public var uniqueKey: String { "\(tagspace)|\(tag)|\(label)" }
}

/// One size variant returned by `flickr.photos.getSizes`.
public struct PhotoSizeInfo: Hashable, Sendable {
    public var label: String
    public var source: String
    public var width: Int
    public var height: Int
    public var media: String

    public init(label: String, source: String, width: Int, height: Int, media: String = "photo") {
        self.label = label
        self.source = source
        self.width = width
        self.height = height
        self.media = media
    }

    public init(json: JSONValue) {
        label = json["label"].string ?? ""
        source = json["source"].string ?? ""
        width = json["width"].int ?? 0
        height = json["height"].int ?? 0
        media = json["media"].string ?? "photo"
    }
}

/// One page of results, plus enough state to know whether to keep paging.
public struct PhotoPage: Sendable {
    public var photos: [Photo]
    public var page: Int
    public var pages: Int
    public var total: Int
    /// Flickr's clock when it answered, if the reply said.
    public var serverDate: Date?

    public var hasMore: Bool { page < pages }
}
