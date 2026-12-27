import FlickrKit
import Foundation
import SQLite3
import Synchronization
import Testing
@testable import Flickrino

/// An in-memory Flickr that applies writes, so tests can check what ends up on the server.
///
/// It answers the REST API, the upload endpoint, and image downloads. Any request can be made to fail
/// to hang, or to lose its reply by key: the API method, "upload", or "download", optionally narrowed to one page, photo,
/// album, or upload title ("flickr.people.getPhotos:2", "download:7", "upload:Beach").
final class FakeFlickr: Sendable {
    static let userID = "42@N00"

    struct Remote {
        var title = ""
        var description = ""
        var tags: [String] = []
        var isPublic = true
        var isFriend = false
        var isFamily = false
        var dateTaken = "2024-05-01 10:00:00"
        var dateGranularity = 0
        var license = "0"
        var location: (latitude: Double, longitude: Double)?
        /// Changes when the file is replaced or rotated, and shows up in the photo's addresses.
        var secret = "x"
        var file = Data("original".utf8)
        /// Set for uploads, which can then be listed by date.
        var uploaded: Date?
    }

    struct RemoteAlbum {
        var id: String
        var title: String
        var photoIDs: [String]
        var description = ""
    }

    struct State {
        var photos: [String: Remote]
        var albums: [RemoteAlbum] = []
        /// What `recentlyUpdated` lists; uploads are added automatically.
        var recent: [String] = []
        /// Caps every page, to make small libraries span several.
        var pageSize = 500
        /// A photo that is deleted elsewhere right after the first page of the library is read.
        var shiftsOnce: String?
        var failing: Set<String> = []
        /// Photos whose image requests are redirected to Flickr's "unavailable" picture.
        var unavailable: Set<String> = []
        var held: Set<String> = []
        /// Applied on the server, but the connection drops before the reply arrives.
        var dropped: Set<String> = []
        /// Runs while a request is being answered, before the app hears back.
        var onRequest: (@Sendable (String) -> Void)?
        /// Every request, as the most specific key.
        var requests: [String] = []
        var nextID = 1_001
    }

    enum Reply {
        case data(Data, type: String, url: URL? = nil)
        /// Never answers; the request ends only when the app cancels it.
        case hold
        case drop
    }

    let state: Mutex<State>
    let undeletable: Set<String>

    init(_ photos: [String: Remote], albums: [RemoteAlbum] = [], undeletable: Set<String> = []) {
        self.state = Mutex(State(photos: photos, albums: albums))
        self.undeletable = undeletable
    }

    subscript(id: String) -> Remote? { state.withLock { $0.photos[id] } }

    var requests: [String] { state.withLock { $0.requests } }
    func requestCount(_ key: String) -> Int { requests.filter { $0 == key || $0.hasPrefix(key + ":") }.count }

    // MARK: Answering

