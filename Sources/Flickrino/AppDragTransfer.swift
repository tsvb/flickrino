import CoreTransferable
import FlickrKit
import Foundation
import UniformTypeIdentifiers

extension UTType {
    /// Private intra-app UTType for dragging Flickrino photo selections between
    /// the grid, sidebar albums, and the Places map without accepting arbitrary external text.
    static let flickrinoPhotoDrag = UTType(
        exportedAs: "com.flickrino.photo-drag",
        conformingTo: .data
    )
}

/// Authenticated intra-process drag payload for photo selections.
///
/// Carries a per-launch `sessionNonce` and strictly validated numeric Flickr photo IDs
/// so external apps cannot spoof album drops, album reorders, or geotag drops.
struct PhotoDragPayload: Codable, Sendable, Equatable, Transferable {
    static let currentSessionNonce = UUID()
    static let maxPhotoCount = 10_000

    let sessionNonce: UUID
    let photoIDs: [String]

    init(photoIDs: [String], sessionNonce: UUID = PhotoDragPayload.currentSessionNonce) {
        self.sessionNonce = sessionNonce
        self.photoIDs = Self.sanitizePhotoIDs(photoIDs)
    }

    /// Returns validated numeric photo IDs only if this payload originated in the current
    /// Flickrino process, stays within `maxPhotoCount`, and contains only numeric IDs.
    var validatedPhotoIDs: [String]? {
        guard sessionNonce == Self.currentSessionNonce,
              !photoIDs.isEmpty,
              photoIDs.count <= Self.maxPhotoCount
        else { return nil }

        var seen = Set<String>()
        seen.reserveCapacity(photoIDs.count)
        var cleaned: [String] = []
        cleaned.reserveCapacity(photoIDs.count)
        for id in photoIDs {
            guard NumericGuards.isNumericID(id) else { return nil }
            if seen.insert(id).inserted {
                cleaned.append(id)
            }
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Validates and flattens one or more dropped `PhotoDragPayload` instances.
    static func validatedIDs(from payloads: [PhotoDragPayload]) -> [String]? {
        guard !payloads.isEmpty else { return nil }
        var seen = Set<String>()
        var result: [String] = []
        for payload in payloads {
            guard let ids = payload.validatedPhotoIDs else { return nil }
            for id in ids {
                if seen.insert(id).inserted {
                    result.append(id)
                    if result.count > maxPhotoCount { return nil }
                }
            }
        }
        return result.isEmpty ? nil : result
    }

    static func sanitizePhotoIDs(_ rawIDs: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(rawIDs.count, maxPhotoCount))
        for id in rawIDs {
            guard NumericGuards.isNumericID(id) else { continue }
            if seen.insert(id).inserted {
                result.append(id)
                if result.count >= maxPhotoCount { break }
            }
        }
        return result
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .flickrinoPhotoDrag)
    }
}
