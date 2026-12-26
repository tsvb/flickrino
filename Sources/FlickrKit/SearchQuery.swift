import Foundation

/// Numeric comparison operator used by structured search tokens (`iso:>=1600`, `year:2020..2024`).
public indirect enum NumericFilter: Sendable, Equatable {
    case equal(Double)
    case greaterThan(Double)
    case greaterOrEqual(Double)
    case lessThan(Double)
    case lessOrEqual(Double)
    case range(Double, Double)
    /// Matches everything the wrapped filter doesn't, including photos whose value is unknown.
    case not(NumericFilter)
}

/// Structured representation of a user's search string.
///
/// Every token narrows the result, so repeating one combines both conditions, and a leading `-`
/// negates any token. Supports plain text, quoted phrases, `-exclusions`, and power-user tokens:
/// - `tag:street`, `-tag:wedding`
/// - `camera:"Nikon Z 7"`, `lens:50mm`, `focal:>=50`, `f:<=2.8`, `iso:>=1600`
/// - `place:kyoto`, `city:paris`, `country:japan`
/// - `year:2024`, `year:2020..2024`, `views:>=100`, `faves:>0`, `comments:>0`, `width:>=4000`, `height:>=3000`
/// - `album:"Japan 2025"`, `-album:Archive`
/// - `camera:="iPhone 15"` for the whole name, where `camera:"iPhone 15"` also finds "iPhone 15 Pro"
///   (also for `lens:`, `album:`, `place:`, `city:`, and `country:`)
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

    public var includeCameras: [String] = []
    public var excludeCameras: [String] = []
    public var includeLenses: [String] = []
    public var excludeLenses: [String] = []
    public var includeAspects: [Aspect] = []
    public var excludeAspects: [Aspect] = []

    public var focalLength: [NumericFilter] = []
    public var aperture: [NumericFilter] = []
    public var iso: [NumericFilter] = []

    public var year: [NumericFilter] = []
    public var views: [NumericFilter] = []
    public var faves: [NumericFilter] = []
    public var comments: [NumericFilter] = []
    public var width: [NumericFilter] = []
    public var height: [NumericFilter] = []

    public var hasTags: Bool?
    public var hasTitle: Bool?
    public var hasDescription: Bool?
    public var hasGeo: Bool?
    public var isPublic: Bool?
    public var isFriend: Bool?
    public var isFamily: Bool?
    public var media: PhotoFilter.Media?
    public var inAlbum: Bool?
    public var hasExif: Bool?
    public var hasVision: Bool?
    /// Set by tokens no photo can satisfy together, such as `is:public is:private`.
    public var isContradictory = false

    public init() {}

    public var isEmpty: Bool {
        self == ParsedSearchQuery()
    }

    public var hasTextTerms: Bool {
        !includeTerms.isEmpty || !excludeTerms.isEmpty
    }

    /// Whether the query has anything besides words to search for.
    var hasTokens: Bool {
        var rest = self
        rest.includeTerms = []
        rest.excludeTerms = []
        return !rest.isEmpty
    }

    /// The words alone, in the syntax Flickr's own search shares.
    var plainText: String {
        func quoted(_ term: String) -> String { term.contains(where: \.isWhitespace) ? "\"\(term)\"" : term }
        return (includeTerms.map(quoted) + excludeTerms.map { "-\(quoted($0))" }).joined(separator: " ")
    }

    /// A token for exactly `name`, such as `camera:="iPhone 15"`. Tokens can't contain a quote, so a name
    /// that does is searched for by its longest part without one.
    public static func exactToken(_ key: String, _ name: String) -> String? {
        let parts = name.replacingOccurrences(of: "\0", with: "").components(separatedBy: "\"")
        let longest = parts.max { $0.count < $1.count } ?? ""
        guard !longest.isEmpty else { return nil }
        return "\(key):\(parts.count == 1 ? "=" : "")\"\(longest)\""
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
        func addNumber(_ raw: String, to field: WritableKeyPath<ParsedSearchQuery, [NumericFilter]>) -> Bool {
            guard let number = parseNumeric(raw) else { return false }
            query[keyPath: field].append(negated ? .not(number) : number)
            return true
        }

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
            if negated { query.excludeCameras.append(value) }
            else { query.includeCameras.append(value) }
            return true

        case "lens":
            if negated { query.excludeLenses.append(value) }
            else { query.includeLenses.append(value) }
            return true

        case "focal", "mm":
            return addNumber(value.replacingOccurrences(of: "mm", with: "", options: .caseInsensitive), to: \.focalLength)

        case "f", "aperture", "fstop":
            let cleaned = value
                .replacingOccurrences(of: "f/", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "f", with: "", options: .caseInsensitive)
            return addNumber(cleaned, to: \.aperture)

        case "iso":
            return addNumber(value, to: \.iso)

        case "year", "y":
            return addNumber(value, to: \.year)

        case "views", "view":
            return addNumber(value, to: \.views)

        case "faves", "fave", "favorites", "fav":
            return addNumber(value, to: \.faves)

        case "comments", "comment":
            return addNumber(value, to: \.comments)

        case "width", "w":
            return addNumber(value, to: \.width)

        case "height", "h":
            return addNumber(value, to: \.height)

        case "is", "has":
            return applyFlag(value.lowercased(), negated: negated, to: &query)

        default:
            return false
        }
    }

    private static func applyFlag(_ flag: String, negated: Bool, to query: inout ParsedSearchQuery) -> Bool {
        let truth = !negated
        func set<Value: Equatable>(_ field: WritableKeyPath<ParsedSearchQuery, Value?>, _ value: Value) {
            if let existing = query[keyPath: field], existing != value { query.isContradictory = true }
            query[keyPath: field] = value
        }
        func add(_ aspect: Aspect) {
            if negated { query.excludeAspects.append(aspect) }
            else { query.includeAspects.append(aspect) }
        }

        switch flag {
        case "untagged", "no-tags", "notags":
            set(\.hasTags, !truth)
        case "tagged", "tags", "tag":
            set(\.hasTags, truth)
        case "untitled", "no-title", "notitle":
            set(\.hasTitle, !truth)
        case "titled", "title":
            set(\.hasTitle, truth)
        case "no-description", "nodescription", "undescribed":
            set(\.hasDescription, !truth)
        case "description", "desc", "described":
            set(\.hasDescription, truth)
        case "geo", "geotagged", "location":
            set(\.hasGeo, truth)
        case "ungeotagged", "no-geo", "nogeo", "no-location":
            set(\.hasGeo, !truth)
        case "public":
            set(\.isPublic, truth)
        case "private":
            set(\.isPublic, !truth)
        case "friends", "friend":
            set(\.isFriend, truth)
        case "family":
            set(\.isFamily, truth)
        case "video", "videos":
            set(\.media, truth ? .videos : .photos)
        case "photo", "photos":
            set(\.media, truth ? .photos : .videos)
        case "not-in-album", "notinset", "orphan", "unfiled":
            set(\.inAlbum, !truth)
        case "in-album", "inalbum", "filed":
            set(\.inAlbum, truth)
        case "portrait", "vertical":
            add(.portrait)
        case "landscape", "horizontal":
            add(.landscape)
        case "square":
            add(.square)
        case "panorama", "pano":
            add(.panorama)
        case "exif":
            set(\.hasExif, truth)
        case "vision", "analyzed", "ai":
            set(\.hasVision, truth)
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