    func respond(to url: URL, body: Data) -> Reply {
        if url.host == "live.staticflickr.com" {
            let id = String(url.lastPathComponent.prefix { $0 != "_" })
            return answer("download", detail: id) { state in
                guard let photo = state.photos[id] else { return nil }
                let placeholder = URL(string: "https://live.staticflickr.com/images/photo_unavailable.png")
                return .data(photo.file, type: "image/jpeg", url: state.unavailable.contains(id) ? placeholder : nil)
            } failure: {
                .data(Data("<html>Not found</html>".utf8), type: "text/html")
            }
        }
        if url.host == "up.flickr.com" {
            let form = Self.parseMultipart(body)
            return answer("upload", detail: form.fields["title"] ?? "") { state in
                let id = String(state.nextID)
                state.nextID += 1
                state.photos[id] = Remote(
                    title: form.fields["title"] ?? "",
                    description: form.fields["description"] ?? "",
                    tags: Self.split(form.fields["tags"] ?? ""),
                    isPublic: form.fields["is_public"] == "1",
                    file: form.file,
                    uploaded: Date()
                )
                state.recent.append(id)
                return .data(Data(#"<rsp stat="ok"><photoid>\#(id)</photoid></rsp>"#.utf8), type: "text/xml")
            } failure: {
                .data(Data(#"<rsp stat="fail"><err code="4" msg="File size was zero"/></rsp>"#.utf8), type: "text/xml")
            }
        }

        var components = URLComponents()
        components.percentEncodedQuery = body.isEmpty ? url.query : String(decoding: body, as: UTF8.self)
        let parameters = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
        let detail = parameters["photo_id"] ?? parameters["photoset_id"] ?? parameters["page"] ?? ""
        return answer(parameters["method"] ?? "", detail: detail) { state in
            self.call(parameters, state: &state)
        } failure: {
            // Not 105, which the app waits out and retries.
            Self.failure(0, "Service currently unavailable")
        }
    }

    private func answer(
        _ kind: String,
        detail: String,
        success: (inout State) -> Reply?,
        failure: () -> Reply
    ) -> Reply {
        state.withLock { state in
            let key = detail.isEmpty ? kind : "\(kind):\(detail)"
            state.requests.append(key)
            state.onRequest?(key)
            if !state.held.isDisjoint(with: [kind, key]) { return .hold }
            if !state.failing.isDisjoint(with: [kind, key]) { return failure() }
            let reply = success(&state) ?? failure()
            return state.dropped.isDisjoint(with: [kind, key]) ? reply : .drop
        }
    }

    private func call(_ parameters: [String: String], state: inout State) -> Reply {
        let id = parameters["photo_id"] ?? ""
        let albumID = parameters["photoset_id"] ?? ""

        switch parameters["method"] ?? "" {
        case "flickr.people.getPhotos":
            let earliest = parameters["min_upload_date"].flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
            let ids = state.photos.filter { photo in earliest.map { photo.value.uploaded ?? .distantPast >= $0 } ?? true }
                .keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let page = Self.page(ids, parameters, state)
            if let shifted = state.shiftsOnce {
                state.photos[shifted] = nil
                state.shiftsOnce = nil
            }
            return Self.json(["stat": "ok", "photos": page])
        case "flickr.photos.recentlyUpdated":
            let ids = state.recent.filter { state.photos[$0] != nil }
            return Self.json(["stat": "ok", "photos": Self.page(ids, parameters, state)])
        case "flickr.photos.getNotInSet":
            let filed = Set(state.albums.flatMap(\.photoIDs))
            let ids = state.photos.keys.filter { !filed.contains($0) }.sorted()
            return Self.json(["stat": "ok", "photos": Self.page(ids, parameters, state)])
        case "flickr.photosets.getList":
            let albums = state.albums.map {
                [
                    "id": $0.id, "title": ["_content": $0.title],
                    "description": ["_content": $0.description], "photos": $0.photoIDs.count,
                ] as [String: Any]
            }
            return Self.json(["stat": "ok", "photosets": [
                "page": 1, "pages": 1, "total": albums.count, "photoset": albums,
            ] as [String: Any]])
        case "flickr.photosets.getPhotos":
            guard let album = state.albums.first(where: { $0.id == albumID }) else {
                return Self.failure(1, "Photoset not found")
            }
            return Self.json(["stat": "ok", "photoset": Self.page(album.photoIDs, parameters, state)])
        case "flickr.photosets.addPhoto":
            guard let index = state.albums.firstIndex(where: { $0.id == albumID }) else {
                return Self.failure(1, "Photoset not found")
            }
            guard state.photos[id] != nil else { return Self.failure(2, "Photo not found") }
            guard !state.albums[index].photoIDs.contains(id) else { return Self.failure(3, "Photo already in set") }
            state.albums[index].photoIDs.append(id)
            return Self.json(["stat": "ok"])
        case "flickr.photosets.reorderPhotos", "flickr.photosets.removePhotos", "flickr.photosets.editMeta":
            guard let index = state.albums.firstIndex(where: { $0.id == albumID }) else {
                return Self.failure(1, "Photoset not found")
            }
            let ids = (parameters["photo_ids"] ?? "").split(separator: ",").map(String.init)
            switch parameters["method"] ?? "" {
            case "flickr.photosets.reorderPhotos":
                let rest = state.albums[index].photoIDs.filter { !ids.contains($0) }
                state.albums[index].photoIDs = ids.filter(state.albums[index].photoIDs.contains) + rest
            case "flickr.photosets.removePhotos":
                state.albums[index].photoIDs.removeAll(where: ids.contains)
            default:
                state.albums[index].title = parameters["title"] ?? ""
                state.albums[index].description = parameters["description"] ?? ""
            }
            return Self.json(["stat": "ok"])
        case "flickr.photosets.delete":
            state.albums.removeAll { $0.id == albumID }
            return Self.json(["stat": "ok"])
        case "flickr.photosets.create":
            let primary = parameters["primary_photo_id"] ?? ""
            guard state.photos[primary] != nil else { return Self.failure(2, "Photo not found") }
            let new = "album\(state.nextID)"
            state.nextID += 1
            state.albums.append(RemoteAlbum(
                id: new, title: parameters["title"] ?? "", photoIDs: [primary],
                description: parameters["description"] ?? ""
            ))
            return Self.json(["stat": "ok", "photoset": ["id": new] as [String: Any]])
        case "flickr.tags.getListUser":
            return Self.json(["stat": "ok", "who": ["tags": ["tag": [String]()]]])
        default:
            break
        }

        guard var remote = state.photos[id] else { return Self.failure(1, "Photo not found") }
        switch parameters["method"] ?? "" {
        case "flickr.photos.getInfo":
            return Self.json(["stat": "ok", "photo": [
                "id": id,
                "visibility": [
                    "ispublic": remote.isPublic ? 1 : 0, "isfriend": remote.isFriend ? 1 : 0,
                    "isfamily": remote.isFamily ? 1 : 0,
                ],
                "dates": ["taken": remote.dateTaken, "takengranularity": remote.dateGranularity] as [String: Any],
                "license": remote.license,
                "title": ["_content": remote.title],
                "description": ["_content": remote.description],
                "tags": ["tag": remote.tags.map { ["raw": $0, "_content": Self.normalized($0)] }],
            ] as [String: Any]])
        case "flickr.photos.setMeta":
            remote.title = parameters["title"] ?? ""
            remote.description = parameters["description"] ?? ""
        case "flickr.photos.setTags":
            remote.tags = Self.split(parameters["tags"] ?? "")
        case "flickr.photos.addTags":
            remote.tags += Self.split(parameters["tags"] ?? "")
        case "flickr.photos.getAllContexts":
            let albums = state.albums.filter { $0.photoIDs.contains(id) }.map { ["id": $0.id, "title": $0.title] }
            return Self.json(albums.isEmpty ? ["stat": "ok"] : ["stat": "ok", "set": albums])
        case "flickr.photos.setPerms":
            remote.isPublic = parameters["is_public"] == "1"
            remote.isFriend = parameters["is_friend"] == "1"
            remote.isFamily = parameters["is_family"] == "1"
        case "flickr.photos.setDates":
            remote.dateTaken = parameters["date_taken"] ?? remote.dateTaken
            remote.dateGranularity = Int(parameters["date_taken_granularity"] ?? "") ?? 0
        case "flickr.photos.licenses.setLicense":
            remote.license = parameters["license_id"] ?? ""
        case "flickr.photos.geo.setLocation":
            remote.location = (Double(parameters["lat"] ?? "") ?? 0, Double(parameters["lon"] ?? "") ?? 0)
        case "flickr.photos.geo.removeLocation":
            guard remote.location != nil else { return Self.failure(2, "Photo has no location information") }
            remote.location = nil
        case "flickr.photos.delete":
            guard !undeletable.contains(id) else { return Self.failure(105, "Service currently unavailable") }
            state.photos[id] = nil
            return Self.json(["stat": "ok"])
        case let method:
            return Self.failure(112, "Unexpected method \(method)")
        }
        state.photos[id] = remote
        return Self.json(["stat": "ok"])
    }

    /// Photos carry no thumbnail address, so the app has nothing to fetch outside this fake.
    private static func page(_ ids: [String], _ parameters: [String: String], _ state: State) -> [String: Any] {
        let size = max(1, min(Int(parameters["per_page"] ?? "") ?? 100, state.pageSize))
        let page = Int(parameters["page"] ?? "") ?? 1
        let photos = ids.dropFirst((page - 1) * size).prefix(size).compactMap { id -> [String: Any]? in
            guard let remote = state.photos[id] else { return nil }
            return [
                "id": id, "owner": userID, "title": remote.title, "license": remote.license,
                "ispublic": remote.isPublic ? 1 : 0, "isfriend": remote.isFriend ? 1 : 0,
                "isfamily": remote.isFamily ? 1 : 0,
                "datetaken": remote.dateTaken, "datetakengranularity": remote.dateGranularity,
                "latitude": remote.location?.latitude ?? 0, "longitude": remote.location?.longitude ?? 0,
                "description": ["_content": remote.description],
                "tags": remote.tags.map(normalized).joined(separator: " "),
                "url_o": "https://live.staticflickr.com/1/\(id)_\(remote.secret)_o.jpg",
            ]
        }
        return ["page": page, "pages": max(1, (ids.count + size - 1) / size), "total": ids.count, "photo": photos]
    }

    private static func normalized(_ tag: String) -> String { tag.lowercased().filter { $0 != " " } }

    private static func json(_ object: [String: Any]) -> Reply {
        .data((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), type: "application/json")
    }

    private static func failure(_ code: Int, _ message: String) -> Reply {
        json(["stat": "fail", "code": code, "message": message])
    }

    /// Splits Flickr's space-separated tag syntax, where multi-word tags are quoted.
    private static func split(_ encoded: String) -> [String] {
        encoded.split(separator: "\"", omittingEmptySubsequences: false).enumerated().flatMap { index, part in
            index.isMultiple(of: 2) ? part.split(separator: " ").map(String.init) : [String(part)]
        }
    }

    private static func parseMultipart(_ body: Data) -> (fields: [String: String], file: Data) {
        guard let firstLine = body.range(of: Data("\r\n".utf8)) else { return ([:], Data()) }
        let separator = Data("\r\n".utf8) + body[..<firstLine.lowerBound]
        var fields: [String: String] = [:]
        var file = Data()
        var rest = Data("\r\n".utf8) + body
        while let start = rest.range(of: separator) {
            rest = Data(rest[start.upperBound...])
            guard let headerEnd = rest.range(of: Data("\r\n\r\n".utf8)), let end = rest.range(of: separator) else { break }
            let header = String(decoding: rest[..<headerEnd.lowerBound], as: UTF8.self)
            let value = Data(rest[headerEnd.upperBound..<end.lowerBound])
            guard let name = header.firstMatch(of: /name="([^"]*)"/)?.1 else { continue }
            if name == "photo" { file = value } else { fields[String(name)] = String(decoding: value, as: UTF8.self) }
        }
        return (fields, file)
    }
}

final class FakeFlickrProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = Mutex<[String: FakeFlickr]>([:])

    static func makeSession(for server: FakeFlickr) -> URLSession {
        let token = UUID().uuidString
        servers.withLock { $0[token] = server }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeFlickrProtocol.self]
        config.httpAdditionalHeaders = ["X-Fake-Flickr": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let token = request.value(forHTTPHeaderField: "X-Fake-Flickr"),
              let server = Self.servers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let data: Data, type: String, finalURL: URL
        switch server.respond(to: url, body: body) {
        case let .data(reply, contentType, redirected):
            (data, type, finalURL) = (reply, contentType, redirected ?? url)
        case .hold:
            return
        case .drop:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let headers = ["Content-Type": type, "Content-Length": String(data.count)]
        let response = HTTPURLResponse(url: finalURL, statusCode: 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private var body: Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            body.append(contentsOf: buffer[..<count])
        }
        return body
    }
}

// MARK: - Shared Setup

/// Builds a signed-in model on an in-memory index and a fake server. Tests must never call
/// `loadCredentials`, `adopt`, or `signOut`, which would reach the real keychain.
@MainActor
func makeModel(
    _ server: FakeFlickr,
    index: LibraryIndex = LibraryIndex(inMemory: true),
    permission: FlickrPermission = .delete,
    bulkPacer: CallPacer? = nil
) -> AppModel {
    let model = AppModel(
        libraryIndex: index, flickrSession: FakeFlickrProtocol.makeSession(for: server), bulkPacer: bulkPacer
    )
    model.app = FlickrAppCredentials(key: "k", secret: "s")
    model.token = FlickrAccessToken(
        token: "t", secret: "ts", userID: FakeFlickr.userID, username: "u", fullName: "U"
    )
    model.permission = permission
    return model
}

/// A model that has finished its first sync with `server`.
@MainActor
func makeSyncedModel(_ server: FakeFlickr, bulkPacer: CallPacer? = nil) async throws -> AppModel {
    let model = makeModel(server, bulkPacer: bulkPacer)
    model.startIndexSync(forceFull: true)
    try await finishSync(model)
    try #require(model.isLocalIndexComplete)
    model.banner = nil
    server.state.withLock { $0.requests = [] }
    return model
}

@MainActor
func finishSync(_ model: AppModel) async throws {
    try await eventually("the sync finishes") { !model.isSyncingIndex }
    // Rows written in the same instant as the next sync count as new, so let the clock move.
    try await Task.sleep(for: .milliseconds(5))
}

/// Waits for background work. Polling is needed because the app's tasks are private to it.
@MainActor
func eventually(
    _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "Timed out waiting until \(what)", sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(2))
    }
}

@MainActor
func withTemporaryFolder(_ body: @MainActor (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("flickrino-tests-\(UUID().uuidString)", isDirectory: true)
        .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

/// Overwrites all but the first page of an index, which may be open.
func damageIndex(at url: URL) throws {
    var db: OpaquePointer?
    try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
    // Moves everything out of the log, so that open connections read the damaged pages.
    sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
    sqlite3_close(db)
    var bytes = try Data(contentsOf: url)
    let pageSize = Int(bytes[16]) << 8 | Int(bytes[17])
    bytes.replaceSubrange(pageSize..., with: Data(repeating: 0xFF, count: bytes.count - pageSize))
    try bytes.write(to: url)
}
