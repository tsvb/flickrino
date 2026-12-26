import Foundation

public extension FlickrClient {
    /// Everything worth asking for in one go — one round trip beats N `getInfo` calls.
    static let photoExtras = [
        "description", "date_upload", "date_taken", "original_format", "last_update",
        "geo", "tags", "machine_tags", "o_dims", "views", "media", "license",
        "count_faves", "count_comments", "url_q", "url_n", "url_z", "url_l", "url_o",
    ].joined(separator: ",")

    /// The signed-in user's own photos, including private ones.
    func myPhotos(page: Int = 1, perPage: Int = 100) async throws -> PhotoPage {
        let token = try requireToken()
        let (json, serverDate) = try await callWithDate("flickr.people.getPhotos", [
            "user_id": token.userID,
            "extras": Self.photoExtras,
            "per_page": String(perPage),
            "page": String(page),
        ])
        var result = try Self.page(from: json["photos"])
        result.serverDate = serverDate
        return result
    }

    func photos(
        inAlbum albumID: String,
        filter: PhotoFilter = PhotoFilter(),
        page: Int = 1,
        perPage: Int = 100
    ) async throws -> PhotoPage {
        var params = filter.photosetParameters()
        params["photoset_id"] = albumID
        params["extras"] = Self.photoExtras
        params["per_page"] = String(perPage)
        params["page"] = String(page)

        let json = try await call("flickr.photosets.getPhotos", params)
        return try Self.page(from: json["photoset"])
    }

    /// The full-power path: `photos.search` is the only method that accepts sort,
    /// tags, text, geo, and content-type filtering in one go.
    func searchMyPhotos(filter: PhotoFilter, page: Int = 1, perPage: Int = 100) async throws -> PhotoPage {
        let token = try requireToken()
        var params = filter.searchParameters()
        params["user_id"] = token.userID
        params["extras"] = Self.photoExtras
        params["per_page"] = String(perPage)
        params["page"] = String(page)

        let json = try await call("flickr.photos.search", params)
        return try Self.page(from: json["photos"])
    }

    /// Photos that belong to no album — the usual reason people go looking.
    func photosNotInAnySet(
        filter: PhotoFilter = PhotoFilter(),
        page: Int = 1,
        perPage: Int = 100
    ) async throws -> PhotoPage {
        var params = filter.notInSetParameters()
        params["extras"] = Self.photoExtras
        params["per_page"] = String(perPage)
        params["page"] = String(page)

        let json = try await call("flickr.photos.getNotInSet", params)
        return try Self.page(from: json["photos"])
    }

    /// Every tag the account has used, for autocomplete and filtering.
    func myTags() async throws -> [String] {
        let token = try requireToken()
        let json = try await call("flickr.tags.getListUser", ["user_id": token.userID])
        return json["who"]["tags"]["tag"].array.compactMap { $0.content }
    }

    func info(for photoID: String) async throws -> JSONValue {
        let photo = try await call("flickr.photos.getInfo", ["photo_id": photoID])["photo"]
        // Callers write back what they read here, or take it as proof that the photo still exists.
        guard photo["id"].string == photoID else {
            throw FlickrError.malformedResponse("Flickr didn't return the photo that was asked for")
        }
        return photo
    }

    /// Fetches a single photo's metadata via `flickr.photos.getInfo` and constructs a `Photo`.
    func photo(for photoID: String) async throws -> Photo {
        let json = try await info(for: photoID)
        return Photo(infoJSON: json)
    }

    func exif(for photoID: String) async throws -> [ExifEntry] {
        let json = try await call("flickr.photos.getExif", ["photo_id": photoID])
        return json["photo"]["exif"].array.map(ExifEntry.init)
    }

    func sizes(for photoID: String) async throws -> [(label: String, url: String, width: Int, height: Int)] {
        let entries = try await sizeEntries(for: photoID)
        return entries.map { ($0.label, $0.source, $0.width, $0.height) }
    }

    func sizeEntries(for photoID: String) async throws -> [PhotoSizeInfo] {
        let json = try await call("flickr.photos.getSizes", ["photo_id": photoID])
        return json["sizes"]["size"].array.map(PhotoSizeInfo.init)
    }

    /// Resolves the highest-quality playable MP4/MOV stream Flickr exposes for a video item.
    func bestVideoURL(for photoID: String) async throws -> URL? {
        let entries = try await sizeEntries(for: photoID)
        return Self.selectBestVideoURL(from: entries)
    }

