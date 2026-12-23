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

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt

        for photo in photos {
            analysis.totalViews += photo.views
            analysis.totalFaves += photo.faves
            if photo.hasLocation { analysis.geotaggedCount += 1 }
            if !photo.isPublic { analysis.privateCount += 1 }
            if photo.tags.isEmpty { analysis.untaggedCount += 1 }
            for tag in photo.tags { tags[tag, default: 0] += 1 }

            if let taken = photo.dateTaken {
                hours[calendar.component(.hour, from: taken), default: 0] += 1
                months[calendar.component(.month, from: taken), default: 0] += 1
                years[calendar.component(.year, from: taken), default: 0] += 1
            }

            let entries = exif[photo.id] ?? []
            if !entries.isEmpty { analysis.withExif += 1 }
            let lookup = Dictionary(entries.map { ($0.tag, $0) }, uniquingKeysWith: { first, _ in first })

            let make = lookup["Make"]?.displayValue.trimmingCharacters(in: .whitespaces) ?? ""
            let model = lookup["Model"]?.displayValue.trimmingCharacters(in: .whitespaces) ?? ""
            if !model.isEmpty {
                cameras[cameraName(make: make, model: model), default: 0] += 1
            }

            if let lens = firstValue(lookup, ["LensModel", "Lens", "LensType", "LensID", "LensSpec"]) {
                lenses[lens, default: 0] += 1
            }
            if let value = firstValue(lookup, ["FocalLength", "FocalLengthIn35mmFormat"]) {
                focal[normalizeFocalLength(value), default: 0] += 1
            }
            if let value = firstValue(lookup, ["FNumber", "ApertureValue", "MaxApertureValue"]) {
                apertures[normalizeAperture(value), default: 0] += 1
            }
            if let value = firstValue(lookup, ["ISO", "ISOSpeedRatings", "ISOSetting", "RecommendedExposureIndex"]),
               let number = Int(value.filter(\.isNumber)) {
                isos["ISO \(number)", default: 0] += 1
                isoNumbers.append(number)
            }
            if let value = firstValue(lookup, ["ExposureTime", "ShutterSpeed", "ShutterSpeedValue"]) {
                shutters[value, default: 0] += 1
            }
            if let value = lookup["Orientation"]?.displayValue {
                orientations[value, default: 0] += 1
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

        analysis.byHour = (0..<24).map { Tally(label: String(format: "%02d:00", $0), count: hours[$0] ?? 0) }
        let monthNames = calendar.shortMonthSymbols
        analysis.byMonth = (1...12).map { Tally(label: monthNames[$0 - 1], count: months[$0] ?? 0) }
        analysis.byYear = years.keys.sorted().map { Tally(label: String($0), count: years[$0] ?? 0) }

        analysis.mostViewed = Array(photos.sorted { $0.views > $1.views }.prefix(12))
        analysis.mostFaved = Array(photos.sorted { $0.faves > $1.faves }.prefix(12))

        if !isoNumbers.isEmpty {
            let sorted = isoNumbers.sorted()
            analysis.medianISO = sorted[sorted.count / 2]
        }

        let dates = photos.compactMap(\.dateTaken)
        if let earliest = dates.min(), let latest = dates.max() {
            analysis.dateRange = (earliest, latest)
        }
        return analysis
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

        let noise: Set<String> = ["corporation", "corp", "corp.", "company", "co.", "inc", "inc.", "imaging"]
        let trimmedMake = make
            .split(separator: " ")
            .filter { !noise.contains($0.lowercased()) }
            .joined(separator: " ")
        let prefix = trimmedMake.isEmpty ? make : trimmedMake
        return "\(prefix) \(model)"
    }

    private static func firstValue(_ lookup: [String: ExifEntry], _ tags: [String]) -> String? {
        for tag in tags {
            if let value = lookup[tag]?.displayValue.trimmingCharacters(in: .whitespaces), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// EXIF focal lengths arrive as "35", "35.0 mm", or the rational "350/10".
    static func normalizeFocalLength(_ raw: String) -> String {
        if let mm = numericValue(raw) {
            return mm == mm.rounded() ? "\(Int(mm))mm" : String(format: "%.1fmm", mm)
        }
        return raw
    }

    static func normalizeAperture(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "f/", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "f", with: "", options: .caseInsensitive)
        if let value = numericValue(stripped) {
            return value == value.rounded() ? "f/\(Int(value))" : String(format: "f/%.1f", value)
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
               let denominator = Double(parts[1].trimmingCharacters(in: .whitespaces)),
               denominator != 0 {
                return numerator / denominator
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
        return Double(digits)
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

    /// Builds a CSV export of every analyzed photo along with key EXIF columns.
    public static func exportCSV(photos: [Photo], exif: [String: [ExifEntry]]) -> String {
        var lines: [String] = [
            "id,title,date_taken,date_uploaded,visibility,media,views,faves,comments,width,height,latitude,longitude,camera,lens,focal_length,aperture,iso,shutter_speed,tags"
        ]
        lines.reserveCapacity(photos.count + 1)

        func csvField(_ value: String) -> String {
            if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return value
        }

        for photo in photos {
            let entries = exif[photo.id] ?? []
            let lookup = Dictionary(entries.map { ($0.tag, $0) }, uniquingKeysWith: { first, _ in first })
            let make = lookup["Make"]?.displayValue.trimmingCharacters(in: .whitespaces) ?? ""
            let model = lookup["Model"]?.displayValue.trimmingCharacters(in: .whitespaces) ?? ""
            let camera = model.isEmpty ? "" : cameraName(make: make, model: model)
            let lens = firstValue(lookup, ["LensModel", "Lens", "LensType", "LensID", "LensSpec"]) ?? ""
            let focal = firstValue(lookup, ["FocalLength", "FocalLengthIn35mmFormat"]).map(normalizeFocalLength) ?? ""
            let aperture = firstValue(lookup, ["FNumber", "ApertureValue", "MaxApertureValue"]).map(normalizeAperture) ?? ""
            let iso = firstValue(lookup, ["ISO", "ISOSpeedRatings", "ISOSetting", "RecommendedExposureIndex"])
                .flatMap { Int($0.filter(\.isNumber)) }.map(String.init) ?? ""
            let shutter = firstValue(lookup, ["ExposureTime", "ShutterSpeed", "ShutterSpeedValue"]) ?? ""

            let row: [String] = [
                photo.id,
                photo.title,
                photo.formattedDateTaken ?? "",
                photo.dateUploaded?.ISO8601Format() ?? "",
                photo.visibility.label,
                photo.media,
                String(photo.views),
                String(photo.faves),
                String(photo.comments),
                photo.originalWidth.map(String.init) ?? "",
                photo.originalHeight.map(String.init) ?? "",
                photo.latitude.map { String(format: "%.6f", $0) } ?? "",
                photo.longitude.map { String(format: "%.6f", $0) } ?? "",
                camera,
                lens,
                focal,
                aperture,
                iso,
                shutter,
                photo.tags.joined(separator: "; "),
            ]
            lines.append(row.map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\n")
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
