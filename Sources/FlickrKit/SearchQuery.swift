import Foundation

/// Numeric comparison operator used by structured search tokens (`iso:>=1600`, `year:2020..2024`).
public enum NumericFilter: Sendable, Equatable {
    case equal(Double)
    case greaterThan(Double)
    case greaterOrEqual(Double)
    case lessThan(Double)
    case lessOrEqual(Double)
    case range(Double, Double)
}

/// Structured representation of a user's search string.
///
/// Supports plain text, quoted phrases, `-exclusions`, and power-user tokens:
/// - `tag:street`, `-tag:wedding`
/// - `camera:"Nikon Z 7"`, `lens:50mm`, `focal:>=50`, `f:<=2.8`, `iso:>=1600`
/// - `place:kyoto`, `city:paris`, `country:japan`
/// - `year:2024`, `year:2020..2024`, `views:>=100`, `faves:>0`, `comments:>0`, `width:>=4000`, `height:>=3000`
/// - `album:"Japan 2025"`, `-album:Archive`
/// - `is:untagged`, `is:untitled`, `is:no-description`, `is:private`, `is:public`, `is:friends`, `is:family`,
///   `is:geotagged`, `is:ungeotagged`, `is:video`, `is:photo`, `is:not-in-album`, `is:in-album`,
///   `is:portrait`, `is:landscape`, `is:square`, `is:panorama`, `is:analyzed`, `has:exif`, `has:vision`,
///   `has:tags`, `has:geo`, `has:description`
public struct ParsedSearchQuery: Sendable, Equatable {
    public enum Aspect: Sendable, Equatable {
        case portrait, landscape, square, panorama
    }

    public var includeTerms: [String] = []
    public var excludeTerms: [String] = []
    public var includeTags: [String] = []
    public var excludeTags: [String] = []
    public var includeAlbums: [String] = []
    public var excludeAlbums: [String] = []
    public var includePlaces: [String] = []
    public var excludePlaces: [String] = []
    public var includeCities: [String] = []
    public var excludeCities: [String] = []
    public var includeCountries: [String] = []
    public var excludeCountries: [String] = []

    public var camera: String?
    public var lens: String?
    public var focalLength: NumericFilter?
    public var aperture: NumericFilter?
    public var iso: NumericFilter?

    public var year: NumericFilter?
    public var views: NumericFilter?
    public var faves: NumericFilter?
    public var comments: NumericFilter?
    public var width: NumericFilter?
    public var height: NumericFilter?

    public var hasTags: Bool?
    public var hasTitle: Bool?
    public var hasDescription: Bool?
    public var hasGeo: Bool?
    public var isPublic: Bool?
    public var isFriend: Bool?
    public var isFamily: Bool?
    public var media: PhotoFilter.Media?
    public var inAlbum: Bool?
    public var aspect: Aspect?
    public var hasExif: Bool?
    public var hasVision: Bool?

    public init() {}

    public var isEmpty: Bool {
        self == ParsedSearchQuery()
    }

    public var hasTextTerms: Bool {
        !includeTerms.isEmpty || !excludeTerms.isEmpty
    }

    public static let maxInputLength = 4_096
    public static let maxTokenCount = 64

    public static func parse(_ input: String) -> ParsedSearchQuery {
        let sanitized = String(input.prefix(maxInputLength)).replacingOccurrences(of: "\0", with: "")
        var query = ParsedSearchQuery()
        for rawToken in tokenize(sanitized) {
            let negated = rawToken.hasPrefix("-") && rawToken.count > 1
            let token = negated ? String(rawToken.dropFirst()) : rawToken

            if let colon = token.firstIndex(of: ":"), colon != token.startIndex {
                let key = token[..<colon].lowercased()
                let rawValue = String(token[token.index(after: colon)...])
                let value = unquote(rawValue)
                if !value.isEmpty, applyToken(key: key, value: value, negated: negated, to: &query) {
                    continue
                }
            }

            let cleaned = unquote(token).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if negated {
                query.excludeTerms.append(cleaned)
            } else {
                query.includeTerms.append(cleaned)
            }
        }
        return query
    }