    /// Verifies the effective permission scope Flickr actually granted to the stored OAuth token.
    func checkTokenPermission() async throws -> FlickrPermission? {
        _ = try requireToken()
        let json = try await call("flickr.auth.oauth.checkToken")
        let raw = (json["oauth"]["perms"].content ?? json["auth"]["perms"].content)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return raw.flatMap(FlickrPermission.init(rawValue:))
    }

    /// Picks the stream to play: the best web rendition, falling back to the uploaded file.
    static func selectBestVideoURL(from entries: [PhotoSizeInfo]) -> URL? {
        selectVideoURL(from: entries, preferring: playbackLabels + ["Video Original"])
    }

    /// Picks the file to save. `original` prefers the bytes that were uploaded over a transcode.
    static func selectVideoDownloadURL(from entries: [PhotoSizeInfo], original: Bool) -> URL? {
        original
            ? selectVideoURL(from: entries, preferring: ["Video Original"] + playbackLabels)
            : selectBestVideoURL(from: entries)
    }

    private static let playbackLabels = ["1080p", "720p", "HD MP4", "Site MP4", "Mobile MP4"]

    private static func selectVideoURL(from entries: [PhotoSizeInfo], preferring labels: [String]) -> URL? {
        let videoEntries = entries.compactMap { entry -> (entry: PhotoSizeInfo, url: URL)? in
            guard entry.media.lowercased() == "video",
                  !entry.source.isEmpty,
                  !entry.source.lowercased().hasSuffix(".swf"),
                  let url = URL(string: entry.source),
                  URLValidator.isValidFlickrVideoURL(url) else {
                return nil
            }
            return (entry, url)
        }
        for label in labels {
            if let match = videoEntries.first(where: { $0.entry.label.caseInsensitiveCompare(label) == .orderedSame }) {
                return match.url
            }
        }
        return videoEntries.max {
            ($0.entry.width * $0.entry.height) < ($1.entry.width * $1.entry.height)
        }?.url
    }

    // MARK: - Mutations

    func setMeta(photoID: String, title: String, description: String) async throws {
        try require(.write)
        try await call("flickr.photos.setMeta", [
            "photo_id": photoID,
            "title": title,
            "description": description,
        ], httpMethod: "POST")
    }

    /// Replaces the whole tag list. Flickr wants them space separated, with
    /// multi-word tags quoted. Passing an empty array clears all tags.
    func setTags(photoID: String, tags: [String]) async throws {
        try require(.write)
        try await call("flickr.photos.setTags", [
            "photo_id": photoID,
            "tags": FlickrTags.encodeForAPI(tags),
        ], httpMethod: "POST")
    }

    /// Adds tags without touching the ones already on the photo.
    func addTags(photoID: String, tags: [String]) async throws {
        try require(.write)
        let encoded = FlickrTags.encodeForAPI(tags)
        guard !encoded.isEmpty else { return }
        try await call("flickr.photos.addTags", ["photo_id": photoID, "tags": encoded], httpMethod: "POST")
    }

    /// Applies a tag change as a delta against what is on Flickr now.
    ///
    /// Prefer this to `setTags` with a locally cached list: the local index holds normalized tags
    /// and may be stale, so resending it can undo web edits and flatten "New York" into "newyork".
    func updateTags(photoID: String, adding: [String], removing: [String]) async throws {
        guard !removing.isEmpty else {
            try await addTags(photoID: photoID, tags: adding)
            return
        }
        try require(.write)
        let live = try await photo(for: photoID)
        guard let next = BulkMetadata.updatedRawTags(existing: live.tags, adding: adding, removing: removing) else {
            return
        }
        try await setTags(photoID: photoID, tags: next)
    }

    /// Updates visibility flags. `permComment` and `permAddMeta` are omitted unless
    /// explicitly supplied so toggling visibility does not overwrite existing permissions.
    func setPerms(
        photoID: String,
        isPublic: Bool,
        isFriend: Bool,
        isFamily: Bool,
        permComment: Int? = nil,
        permAddMeta: Int? = nil
    ) async throws {
        try require(.write)
        var params: [String: String] = [
            "photo_id": photoID,
            "is_public": isPublic ? "1" : "0",
            "is_friend": isFriend ? "1" : "0",
            "is_family": isFamily ? "1" : "0",
        ]
        if let permComment { params["perm_comment"] = String(permComment) }
        if let permAddMeta { params["perm_addmeta"] = String(permAddMeta) }
        try await call("flickr.photos.setPerms", params, httpMethod: "POST")
    }

