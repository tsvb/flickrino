import Foundation

/// Pure value type representing a WGS-84 geographic coordinate (no MapKit import needed in FlickrKit).
public struct GeoCoordinate: Equatable, Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Visible map viewport or bounding box represented by center and angular span.
public struct GeoRegion: Equatable, Sendable {
    public var center: GeoCoordinate
    public var latitudeDelta: Double
    public var longitudeDelta: Double

    public init(center: GeoCoordinate, latitudeDelta: Double, longitudeDelta: Double) {
        self.center = center
        self.latitudeDelta = max(0.0001, latitudeDelta)
        self.longitudeDelta = max(0.0001, longitudeDelta)
    }

    public static let world = GeoRegion(
        center: GeoCoordinate(latitude: 20, longitude: 0),
        latitudeDelta: 120,
        longitudeDelta: 180
    )
}

/// Either a single pinned photo or a spatial cluster of nearby photos on the Places map.
public struct PhotoMapCluster: Identifiable, Equatable, Sendable {
    public var id: String
    public var coordinate: GeoCoordinate
    public var photos: [Photo]

    public var isCluster: Bool { photos.count > 1 }
    public var representativePhoto: Photo { photos[0] }

    public init(id: String, coordinate: GeoCoordinate, photos: [Photo]) {
        self.id = id
        self.coordinate = coordinate
        self.photos = photos
    }

    /// Bounding region enclosing every photo in this cluster with comfortable framing padding.
    public var boundingRegion: GeoRegion {
        PhotoMapClusterer.fitRegion(for: photos)
            ?? GeoRegion(center: coordinate, latitudeDelta: 0.02, longitudeDelta: 0.02)
    }
}

/// Fast, deterministic zoom-aware spatial grid clusterer for plotting thousands of SQLite
/// geotagged photos smoothly on a native MapKit view.
public enum PhotoMapClusterer {
    private struct CellKey: Hashable {
        let latBucket: Int
        let lonBucket: Int
    }

    /// Clusters `photos` visible within `visibleRegion` (plus an overscan margin) into spatial cells.
    public static func cluster(
        photos: [Photo],
        visibleRegion: GeoRegion,
        gridColumns: Int = 12,
        gridRows: Int = 9
    ) -> [PhotoMapCluster] {
        let cols = max(2, gridColumns)
        let rows = max(2, gridRows)

        let latDelta = max(0.0002, visibleRegion.latitudeDelta)
        let lonDelta = max(0.0002, visibleRegion.longitudeDelta)

        // When zoomed in to street level (~80m), shrink cell size so distinct photos separate,
        // while keeping truly co-located shots (~10m) grouped cleanly.
        let cellLat = max(0.00012, latDelta / Double(rows))
        let cellLon = max(0.00012, lonDelta / Double(cols))

        // Overscan the viewport slightly so pins don't pop in/out abruptly along the map edges.
        let halfLat = latDelta * 0.75
        let halfLon = lonDelta * 0.75
        let minLat = max(-90.0, visibleRegion.center.latitude - halfLat)
        let maxLat = min(90.0, visibleRegion.center.latitude + halfLat)
        let wrapsLongitude = lonDelta >= 170.0
        let minLon = visibleRegion.center.longitude - halfLon
        let maxLon = visibleRegion.center.longitude + halfLon

        var buckets: [CellKey: [Photo]] = [:]
        buckets.reserveCapacity(cols * rows)

        for photo in photos {
            guard let lat = photo.latitude, let lon = photo.longitude else { continue }
            guard lat >= minLat && lat <= maxLat else { continue }
            if !wrapsLongitude {
                // Handle antimeridian wrap when center +/- halfLon crosses +-180.
                let inRange: Bool
                if minLon < -180 {
                    inRange = lon <= maxLon || lon >= (minLon + 360)
                } else if maxLon > 180 {
                    inRange = lon >= minLon || lon <= (maxLon - 360)
                } else {
                    inRange = lon >= minLon && lon <= maxLon
                }
                guard inRange else { continue }
            }

            let key = CellKey(
                latBucket: Int(floor((lat + 90.0) / cellLat)),
                lonBucket: Int(floor((lon + 180.0) / cellLon))
            )
            buckets[key, default: []].append(photo)
        }

        var clusters: [PhotoMapCluster] = []
        clusters.reserveCapacity(buckets.count)

        for (_, bucketPhotos) in buckets {
            guard !bucketPhotos.isEmpty else { continue }
            let sorted = bucketPhotos.sorted { lhs, rhs in
                let lDate = lhs.dateTaken ?? lhs.dateUploaded ?? .distantPast
                let rDate = rhs.dateTaken ?? rhs.dateUploaded ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.id < rhs.id
            }

            if sorted.count == 1, let only = sorted.first,
               let lat = only.latitude, let lon = only.longitude {
                clusters.append(PhotoMapCluster(
                    id: "photo-\(only.id)",
                    coordinate: GeoCoordinate(latitude: lat, longitude: lon),
                    photos: sorted
                ))
            } else {
                var sumLat = 0.0
                var sumLon = 0.0
                var count = 0.0
                for p in sorted {
                    if let lat = p.latitude, let lon = p.longitude {
                        sumLat += lat
                        sumLon += lon
                        count += 1
                    }
                }
                let center = GeoCoordinate(
                    latitude: sumLat / max(1, count),
                    longitude: sumLon / max(1, count)
                )
                let repID = sorted[0].id
                clusters.append(PhotoMapCluster(
                    id: "cluster-\(repID)-\(sorted.count)",
                    coordinate: center,
                    photos: sorted
                ))
            }
        }

        // Deterministic ordering avoids SwiftUI annotation flicker during pan/zoom.
        clusters.sort { $0.id < $1.id }
        return clusters
    }

    /// Computes a padded bounding region enclosing all geotagged photos in `photos`.
    public static func fitRegion(for photos: [Photo]) -> GeoRegion? {
        var minLat = Double.greatestFiniteMagnitude
        var maxLat = -Double.greatestFiniteMagnitude
        var minLon = Double.greatestFiniteMagnitude
        var maxLon = -Double.greatestFiniteMagnitude
        var found = false

        for photo in photos {
            guard let lat = photo.latitude, let lon = photo.longitude else { continue }
            minLat = min(minLat, lat)
            maxLat = max(maxLat, lat)
            minLon = min(minLon, lon)
            maxLon = max(maxLon, lon)
            found = true
        }

        guard found else { return nil }

        let center = GeoCoordinate(
            latitude: (minLat + maxLat) / 2.0,
            longitude: (minLon + maxLon) / 2.0
        )
        let latSpan = max(0.015, min(160.0, (maxLat - minLat) * 1.35))
        let lonSpan = max(0.015, min(340.0, (maxLon - minLon) * 1.35))
        return GeoRegion(center: center, latitudeDelta: latSpan, longitudeDelta: lonSpan)
    }
}
