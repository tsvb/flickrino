import Foundation

public extension FlickrClient {
    /// Fetches every album for the signed-in account, paginating past Flickr's 500-per-page cap.
    /// Throws unless the list is whole, because albums missing from it are removed from this Mac.
    func albums() async throws -> [Album] {
        let token = try requireToken()
        var all: [Album] = []
        var expected = 0
        var page = 1
        var totalPages = 1

        repeat {
            try Task.checkCancellation()
            let json = try await call("flickr.photosets.getList", [
                "user_id": token.userID,
                "primary_photo_extras": "url_q",
                "per_page": "500",
                "page": String(page),
            ])
            let container = json["photosets"]
            let total = container["total"].int
            var pageAlbums: [Album] = []
            if case let .array(entries) = container["photoset"] {
                pageAlbums = entries.map(Album.init).filter { !$0.id.isEmpty }
            } else if total != 0 {
                throw FlickrError.malformedResponse("album list is missing")
            }
            all.append(contentsOf: pageAlbums)
            expected = max(expected, total ?? 0)
            totalPages = min(max(container["pages"].int ?? 1, 1), 200)
            if pageAlbums.isEmpty, page < totalPages {
                throw FlickrError.malformedResponse("album list is incomplete")
            }
            page += 1
        } while page <= totalPages

        guard Set(all.map(\.id)).count >= expected else {
            throw FlickrError.malformedResponse("album list is incomplete")
        }

        return all
    }

    /// Flickr has no "empty album" concept — creating one requires a cover photo.
    func createAlbum(title: String, description: String, primaryPhotoID: String) async throws -> Album {
        try require(.write)
        let json = try await call("flickr.photosets.create", [
            "title": title,
            "description": description,
            "primary_photo_id": primaryPhotoID,
        ], httpMethod: "POST")
        return Album(json: json["photoset"])
    }

    func editAlbumMeta(albumID: String, title: String, description: String) async throws {
        try require(.write)
        try await call("flickr.photosets.editMeta", [
            "photoset_id": albumID,
            "title": title,
            "description": description,
        ], httpMethod: "POST")
    }

    func addPhoto(_ photoID: String, toAlbum albumID: String) async throws {
        try require(.write)
        try await call("flickr.photosets.addPhoto", [
            "photoset_id": albumID,
            "photo_id": photoID,
        ], httpMethod: "POST")
    }

    func removePhotos(_ photoIDs: [String], fromAlbum albumID: String) async throws {
        try require(.write)
        try await call("flickr.photosets.removePhotos", [
            "photoset_id": albumID,
            "photo_ids": photoIDs.joined(separator: ","),
        ], httpMethod: "POST")
    }

    func setAlbumCover(albumID: String, photoID: String) async throws {
        try require(.write)
        try await call("flickr.photosets.setPrimaryPhoto", [
            "photoset_id": albumID,
            "photo_id": photoID,
        ], httpMethod: "POST")
    }

    func reorderPhotos(_ photoIDs: [String], inAlbum albumID: String) async throws {
        try require(.write)
        try await call("flickr.photosets.reorderPhotos", [
            "photoset_id": albumID,
            "photo_ids": photoIDs.joined(separator: ","),
        ], httpMethod: "POST")
    }

    /// The albums a photo is in right now, straight from Flickr.
    func albumIDs(containing photoID: String) async throws -> [String] {
        let json = try await call("flickr.photos.getAllContexts", ["photo_id": photoID])
        // Albums come back as "set"; an unfiled photo has none. A reply with neither lists nothing we can trust.
        guard json["stat"].string == "ok" else {
            throw FlickrError.malformedResponse("Flickr didn't list this photo's albums")
        }
        return json["set"].array.compactMap { $0["id"].string }
    }

    /// Deletes the album only. The photos themselves stay in the photostream.
    func deleteAlbum(_ albumID: String) async throws {
        try require(.write)
        try await call("flickr.photosets.delete", ["photoset_id": albumID], httpMethod: "POST")
    }
}
