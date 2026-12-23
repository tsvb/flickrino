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

/// Transfers non-Sendable Apple framework cancellable handles (`MKLocalSearch`, `CLGeocoder`)
/// exclusively for cancellation inside `withTaskCancellationHandler`.
private final class CancellableHandle<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Searches real-world places, cities, landmarks, and addresses using native macOS `MKLocalSearch`.
enum PlaceSearchService {
    @MainActor
    static func search(query: String, region: MKCoordinateRegion? = nil) async -> [PlaceSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return [] }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        if let region {
            request.region = region
        }

        let searchHandle = CancellableHandle(MKLocalSearch(request: request))
        let response: MKLocalSearch.Response
        do {
            response = try await withTaskCancellationHandler {
                try await searchHandle.value.start()
            } onCancel: {
                Task { @MainActor in
                    searchHandle.value.cancel()
                }
            }
        } catch {
            return []
        }

        guard !Task.isCancelled else { return [] }

        return response.mapItems.prefix(10).compactMap { item -> PlaceSearchResult? in
            let placemark = item.placemark
            let coord = placemark.coordinate
            guard CLLocationCoordinate2DIsValid(coord),
                  NumericGuards.isValidCoordinate(latitude: coord.latitude, longitude: coord.longitude) else {
                return nil
            }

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

/// Rate-limit-friendly reverse geocoder backed by Apple's `CLGeocoder` with ~1 km spatial cell
/// deduplication, reentrancy-safe slot reservation, exponential backoff, and bounded LRU caching.
actor PlaceGeocoder {
    private struct QuantizedCell: Sendable {
        let key: String
        let latBucket: Int
        let lonBucket: Int

        var centerLatitude: Double { Double(latBucket) / 100.0 }
        var centerLongitude: Double { Double(lonBucket) / 100.0 }
    }

    private struct CacheEntry {
        var info: PlaceInfo
        var lastUsed: UInt64
    }

    private let baseInterval: Duration = .milliseconds(1_250)
    private let maxInterval: Duration = .seconds(60)
    private let maxCacheEntries = 5_000

    private var cellCache: [String: CacheEntry] = [:]
    private var accessTick: UInt64 = 0
    private var nextAllowedAt: ContinuousClock.Instant = .now
    private var currentInterval: Duration = .milliseconds(1_250)
    private var inFlight: [String: Task<PlaceInfo?, Never>] = [:]
    private var inFlightTokens: [String: UUID] = [:]
    private var inFlightWaiters: [String: [UUID: CheckedContinuation<PlaceInfo?, Never>]] = [:]

    private static func quantizedCell(latitude: Double, longitude: Double) -> QuantizedCell? {
        guard NumericGuards.isValidCoordinate(latitude: latitude, longitude: longitude),
              let latBucket = NumericGuards.safeInt((latitude * 100.0).rounded()),
              let lonBucket = NumericGuards.safeInt((longitude * 100.0).rounded()) else {
            return nil
        }
        return QuantizedCell(
            key: "\(latBucket),\(lonBucket)",
            latBucket: latBucket,
            lonBucket: lonBucket
        )
    }

    /// Quantizes coordinates to ~0.01° (~1.1 km) so hundreds of photos from the same city/shoot
    /// share a single `CLGeocoder` lookup.
    static func cellKey(latitude: Double, longitude: Double) -> String {
        quantizedCell(latitude: latitude, longitude: longitude)?.key ?? "invalid"
    }

    func cached(latitude: Double, longitude: Double) -> PlaceInfo? {
        guard let cell = Self.quantizedCell(latitude: latitude, longitude: longitude) else { return nil }
        return lookupCache(forKey: cell.key)
    }

    func seedCache(latitude: Double, longitude: Double, info: PlaceInfo) {
        guard !info.isEmpty,
              let cell = Self.quantizedCell(latitude: latitude, longitude: longitude) else { return }
        storeCache(info, forKey: cell.key)
    }

    func reverseGeocode(latitude: Double, longitude: Double) async -> PlaceInfo? {
        guard let cell = Self.quantizedCell(latitude: latitude, longitude: longitude) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        if let hit = lookupCache(forKey: cell.key) {
            return hit
        }

        let waiterID = UUID()
        let token = inFlightTokens[cell.key] ?? UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                if self.inFlight[cell.key] != nil {
                    self.inFlightWaiters[cell.key, default: [:]][waiterID] = continuation
                    return
                }
                self.inFlightTokens[cell.key] = token
                self.inFlightWaiters[cell.key] = [waiterID: continuation]
                self.inFlight[cell.key] = Task<PlaceInfo?, Never> {
                    let info = await self.performReverseGeocode(cell: cell)
                    self.completeInFlight(key: cell.key, token: token, result: info)
                    return info
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: cell.key, token: token, waiterID: waiterID) }
        }
    }

