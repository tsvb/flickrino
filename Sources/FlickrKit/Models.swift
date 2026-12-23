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
        dateUploaded = json["dateupload"].double.map { Date(timeIntervalSince1970: $0) }

        // Flickr signals "no location" by returning both latitude and longitude as 0.
        // Checking them together preserves valid photos taken on the equator or prime meridian.
        let rawLat = json["latitude"].double
        let rawLon = json["longitude"].double
        if let rawLat, let rawLon, !(rawLat == 0 && rawLon == 0) {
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
        isPublic = vis["ispublic"].bool ?? json["ispublic"].bool ?? true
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
        dateUploaded = json["dates"]["posted"].double.map { Date(timeIntervalSince1970: $0) }

        let loc = json["location"]
        let rawLat = loc["latitude"].double
        let rawLon = loc["longitude"].double
        if let rawLat, let rawLon, !(rawLat == 0 && rawLon == 0) {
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

    /// Thread-safe parser for Flickr's `yyyy-MM-dd HH:mm:ss` zone-less wall-clock string.
    ///
    /// Stored in GMT so hour/day components remain identical to the camera's local clock
    /// regardless of the viewer's current timezone.
    public static func parseDateTaken(_ raw: String?) -> Date? {
        guard let raw, raw.count >= 19 else { return nil }
        let bytes = Array(raw.utf8)
        func digits(_ start: Int, _ length: Int) -> Int? {
            var value = 0
            for index in start..<(start + length) {
                let c = bytes[index]
                guard c >= 48 && c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }
        guard bytes[4] == 45, bytes[7] == 45, bytes[10] == 32, bytes[13] == 58, bytes[16] == 58,
              let year = digits(0, 4),
              let month = digits(5, 2),
              let day = digits(8, 2),
              let hour = digits(11, 2),
              let minute = digits(14, 2),
              let second = digits(17, 2)
        else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(
            timeZone: .gmt,
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        ))
    }

    /// Formats a GMT wall-clock `dateTaken` back to Flickr's `yyyy-MM-dd HH:mm:ss` format.
    public static func formatDateTaken(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            c.year ?? 0, c.month ?? 0, c.day ?? 0,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// Formats `dateTaken` without shifting the camera's wall-clock time by the local UTC offset.
    public var formattedDateTaken: String? {
        guard let dateTaken else { return nil }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = .gmt
        return dateTaken.formatted(style)
    }

    /// Falls back to constructing a static URL when `extras` didn't include the size.
    public func url(size: PhotoSize) -> URL? {
        if let known = urls[size.extrasKey], let url = URL(string: known) { return url }

        if size == .original {
            guard let originalSecret, let originalFormat else { return nil }
            return URL(string: "https://live.staticflickr.com/\(server)/\(id)_\(originalSecret)_o.\(originalFormat)")
        }
        return URL(string: "https://live.staticflickr.com/\(server)/\(id)_\(secret)_\(size.suffix).jpg")
    }

    /// Canonical Flickr web page for this photo.
    public func webURL(fallbackOwner: String? = nil) -> URL? {
        let owner = !ownerID.isEmpty ? ownerID : (fallbackOwner ?? "")
        if !owner.isEmpty {
            return URL(string: "https://www.flickr.com/photos/\(owner)/\(id)")
        }
        return URL(string: "https://www.flickr.com/photo.gne?id=\(id)")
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
        let removeSet = Set(removing.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            .filter { !$0.isEmpty }

        var result = existing.filter { !removeSet.contains($0.lowercased()) }
        var presentLower = Set(result.map { $0.lowercased() })

        for raw in adding {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            guard !trimmed.isEmpty, !removeSet.contains(lower), presentLower.insert(lower).inserted else {
                continue
            }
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

        public init(offsetSeconds: TimeInterval) {
            let rounded = Int(offsetSeconds.rounded())
            direction = rounded >= 0 ? .forward : .backward
            let total = abs(rounded)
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
            TimeInterval(days * 86_400 + hours * 3_600 + minutes * 60 + seconds)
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

    public init(
        id: String,
        title: String,
        description: String = "",
        photoCount: Int = 0,
        videoCount: Int = 0,
        primaryPhotoID: String = "",
        secret: String = "",
        server: String = ""
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.photoCount = photoCount
        self.videoCount = videoCount
        self.primaryPhotoID = primaryPhotoID
        self.secret = secret
        self.server = server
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
    }

    public var coverURL: URL? {
        guard !primaryPhotoID.isEmpty, !secret.isEmpty, !server.isEmpty else { return nil }
        return URL(string: "https://live.staticflickr.com/\(server)/\(primaryPhotoID)_\(secret)_q.jpg")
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

    public var hasMore: Bool { page < pages }
}