    private static func applyToken(
        key: String,
        value: String,
        negated: Bool,
        to query: inout ParsedSearchQuery
    ) -> Bool {
        switch key {
        case "tag", "tags":
            if negated { query.excludeTags.append(value.lowercased()) }
            else { query.includeTags.append(value.lowercased()) }
            return true

        case "album", "set":
            if negated { query.excludeAlbums.append(value) }
            else { query.includeAlbums.append(value) }
            return true

        case "place", "location", "loc":
            if negated { query.excludePlaces.append(value) }
            else { query.includePlaces.append(value) }
            return true

        case "city":
            if negated { query.excludeCities.append(value) }
            else { query.includeCities.append(value) }
            return true

        case "country":
            if negated { query.excludeCountries.append(value) }
            else { query.includeCountries.append(value) }
            return true

        case "camera", "cam", "body":
            query.camera = value
            return true

        case "lens":
            query.lens = value
            return true

        case "focal", "mm":
            guard let num = parseNumeric(value.replacingOccurrences(of: "mm", with: "", options: .caseInsensitive)) else {
                return false
            }
            query.focalLength = num
            return true

        case "f", "aperture", "fstop":
            let cleaned = value
                .replacingOccurrences(of: "f/", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "f", with: "", options: .caseInsensitive)
            guard let num = parseNumeric(cleaned) else { return false }
            query.aperture = num
            return true

        case "iso":
            guard let num = parseNumeric(value) else { return false }
            query.iso = num
            return true

        case "year", "y":
            guard let num = parseNumeric(value) else { return false }
            query.year = num
            return true

        case "views", "view":
            guard let num = parseNumeric(value) else { return false }
            query.views = num
            return true

        case "faves", "fave", "favorites", "fav":
            guard let num = parseNumeric(value) else { return false }
            query.faves = num
            return true

        case "comments", "comment":
            guard let num = parseNumeric(value) else { return false }
            query.comments = num
            return true

        case "width", "w":
            guard let num = parseNumeric(value) else { return false }
            query.width = num
            return true

        case "height", "h":
            guard let num = parseNumeric(value) else { return false }
            query.height = num
            return true

        case "is", "has":
            return applyFlag(value.lowercased(), negated: negated, to: &query)

        default:
            return false
        }
    }

    private static func applyFlag(_ flag: String, negated: Bool, to query: inout ParsedSearchQuery) -> Bool {
        let truth = !negated
        switch flag {
        case "untagged", "no-tags", "notags":
            query.hasTags = !truth
        case "tagged", "tags", "tag":
            query.hasTags = truth
        case "untitled", "no-title", "notitle":
            query.hasTitle = !truth
        case "titled", "title":
            query.hasTitle = truth
        case "no-description", "nodescription", "undescribed":
            query.hasDescription = !truth
        case "description", "desc", "described":
            query.hasDescription = truth
        case "geo", "geotagged", "location":
            query.hasGeo = truth
        case "ungeotagged", "no-geo", "nogeo", "no-location":
            query.hasGeo = !truth
        case "public":
            query.isPublic = truth
        case "private":
            query.isPublic = !truth
        case "friends", "friend":
            query.isFriend = truth
        case "family":
            query.isFamily = truth
        case "video", "videos":
            query.media = truth ? .videos : .photos
        case "photo", "photos":
            query.media = truth ? .photos : .videos
        case "not-in-album", "notinset", "orphan", "unfiled":
            query.inAlbum = !truth
        case "in-album", "inalbum", "filed":
            query.inAlbum = truth
        case "portrait", "vertical":
            query.aspect = .portrait
        case "landscape", "horizontal":
            query.aspect = .landscape
        case "square":
            query.aspect = .square
        case "panorama", "pano":
            query.aspect = .panorama
        case "exif":
            query.hasExif = truth
        case "vision", "analyzed", "ai":
            query.hasVision = truth
        default:
            return false
        }
        return true
    }

    static func parseNumeric(_ raw: String) -> NumericFilter? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if let dots = s.range(of: "..") {
            let lhs = s[..<dots.lowerBound].trimmingCharacters(in: .whitespaces)
            let rhs = s[dots.upperBound...].trimmingCharacters(in: .whitespaces)
            if let a = Double(lhs), let b = Double(rhs), a.isFinite, b.isFinite {
                return .range(min(a, b), max(a, b))
            }
            return nil
        }
        if s.hasPrefix(">="), let v = Double(s.dropFirst(2)), v.isFinite { return .greaterOrEqual(v) }
        if s.hasPrefix("<="), let v = Double(s.dropFirst(2)), v.isFinite { return .lessOrEqual(v) }
        if s.hasPrefix(">"), let v = Double(s.dropFirst(1)), v.isFinite { return .greaterThan(v) }
        if s.hasPrefix("<"), let v = Double(s.dropFirst(1)), v.isFinite { return .lessThan(v) }
        if let v = Double(s), v.isFinite { return .equal(v) }
        return nil
    }

    /// Splits a query string into whitespace-delimited tokens while preserving quoted segments
    /// (including `camera:"Nikon Z 7"` and `"golden gate"`), bounded by `maxTokenCount`.
    private static func tokenize(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false

        for ch in input {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                    if tokens.count >= maxTokenCount {
                        return tokens
                    }
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty && tokens.count < maxTokenCount {
            tokens.append(current)
        }
        return tokens
    }

    private static func unquote(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\0", with: "")
    }
}
