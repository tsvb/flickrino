import CoreLocation
import FlickrKit
import Foundation
import MapKit

/// A single place search match returned by `MKLocalSearch`.
struct PlaceSearchResult: Identifiable, Hashable, Sendable {
    let id = UUID()
    var name: String
    var subtitle: String
    var coordinate: GeoCoordinate
    var placeInfo: PlaceInfo
}

/// Searches real-world places, cities, landmarks, and addresses using native macOS `MKLocalSearch`.
enum PlaceSearchService {
    @MainActor
    static func search(query: String, region: MKCoordinateRegion? = nil) async -> [PlaceSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        if let region {
            request.region = region
        }

        let search = MKLocalSearch(request: request)
        guard let response = try? await search.start() else { return [] }

        return response.mapItems.prefix(10).compactMap { item -> PlaceSearchResult? in
            let placemark = item.placemark
            let coord = placemark.coordinate
            guard CLLocationCoordinate2DIsValid(coord) else { return nil }

            let name = item.name ?? placemark.name ?? placemark.locality ?? trimmed
            let city = placemark.locality ?? placemark.subAdministrativeArea ?? ""
            let adminRegion = placemark.administrativeArea ?? ""
            let country = placemark.country ?? ""

            var subtitleParts: [String] = []
            if !city.isEmpty && city.caseInsensitiveCompare(name) != .orderedSame {
                subtitleParts.append(city)
            }
            if !adminRegion.isEmpty && adminRegion.caseInsensitiveCompare(city) != .orderedSame {
                subtitleParts.append(adminRegion)
            }
            if !country.isEmpty && country.caseInsensitiveCompare(name) != .orderedSame {
                subtitleParts.append(country)
            }

            let info = PlaceInfo(
                name: name,
                city: city,
                region: adminRegion,
                country: country
            )

            return PlaceSearchResult(
                name: name,
                subtitle: subtitleParts.joined(separator: ", "),
                coordinate: GeoCoordinate(latitude: coord.latitude, longitude: coord.longitude),
                placeInfo: info
            )
        }
    }
}

/// Rate-limit-friendly reverse geocoder backed by Apple's `CLGeocoder` with ~1 km spatial cell deduplication.
actor PlaceGeocoder {
    private var cellCache: [String: PlaceInfo] = [:]
    private var lastNetworkCallAt: Date = .distantPast
    private let minIntervalSeconds: TimeInterval = 1.25

    /// Quantizes coordinates to ~0.01° (~1.1 km) so hundreds of photos from the same city/shoot
    /// share a single `CLGeocoder` lookup.
    static func cellKey(latitude: Double, longitude: Double) -> String {
        let latBucket = Int((latitude * 100.0).rounded())
        let lonBucket = Int((longitude * 100.0).rounded())
        return "\(latBucket),\(lonBucket)"
    }

    func cached(latitude: Double, longitude: Double) -> PlaceInfo? {
        cellCache[Self.cellKey(latitude: latitude, longitude: longitude)]
    }

    func seedCache(latitude: Double, longitude: Double, info: PlaceInfo) {
        guard !info.isEmpty else { return }
        cellCache[Self.cellKey(latitude: latitude, longitude: longitude)] = info
    }

    func reverseGeocode(latitude: Double, longitude: Double) async -> PlaceInfo? {
        let key = Self.cellKey(latitude: latitude, longitude: longitude)
        if let hit = cellCache[key] {
            return hit
        }

        // Polite spacing to stay well within CoreLocation's per-minute throttle.
        let elapsed = Date().timeIntervalSince(lastNetworkCallAt)
        if elapsed < minIntervalSeconds {
            let waitMs = Int(((minIntervalSeconds - elapsed) * 1000).rounded(.up))
            try? await Task.sleep(for: .milliseconds(max(10, waitMs)))
        }
        guard !Task.isCancelled else { return nil }

        lastNetworkCallAt = Date()
        let location = CLLocation(latitude: latitude, longitude: longitude)
        let geocoder = CLGeocoder()

        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location)
            guard let placemark = placemarks.first else { return nil }
            let info = PlaceInfo(
                name: placemark.name ?? placemark.areasOfInterest?.first ?? "",
                city: placemark.locality ?? placemark.subAdministrativeArea ?? "",
                region: placemark.administrativeArea ?? "",
                country: placemark.country ?? ""
            )
            if !info.isEmpty {
                cellCache[key] = info
                return info
            }
            return nil
        } catch {
            // Back off gently on transient network/throttle errors without poisoning the cache.
            return nil
        }
    }
}
