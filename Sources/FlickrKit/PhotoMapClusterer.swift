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
        self.latitudeDelta = latitudeDelta.isFinite ? max(0.0001, latitudeDelta) : 0.0001
        self.longitudeDelta = longitudeDelta.isFinite ? max(0.0001, longitudeDelta) : 0.0001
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

    private struct Bucket {
        var photos: [Photo]
        var sumLat: Double
        var sumLon: Double
        var isOrdered: Bool
        var lastDate: Date
        var lastID: String
        var bestIndex: Int
        var bestDate: Date
        var bestID: String
    }

    @inline(__always)
    private static func sortDate(of photo: Photo) -> Date {
        photo.dateTaken ?? photo.dateUploaded ?? .distantPast
    }

    @inline(__always)
    private static func isBefore(dateA: Date, idA: String, dateB: Date, idB: String) -> Bool {
        if dateA != dateB { return dateA > dateB }
        return idA < idB
    }

    /// Clusters `photos` visible within `visibleRegion` (plus an overscan margin) into spatial cells.
    public static func cluster(
        photos: [Photo],
        visibleRegion: GeoRegion,
        gridColumns: Int = 12,
        gridRows: Int = 9
    ) -> [PhotoMapCluster] {
        let cols = min(256, max(2, gridColumns))
        let rows = min(256, max(2, gridRows))

        let centerLat = visibleRegion.center.latitude.isFinite
            ? max(-90.0, min(90.0, visibleRegion.center.latitude))
            : 0.0
        let centerLon = visibleRegion.center.longitude.isFinite
            ? max(-180.0, min(180.0, visibleRegion.center.longitude))
            : 0.0
        let latDelta = visibleRegion.latitudeDelta.isFinite
            ? max(0.0002, min(180.0, visibleRegion.latitudeDelta))
            : 120.0
        let lonDelta = visibleRegion.longitudeDelta.isFinite
            ? max(0.0002, min(360.0, visibleRegion.longitudeDelta))
            : 180.0

        // When zoomed in to street level (~80m), shrink cell size so distinct photos separate,
        // while keeping truly co-located shots (~10m) grouped cleanly.
        let cellLat = max(0.00012, latDelta / Double(rows))
        let cellLon = max(0.00012, lonDelta / Double(cols))

        // Overscan the viewport slightly so pins don't pop in/out abruptly along the map edges.
        let halfLat = latDelta * 0.75
        let halfLon = lonDelta * 0.75
        let minLat = max(-90.0, centerLat - halfLat)
        let maxLat = min(90.0, centerLat + halfLat)
        let wrapsLongitude = lonDelta >= 170.0
        let minLon = centerLon - halfLon
        let maxLon = centerLon + halfLon

        var buckets: [CellKey: Bucket] = [:]
        buckets.reserveCapacity(min(photos.count, cols * rows))

        for photo in photos {
            guard let lat = photo.latitude,
                  let lon = photo.longitude,
                  NumericGuards.isValidCoordinate(latitude: lat, longitude: lon)
            else { continue }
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
            let pDate = sortDate(of: photo)
            let pID = photo.id

            if let existingIdx = buckets.index(forKey: key) {
                let newIndex = buckets.values[existingIdx].photos.count
                if buckets.values[existingIdx].isOrdered
                    && !isBefore(
                        dateA: buckets.values[existingIdx].lastDate,
                        idA: buckets.values[existingIdx].lastID,
                        dateB: pDate,
                        idB: pID
                    ) {
                    buckets.values[existingIdx].isOrdered = false
                }
                if isBefore(
                    dateA: pDate,
                    idA: pID,
                    dateB: buckets.values[existingIdx].bestDate,
                    idB: buckets.values[existingIdx].bestID
                ) {
                    buckets.values[existingIdx].bestIndex = newIndex
                    buckets.values[existingIdx].bestDate = pDate
                    buckets.values[existingIdx].bestID = pID
                }
                buckets.values[existingIdx].lastDate = pDate
                buckets.values[existingIdx].lastID = pID
                buckets.values[existingIdx].sumLat += lat
                buckets.values[existingIdx].sumLon += lon
                buckets.values[existingIdx].photos.append(photo)
            } else {
                buckets[key] = Bucket(
                    photos: [photo],
                    sumLat: lat,
                    sumLon: lon,
                    isOrdered: true,
                    lastDate: pDate,
                    lastID: pID,
                    bestIndex: 0,
                    bestDate: pDate,
                    bestID: pID
                )
            }
        }

        var clusters: [PhotoMapCluster] = []
        clusters.reserveCapacity(buckets.count)

        for (_, var bucket) in buckets {
            guard !bucket.photos.isEmpty else { continue }

            if bucket.photos.count == 1, let only = bucket.photos.first,
               let lat = only.latitude, let lon = only.longitude {
                clusters.append(PhotoMapCluster(
                    id: "photo-\(only.id)",
                    coordinate: GeoCoordinate(latitude: lat, longitude: lon),
                    photos: bucket.photos
                ))
            } else {
                if !bucket.isOrdered {
                    if bucket.photos.count <= 256 {
                        bucket.photos.sort { lhs, rhs in
                            isBefore(dateA: sortDate(of: lhs), idA: lhs.id, dateB: sortDate(of: rhs), idB: rhs.id)
                        }
                    } else if bucket.bestIndex != 0 {
                        // Avoid O(N log N) re-sort on huge unsorted buckets during pan/zoom while keeping
                        // `representativePhoto` (`photos[0]`) and cluster ID deterministically newest-first.
                        bucket.photos.swapAt(0, bucket.bestIndex)
                    }
                }
                let count = Double(bucket.photos.count)
                let center = GeoCoordinate(
                    latitude: bucket.sumLat / count,
                    longitude: bucket.sumLon / count
                )
                let repID = bucket.photos[0].id
                clusters.append(PhotoMapCluster(
                    id: "cluster-\(repID)-\(bucket.photos.count)",
                    coordinate: center,
                    photos: bucket.photos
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
            guard let lat = photo.latitude,
                  let lon = photo.longitude,
                  NumericGuards.isValidCoordinate(latitude: lat, longitude: lon)
            else { continue }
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
