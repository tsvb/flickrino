import Foundation

public struct Tally: Identifiable, Sendable, Hashable {
    public var label: String
    public var count: Int
    public var id: String { label }
}

public struct LibraryAnalysis: Sendable {
    public var photoCount = 0
    public var withExif = 0

    public var cameras: [Tally] = []
    public var lenses: [Tally] = []
    public var focalLengths: [Tally] = []
    public var apertures: [Tally] = []
    public var isoValues: [Tally] = []
    public var shutterSpeeds: [Tally] = []
    public var orientations: [Tally] = []

    public var byHour: [Tally] = []
    public var byMonth: [Tally] = []
    public var byYear: [Tally] = []

    public var tags: [Tally] = []
    public var untaggedCount = 0
    public var geotaggedCount = 0
    public var privateCount = 0

    public var totalViews = 0
    public var totalFaves = 0
    public var mostViewed: [Photo] = []
    public var mostFaved: [Photo] = []

    public var medianISO: Int?
    public var dateRange: (earliest: Date, latest: Date)?
}

/// Turns a photo list plus its EXIF into the aggregates the Analyze tab renders.
public enum MetadataAnalyzer {
    private static let makeNoiseTokens: Set<String> = [
        "corporation", "corp", "corp.", "company", "co.", "inc", "inc.", "imaging",
    ]
    /// The EXIF tags `analyze` and `exportCSV` read. Keep in step with `ExtractedExif.extract`.
    public static let exifTags: Set<String> = [
        "Make", "Model",
        "LensModel", "Lens", "LensType", "LensID", "LensSpec",
        "FocalLength", "FocalLengthIn35mmFormat",
        "FNumber", "ApertureValue", "MaxApertureValue",
        "ISO", "ISOSpeedRatings", "ISOSetting", "RecommendedExposureIndex",
        "ExposureTime", "ShutterSpeed", "ShutterSpeedValue",
        "Orientation",
    ]
    private static let iso8601Style = Date.ISO8601FormatStyle()
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    private struct ExtractedExif {
        var make: String = ""
        var model: String = ""
        var lens: String?
        var focalLength: String?
        var aperture: String?
        var iso: String?
        var shutter: String?
        var orientation: String?

        static func extract(from entries: [ExifEntry]) -> ExtractedExif {
            var result = ExtractedExif()
            var seenMake = false
            var seenModel = false
            var lensRank = Int.max
            var focalRank = Int.max
            var apertureRank = Int.max
            var isoRank = Int.max
            var shutterRank = Int.max

            for entry in entries {
                switch entry.tag {
                case "Make":
                    if !seenMake {
                        seenMake = true
                        result.make = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    }
                case "Model":
                    if !seenModel {
                        seenModel = true
                        result.model = entry.displayValue.trimmingCharacters(in: .whitespaces)
                    }
                case "LensModel":
                    if lensRank > 0 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.lens = v; lensRank = 0 }
                    }
                case "Lens":
                    if lensRank > 1 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.lens = v; lensRank = 1 }
                    }
                case "LensType":
                    if lensRank > 2 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.lens = v; lensRank = 2 }
                    }
                case "LensID":
                    if lensRank > 3 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.lens = v; lensRank = 3 }
                    }
                case "LensSpec":
                    if lensRank > 4 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.lens = v; lensRank = 4 }
                    }
                case "FocalLength":
                    if focalRank > 0 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.focalLength = v; focalRank = 0 }
                    }
                case "FocalLengthIn35mmFormat":
                    if focalRank > 1 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.focalLength = v; focalRank = 1 }
                    }
                case "FNumber":
                    if apertureRank > 0 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.aperture = v; apertureRank = 0 }
                    }
                case "ApertureValue":
                    if apertureRank > 1 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.aperture = v; apertureRank = 1 }
                    }
                case "MaxApertureValue":
                    if apertureRank > 2 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.aperture = v; apertureRank = 2 }
                    }
                case "ISO":
                    if isoRank > 0 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.iso = v; isoRank = 0 }
                    }
                case "ISOSpeedRatings":
                    if isoRank > 1 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.iso = v; isoRank = 1 }
                    }
                case "ISOSetting":
                    if isoRank > 2 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.iso = v; isoRank = 2 }
                    }
                case "RecommendedExposureIndex":
                    if isoRank > 3 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.iso = v; isoRank = 3 }
                    }
                case "ExposureTime":
                    if shutterRank > 0 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.shutter = v; shutterRank = 0 }
                    }
                case "ShutterSpeed":
                    if shutterRank > 1 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.shutter = v; shutterRank = 1 }
                    }
                case "ShutterSpeedValue":
                    if shutterRank > 2 {
                        let v = entry.displayValue.trimmingCharacters(in: .whitespaces)
                        if !v.isEmpty { result.shutter = v; shutterRank = 2 }
                    }
                case "Orientation":
                    if result.orientation == nil {
                        result.orientation = entry.displayValue
                    }
                default:
                    break
                }
            }
            return result
        }
    }

    /// Remembers formatted values: a library has a handful of distinct apertures and focal lengths,
    /// and `String(format:)` for every photo dominated the whole analysis.
    private struct FormatCache {
        private var values: [String: String] = [:]
        private let format: (String) -> String

        init(_ format: @escaping (String) -> String) { self.format = format }

        mutating func callAsFunction(_ raw: String) -> String {
            if let known = values[raw] { return known }
            let formatted = format(raw)
            values[raw] = formatted
            return formatted
        }
    }

    private static func insertTop(
        _ list: inout [Photo],
        photo: Photo,
        limit: Int,
        score: (Photo) -> Int
    ) {
        let val = score(photo)
        if list.count == limit, val <= score(list[limit - 1]) {
            return
        }
        var idx = list.count
        while idx > 0 && val > score(list[idx - 1]) {
            idx -= 1
        }
        if list.count == limit {
            list.removeLast()
        }
        list.insert(photo, at: idx)
    }

    public static func analyze(photos: [Photo], exif: [String: [ExifEntry]]) -> LibraryAnalysis {
        var analysis = LibraryAnalysis()
        analysis.photoCount = photos.count

        var cameras: [String: Int] = [:]
        var lenses: [String: Int] = [:]
        var focal: [String: Int] = [:]
        var apertures: [String: Int] = [:]
        var isos: [String: Int] = [:]
        var shutters: [String: Int] = [:]
        var orientations: [String: Int] = [:]
        var hours: [Int: Int] = [:]
        var months: [Int: Int] = [:]
        var years: [Int: Int] = [:]
        var tags: [String: Int] = [:]
        var isoNumbers: [Int] = []
        var focalLabel = FormatCache(normalizeFocalLength)
        var apertureLabel = FormatCache(normalizeAperture)

        var topViewed: [Photo] = []
        topViewed.reserveCapacity(12)
        var topFaved: [Photo] = []
        topFaved.reserveCapacity(12)
        var earliestDate: Date?
        var latestDate: Date?

        var calendar = Photo.gmtCalendar
        // Without a locale, months are named "M01".
        calendar.locale = posixLocale

        for photo in photos {
            analysis.totalViews += photo.views
            analysis.totalFaves += photo.faves
            if photo.hasLocation { analysis.geotaggedCount += 1 }
            if !photo.isPublic { analysis.privateCount += 1 }
            if photo.tags.isEmpty { analysis.untaggedCount += 1 }
            for tag in photo.tags { tags[tag, default: 0] += 1 }

            insertTop(&topViewed, photo: photo, limit: 12, score: \.views)
            insertTop(&topFaved, photo: photo, limit: 12, score: \.faves)

            if let taken = photo.dateTaken {
                let comps = calendar.dateComponents([.year, .month, .hour], from: taken)
                // A date known only to the month or year reads as midnight on its first day.
                if photo.dateTakenGranularity == 0, let h = comps.hour { hours[h, default: 0] += 1 }
                if photo.dateTakenGranularity <= 4, let m = comps.month { months[m, default: 0] += 1 }
                if let y = comps.year { years[y, default: 0] += 1 }
                if earliestDate == nil || taken < earliestDate! { earliestDate = taken }
                if latestDate == nil || taken > latestDate! { latestDate = taken }
            }

            if let entries = exif[photo.id], !entries.isEmpty {
                analysis.withExif += 1
                let fields = ExtractedExif.extract(from: entries)

                if !fields.model.isEmpty {
                    cameras[cameraName(make: fields.make, model: fields.model), default: 0] += 1
                }
                if let lens = fields.lens {
                    lenses[lens, default: 0] += 1
                }
                if let value = fields.focalLength {
                    focal[focalLabel(value), default: 0] += 1
                }
                if let value = fields.aperture {
                    apertures[apertureLabel(value), default: 0] += 1
                }
                if let value = fields.iso,
                   let number = parsePositiveInt(from: value) {
                    isos["ISO \(number)", default: 0] += 1
                    isoNumbers.append(number)
                }
                if let value = fields.shutter {
                    shutters[value, default: 0] += 1
                }
                if let value = fields.orientation {
                    orientations[value, default: 0] += 1
                }
            }
        }

        analysis.cameras = top(cameras)
        analysis.lenses = top(lenses)
        analysis.focalLengths = top(focal, limit: 12, sortNumerically: true)
        analysis.apertures = top(apertures, limit: 12, sortNumerically: true)
        analysis.isoValues = top(isos, limit: 12, sortNumerically: true)
        analysis.shutterSpeeds = top(shutters, limit: 12, sortNumerically: true)
        analysis.orientations = top(orientations)
        analysis.tags = top(tags, limit: 40)

        analysis.byHour = (0..<24).map { Tally(label: String(format: "%02d:00", locale: posixLocale, $0), count: hours[$0] ?? 0) }
        let monthNames = calendar.shortMonthSymbols
        analysis.byMonth = (1...12).map { Tally(label: monthNames[$0 - 1], count: months[$0] ?? 0) }
        analysis.byYear = years.keys.sorted().map { Tally(label: String($0), count: years[$0] ?? 0) }

        analysis.mostViewed = topViewed
        analysis.mostFaved = topFaved

        if !isoNumbers.isEmpty {
            isoNumbers.sort()
            analysis.medianISO = isoNumbers[isoNumbers.count / 2]
        }

        if let earliest = earliestDate, let latest = latestDate {
            analysis.dateRange = (earliest, latest)
        }
        return analysis
    }

    private static func parsePositiveInt(from raw: String) -> Int? {
        var value = 0
        var sawDigit = false
        for byte in raw.utf8 where byte >= 48 && byte <= 57 {
            let digit = Int(byte - 48)
            let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (sum, overflow2) = mul.addingReportingOverflow(digit)
            guard !overflow1 && !overflow2 else { return nil }
            value = sum
            sawDigit = true
        }
        return sawDigit ? value : nil
    }

    /// Joins make and model without repeating the brand.
    ///
    /// EXIF is wildly inconsistent here: Nikon writes "NIKON CORPORATION" + "NIKON Z 7",
    /// where the naive join reads as "NIKON CORPORATION NIKON Z 7", while Sony writes
    /// "SONY" + "ILCE-7M3", where the make is genuinely needed.
    static func cameraName(make: String, model: String) -> String {
        guard !make.isEmpty else { return model }

        let brand = make.split(separator: " ").first.map(String.init) ?? make
        if model.lowercased().hasPrefix(brand.lowercased()) { return model }

        let trimmedMake = make
            .split(separator: " ")
            .filter { !makeNoiseTokens.contains($0.lowercased()) }
            .joined(separator: " ")
        let prefix = trimmedMake.isEmpty ? make : trimmedMake
        return "\(prefix) \(model)"
    }

    /// EXIF focal lengths arrive as "35", "35.0 mm", or the rational "350/10".
    static func normalizeFocalLength(_ raw: String) -> String {
        if let mm = numericValue(raw), mm.isFinite {
            if mm == mm.rounded(), let intVal = NumericGuards.safeInt(mm) {
                return "\(intVal)mm"
            }
            return String(format: "%.1fmm", locale: posixLocale, mm)
        }
        return raw
    }

    static func normalizeAperture(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "f/", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "f", with: "", options: .caseInsensitive)
        if let value = numericValue(stripped), value.isFinite {
            if value == value.rounded(), let intVal = NumericGuards.safeInt(value) {
                return "f/\(intVal)"
            }
            return String(format: "f/%.1f", locale: posixLocale, value)
        }
        return raw
    }

    /// Extracts a numeric value from raw EXIF or formatted labels (`"350/10"`, `"85.0 mm"`, `"f/2.8"`, `"ISO 400"`).
    static func numericValue(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.contains("/") {
            let parts = trimmed.split(separator: "/")
            if parts.count == 2,
               let numerator = Double(parts[0].trimmingCharacters(in: .whitespaces)),
               let denominator = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                guard numerator.isFinite, denominator.isFinite, denominator != 0 else { return nil }
                let quotient = numerator / denominator
                return quotient.isFinite ? quotient : nil
            }
        }
        guard let start = trimmed.firstIndex(where: { $0.isNumber }) else { return nil }
        var sawDecimal = false
        let digits = trimmed[start...].prefix { char in
            if char.isNumber { return true }
            if char == ".", !sawDecimal {
                sawDecimal = true
                return true
            }
            return false
        }
        guard let value = Double(digits), value.isFinite else { return nil }
        return value
    }

    /// Ranks by frequency, then — for scales like ISO, aperture, or focal length — puts the
    /// survivors back in numeric order so the chart reads left to right.
    private static func top(_ counts: [String: Int], limit: Int = 10, sortNumerically: Bool = false) -> [Tally] {
        var entries = counts.map { Tally(label: $0.key, count: $0.value) }
        entries.sort { left, right in
            left.count == right.count ? left.label < right.label : left.count > right.count
        }
        var ranked = Array(entries.prefix(limit))

        guard sortNumerically else { return ranked }
        ranked.sort { left, right in
            let l = numericValue(left.label) ?? .greatestFiniteMagnitude
            let r = numericValue(right.label) ?? .greatestFiniteMagnitude
            return l == r ? left.label < right.label : l < r
        }
        return ranked
    }

    // MARK: - Export

    /// Applies RFC 4180 quoting. Looks at bytes because Swift treats "\r\n" as one character, which a
    /// search for "\n" or "\r" does not match, and an unquoted line break splits the row.
    private static func csvField(_ value: String) -> String {
        let needsQuotes = value.utf8.contains { byte in
            byte == UInt8(ascii: ",") || byte == UInt8(ascii: "\"")
                || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
        }
        guard needsQuotes else { return value }
        // `.literal`, because a quote followed by a combining mark is otherwise not matched.
        return "\"\(value.replacingOccurrences(of: "\"", with: "\"\"", options: .literal))\""
    }

    /// Neutralizes CSV/spreadsheet formula injection (CWE-1236) for text cells before applying RFC 4180 quoting.
    ///
    /// Compares Unicode scalars, since a combining mark after "=" makes a different character.
    public static func csvTextField(_ value: String) -> String {
        let scalars = value.unicodeScalars
        guard let first = scalars.first else { return "" }
        let isDangerousStart: Bool
        if first == "\t" || first == "\r" {
            isDangerousStart = true
        } else if let lead = scalars.first(where: { !$0.properties.isWhitespace }) {
            isDangerousStart = lead == "=" || lead == "+" || lead == "-" || lead == "@"
        } else {
            isDangerousStart = false
        }
        return csvField(isDangerousStart ? "'" + value : value)
    }

    /// Builds a CSV export of every analyzed photo along with key EXIF columns.
    public static func exportCSV(photos: [Photo], exif: [String: [ExifEntry]]) -> String {
        let header = "id,title,date_taken,date_uploaded,visibility,media,views,faves,comments,width,height,latitude,longitude,camera,lens,focal_length,aperture,iso,shutter_speed,tags"
        var output = String()
        output.reserveCapacity(header.utf8.count + photos.count * 160)
        output.append(header)
        var focalLabel = FormatCache(normalizeFocalLength)
        var apertureLabel = FormatCache(normalizeAperture)

        for photo in photos {
            let fields: ExtractedExif
            if let entries = exif[photo.id], !entries.isEmpty {
                fields = ExtractedExif.extract(from: entries)
            } else {
                fields = ExtractedExif()
            }
            let camera = fields.model.isEmpty ? "" : cameraName(make: fields.make, model: fields.model)
            let lens = fields.lens ?? ""
            let focal = fields.focalLength.map { focalLabel($0) } ?? ""
            let aperture = fields.aperture.map { apertureLabel($0) } ?? ""
            let iso = fields.iso.flatMap(parsePositiveInt(from:)).map(String.init) ?? ""
            let shutter = fields.shutter ?? ""

            output.append("\n")
            output.append(csvTextField(photo.id))
            output.append(",")
            output.append(csvTextField(photo.title))
            output.append(",")
            output.append(csvField(photo.formattedDateTaken ?? ""))
            output.append(",")
            output.append(csvField(photo.dateUploaded.map { iso8601Style.format($0) } ?? ""))
            output.append(",")
            output.append(csvField(photo.visibility.label))
            output.append(",")
            output.append(csvTextField(photo.media))
            output.append(",")
            output.append(String(photo.views))
            output.append(",")
            output.append(String(photo.faves))
            output.append(",")
            output.append(String(photo.comments))
            output.append(",")
            if let w = photo.originalWidth { output.append(String(w)) }
            output.append(",")
            if let h = photo.originalHeight { output.append(String(h)) }
            output.append(",")
            if let lat = photo.latitude, lat.isFinite {
                output.append(String(format: "%.6f", locale: posixLocale, lat))
            }
            output.append(",")
            if let lon = photo.longitude, lon.isFinite {
                output.append(String(format: "%.6f", locale: posixLocale, lon))
            }
            output.append(",")
            output.append(csvTextField(camera))
            output.append(",")
            output.append(csvTextField(lens))
            output.append(",")
            output.append(csvTextField(focal))
            output.append(",")
            output.append(csvTextField(aperture))
            output.append(",")
            output.append(iso)
            output.append(",")
            output.append(csvTextField(shutter))
            output.append(",")
            output.append(csvTextField(photo.tags.joined(separator: "; ")))
        }
        return output
    }

    /// Encodes the aggregated `LibraryAnalysis` summary as pretty-printed JSON.
    public static func exportSummaryJSON(_ analysis: LibraryAnalysis) throws -> Data {
        struct ExportSummary: Encodable {
            struct Item: Encodable { let label: String; let count: Int }
            let photoCount: Int
            let withExif: Int
            let totalViews: Int
            let totalFaves: Int
            let untaggedCount: Int
            let geotaggedCount: Int
            let privateCount: Int
            let medianISO: Int?
            let cameras: [Item]
            let lenses: [Item]
            let focalLengths: [Item]
            let apertures: [Item]
            let isoValues: [Item]
            let shutterSpeeds: [Item]
            let orientations: [Item]
            let byYear: [Item]
            let byMonth: [Item]
            let byHour: [Item]
            let topTags: [Item]
        }

        let wrap: ([Tally]) -> [ExportSummary.Item] = { $0.map { .init(label: $0.label, count: $0.count) } }
        let payload = ExportSummary(
            photoCount: analysis.photoCount,
            withExif: analysis.withExif,
            totalViews: analysis.totalViews,
            totalFaves: analysis.totalFaves,
            untaggedCount: analysis.untaggedCount,
            geotaggedCount: analysis.geotaggedCount,
            privateCount: analysis.privateCount,
            medianISO: analysis.medianISO,
            cameras: wrap(analysis.cameras),
            lenses: wrap(analysis.lenses),
            focalLengths: wrap(analysis.focalLengths),
            apertures: wrap(analysis.apertures),
            isoValues: wrap(analysis.isoValues),
            shutterSpeeds: wrap(analysis.shutterSpeeds),
            orientations: wrap(analysis.orientations),
            byYear: wrap(analysis.byYear),
            byMonth: wrap(analysis.byMonth),
            byHour: wrap(analysis.byHour),
            topTags: wrap(analysis.tags)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }
}