    /// Updates a photo's capture date (`date_taken`) and/or upload date (`date_posted`)
    /// via `flickr.photos.setDates`.
    func setDates(
        photoID: String,
        dateTaken: Date? = nil,
        dateTakenGranularity: Int? = 0,
        datePosted: Date? = nil
    ) async throws {
        try require(.write)
        var params: [String: String] = ["photo_id": photoID]
        if let dateTaken {
            params["date_taken"] = Photo.formatDateTaken(dateTaken)
            if let dateTakenGranularity {
                params["date_taken_granularity"] = String(dateTakenGranularity)
            }
        }
        if let datePosted {
            params["date_posted"] = String(Int(datePosted.timeIntervalSince1970))
        }
        try await call("flickr.photos.setDates", params, httpMethod: "POST")
    }

    /// Assigns GPS coordinates to a photo via `flickr.photos.geo.setLocation`.
    /// `accuracy` ranges from 1 (world) to 16 (street level, default).
    func setLocation(
        photoID: String,
        latitude: Double,
        longitude: Double,
        accuracy: Int = 16
    ) async throws {
        try require(.write)
        guard NumericGuards.isValidCoordinate(latitude: latitude, longitude: longitude) else {
            throw FlickrError.malformedResponse("Invalid GPS coordinates")
        }
        let clampedAccuracy = min(max(accuracy, 1), 16)
        let posix = Locale(identifier: "en_US_POSIX")
        try await call("flickr.photos.geo.setLocation", [
            "photo_id": photoID,
            "lat": String(format: "%.6f", locale: posix, latitude),
            "lon": String(format: "%.6f", locale: posix, longitude),
            "accuracy": String(clampedAccuracy),
        ], httpMethod: "POST")
    }

    /// Removes GPS coordinates from a photo via `flickr.photos.geo.removeLocation`.
    func removeLocation(photoID: String) async throws {
        try require(.write)
        try await call("flickr.photos.geo.removeLocation", [
            "photo_id": photoID,
        ], httpMethod: "POST")
    }

    /// Sets the copyright/CC license on a photo via `flickr.photos.licenses.setLicense`.
    func setLicense(photoID: String, license: FlickrLicense) async throws {
        try require(.write)
        try await call("flickr.photos.licenses.setLicense", [
            "photo_id": photoID,
            "license_id": license.rawValue,
        ], httpMethod: "POST")
    }

    /// Sets a photo's content type (Photo, Screenshot, Other) via `flickr.photos.setContentType`.
    func setContentType(photoID: String, contentType: FlickrContentType) async throws {
        try require(.write)
        try await call("flickr.photos.setContentType", [
            "photo_id": photoID,
            "content_type": String(contentType.rawValue),
        ], httpMethod: "POST")
    }

    /// Sets a photo's safety level (Safe, Moderate, Restricted) and optional search visibility
    /// via `flickr.photos.setSafetyLevel`.
    func setSafetyLevel(
        photoID: String,
        safetyLevel: FlickrSafetyLevel,
        hidden: Bool? = nil
    ) async throws {
        try require(.write)
        var params: [String: String] = [
            "photo_id": photoID,
            "safety_level": String(safetyLevel.rawValue),
        ]
        if let hidden {
            // 1 hides and 0 shows here. Uploads use different values for the same setting.
            params["hidden"] = hidden ? "1" : "0"
        }
        try await call("flickr.photos.setSafetyLevel", params, httpMethod: "POST")
    }

    /// Irreversible. The UI gates this behind a delete-scoped token and confirmation dialog.
    func delete(photoID: String) async throws {
        try require(.delete)
        try await call("flickr.photos.delete", ["photo_id": photoID], httpMethod: "POST")
    }

    /// Throws when the reply has no list, which must not be mistaken for a list with nothing in it.
    static func page(from container: JSONValue) throws -> PhotoPage {
        guard case let .array(entries) = container["photo"], let total = container["total"].int else {
            throw FlickrError.malformedResponse("photo list is missing")
        }
        return PhotoPage(
            photos: entries.map(Photo.init(json:)),
            page: container["page"].int ?? 1,
            pages: container["pages"].int ?? 1,
            total: total
        )
    }
}
