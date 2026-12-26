import Foundation

/// A user-saved search and filter preset pinned to the sidebar's Smart Views section.
public struct SavedSmartView: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var icon: String
    public var filter: PhotoFilter
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        icon: String = "bookmark",
        filter: PhotoFilter,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.filter = filter
        self.createdAt = createdAt
    }

    /// Curated SF Symbols offered when creating or editing a custom Smart View.
    public static let availableIcons: [String] = [
        "bookmark",
        "magnifyingglass",
        "camera",
        "tag",
        "star",
        "heart",
        "sparkles",
        "calendar",
        "map",
        "film",
        "lock",
        "bolt",
        "sun.max",
        "moon.stars",
        "folder",
        "tray",
    ]

    /// Merges this saved Smart View's criteria with any additional live filter/search in the UI.
    public func applying(to overlay: PhotoFilter) -> PhotoFilter {
        filter.merged(with: overlay)
    }

    /// Concise human-readable description of the saved query and facets.
    public var summary: String {
        var parts: [String] = []
        let trimmedText = filter.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            parts.append(trimmedText)
        }
        for group in filter.tagGroups {
            let joiner = group.mode == .all ? " & " : ", "
            parts.append("tags: \(group.tags.joined(separator: joiner))")
        }
        if filter.takenFrom != nil || filter.takenTo != nil {
            parts.append("capture date")
        }
        if filter.uploadedFrom != nil || filter.uploadedTo != nil {
            parts.append("upload date")
        }
        if filter.media != .all {
            parts.append(filter.media.label)
        }
        if filter.geo != .any {
            parts.append(filter.geo.label)
        }
        if filter.privacy != .any {
            parts.append(filter.privacy.label)
        }
        if let sort = filter.sort {
            parts.append(sort.shortLabel)
        }
        return parts.isEmpty ? "All photos" : parts.joined(separator: " · ")
    }

    /// Picks a clean default name when saving the active search/filter as a Smart View.
    public static func suggestedName(for filter: PhotoFilter) -> String {
        let trimmedText = filter.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            let compact = trimmedText.count > 36
                ? String(trimmedText.prefix(35)) + "…"
                : trimmedText
            return compact
        }
        if !filter.tags.isEmpty {
            let joined = filter.tags.prefix(3).joined(separator: ", ")
            return "Tags: \(joined)"
        }
        var labels: [String] = []
        if filter.media != .all { labels.append(filter.media.label) }
        if filter.geo != .any { labels.append(filter.geo.label) }
        if filter.privacy != .any { labels.append(filter.privacy.label) }
        if filter.takenFrom != nil || filter.takenTo != nil { labels.append("Date Range") }
        if let sort = filter.sort, labels.isEmpty { labels.append(sort.label) }
        return labels.isEmpty ? "Custom Smart View" : labels.joined(separator: " · ")
    }

    /// Picks a matching SF Symbol based on the filter contents.
    public static func suggestedIcon(for filter: PhotoFilter) -> String {
        let parsed = ParsedSearchQuery.parse(filter.text)
        if !parsed.includeCameras.isEmpty || !parsed.includeLenses.isEmpty || !parsed.iso.isEmpty || !parsed.aperture.isEmpty {
            return "camera"
        }
        if parsed.hasVision == true { return "sparkles" }
        if parsed.hasGeo == true || filter.geo == .tagged
            || !parsed.includePlaces.isEmpty || !parsed.includeCities.isEmpty || !parsed.includeCountries.isEmpty {
            return "map"
        }
        if parsed.media == .videos || filter.media == .videos { return "film" }
        if parsed.isPublic == false || filter.privacy == .privateOnly { return "lock" }
        if !parsed.year.isEmpty || filter.takenFrom != nil || filter.takenTo != nil { return "calendar" }
        if !filter.tags.isEmpty || !parsed.includeTags.isEmpty || parsed.hasTags == false { return "tag" }
        return "bookmark"
    }

    /// Legacy unscoped `UserDefaults` key retained for migration and fallback cleanup.
    public static let legacyDefaultsKey = "flickrino.savedSmartViews.v1"

    /// Produces a sanitized account scope token for a Flickr user ID (NSID).
    public static func accountScope(userID: String) -> String {
        SecureFileIO.sanitizedIdentifier(
            userID.replacingOccurrences(of: "@", with: "_"),
            fallback: "default"
        )
    }

    /// Returns a `UserDefaults` key scoped per Flickr account so Smart Views never leak
    /// across accounts and can be removed cleanly on sign-out.
    public static func defaultsKey(forUserID userID: String?) -> String {
        guard let userID else { return legacyDefaultsKey }
        let trimmed = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return legacyDefaultsKey }
        return "\(legacyDefaultsKey).\(accountScope(userID: trimmed))"
    }
}