    private func lookupCache(forKey key: String) -> PlaceInfo? {
        guard var entry = cellCache[key] else { return nil }
        accessTick &+= 1
        entry.lastUsed = accessTick
        cellCache[key] = entry
        return entry.info
    }

    private func storeCache(_ info: PlaceInfo, forKey key: String) {
        accessTick &+= 1
        cellCache[key] = CacheEntry(info: info, lastUsed: accessTick)
        if cellCache.count > maxCacheEntries {
            let targetCount = Int(Double(maxCacheEntries) * 0.9)
            let removeCount = cellCache.count - targetCount
            if removeCount > 0 {
                let oldestKeys = cellCache
                    .sorted { $0.value.lastUsed < $1.value.lastUsed }
                    .prefix(removeCount)
                    .map(\.key)
                for oldKey in oldestKeys {
                    cellCache.removeValue(forKey: oldKey)
                }
            }
        }
    }

    private func reserveNetworkSlot() -> ContinuousClock.Instant {
        let now = ContinuousClock.now
        let slot = max(now, nextAllowedAt)
        nextAllowedAt = slot + currentInterval
        return slot
    }

    private func cancelWaiter(key: String, token: UUID, waiterID: UUID) {
        guard inFlightTokens[key] == token else { return }
        let removed = inFlightWaiters[key]?.removeValue(forKey: waiterID)
        if inFlightWaiters[key]?.isEmpty ?? true {
            let task = inFlight.removeValue(forKey: key)
            inFlightTokens.removeValue(forKey: key)
            inFlightWaiters.removeValue(forKey: key)
            task?.cancel()
        }
        removed?.resume(returning: nil)
    }

    private func completeInFlight(key: String, token: UUID, result: PlaceInfo?) {
        guard inFlightTokens[key] == token else { return }
        inFlight.removeValue(forKey: key)
        inFlightTokens.removeValue(forKey: key)
        let waiters = inFlightWaiters.removeValue(forKey: key) ?? [:]
        for continuation in waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func performReverseGeocode(cell: QuantizedCell) async -> PlaceInfo? {
        if let hit = lookupCache(forKey: cell.key) {
            return hit
        }

        // Reserve our slot BEFORE suspending so concurrent callers cannot bypass rate limiting
        // across actor reentrancy boundaries.
        let slot = reserveNetworkSlot()
        let now = ContinuousClock.now
        if slot > now {
            try? await Task.sleep(until: slot, clock: .continuous)
        }
        guard !Task.isCancelled else { return nil }

        // Re-check cache in case seedCache populated this cell while we waited.
        if let hit = lookupCache(forKey: cell.key) {
            return hit
        }

        do {
            // Send quantized cell-center coordinates (~1.1 km) instead of pinpoint 6-decimal GPS.
            let info = try await Self.fetchPlacemark(
                latitude: cell.centerLatitude,
                longitude: cell.centerLongitude
            )
            currentInterval = baseInterval
            if let info, !info.isEmpty {
                storeCache(info, forKey: cell.key)
                return info
            }
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            if let clError = error as? CLError, clError.code == .network {
                let doubled = currentInterval * 2
                currentInterval = doubled > maxInterval ? maxInterval : doubled
                let backoffDeadline = ContinuousClock.now + currentInterval
                if backoffDeadline > nextAllowedAt {
                    nextAllowedAt = backoffDeadline
                }
            }
            return nil
        }
    }

    private nonisolated static func fetchPlacemark(latitude: Double, longitude: Double) async throws -> PlaceInfo? {
        let location = CLLocation(latitude: latitude, longitude: longitude)
        let geocoderHandle = CancellableHandle(CLGeocoder())
        let placemarks = try await withTaskCancellationHandler {
            try await geocoderHandle.value.reverseGeocodeLocation(location)
        } onCancel: {
            geocoderHandle.value.cancelGeocode()
        }
        guard let placemark = placemarks.first else { return nil }
        let info = PlaceInfo(
            name: placemark.name ?? placemark.areasOfInterest?.first ?? "",
            city: placemark.locality ?? placemark.subAdministrativeArea ?? "",
            region: placemark.administrativeArea ?? "",
            country: placemark.country ?? ""
        )
        return info.isEmpty ? nil : info
    }
}
