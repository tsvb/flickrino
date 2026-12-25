import FlickrKit
import Foundation
import Synchronization
import Testing
@testable import Flickrino

/// An in-memory Flickr that applies writes, so tests can check what ends up on the server.
///
/// It answers the REST API, the upload endpoint, and image downloads. Any request can be made to fail
/// or to hang by key: the API method, "upload", or "download", optionally narrowed to one page, photo,
/// or upload title ("flickr.people.getPhotos:2", "download:7", "upload:Beach").
final class FakeFlickr: Sendable {
    static let userID = "42@N00"

    struct Remote {
        var title = ""
        var description = ""
        var tags: [String] = []
        var isPublic = true
        var file = Data("original".utf8)
    }

    struct RemoteAlbum {
        var id: String
        var title: String
        var photoIDs: [String]
    }

    struct State {
        var photos: [String: Remote]
        var albums: [RemoteAlbum] = []
        /// What `recentlyUpdated` lists; uploads are added automatically.
        var recent: [String] = []
        /// Caps every page, to make small libraries span several.
        var pageSize = 500
        var failing: Set<String> = []
        var held: Set<String> = []
        /// Runs while a request is being answered, before the app hears back.
        var onRequest: (@Sendable (String) -> Void)?
        /// Every request, as the most specific key.
        var requests: [String] = []
        var nextID = 1_001
    }

    enum Reply {
        case data(Data, type: String)
        /// Never answers; the request ends only when the app cancels it.
        case hold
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
                return .data(photo.file, type: "image/jpeg")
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
                    file: form.file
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
        let detail = parameters["photo_id"] ?? parameters["page"] ?? ""
        return answer(parameters["method"] ?? "", detail: detail) { state in
            self.call(parameters, state: &state)
        } failure: {
            Self.failure(105, "Service currently unavailable")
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
            return success(&state) ?? failure()
        }
    }

    private func call(_ parameters: [String: String], state: inout State) -> Reply {
        let id = parameters["photo_id"] ?? ""
        let albumID = parameters["photoset_id"] ?? ""

        switch parameters["method"] ?? "" {
        case "flickr.people.getPhotos":
            let ids = state.photos.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return Self.json(["stat": "ok", "photos": Self.page(ids, parameters, state)])
        case "flickr.photos.recentlyUpdated":
            return Self.json(["stat": "ok", "photos": Self.page(state.recent, parameters, state)])
        case "flickr.photosets.getList":
            let albums = state.albums.map {
                ["id": $0.id, "title": ["_content": $0.title], "photos": $0.photoIDs.count] as [String: Any]
            }
            return Self.json(["stat": "ok", "photosets": ["page": 1, "pages": 1, "photoset": albums] as [String: Any]])
        case "flickr.photosets.getPhotos":
            guard let album = state.albums.first(where: { $0.id == albumID }) else {
                return Self.failure(1, "Photoset not found")
            }
            return Self.json(["stat": "ok", "photoset": Self.page(album.photoIDs, parameters, state)])
        case "flickr.photosets.addPhoto":
            guard let index = state.albums.firstIndex(where: { $0.id == albumID }) else {
                return Self.failure(1, "Photoset not found")
            }
            state.albums[index].photoIDs.append(id)
            return Self.json(["stat": "ok"])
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
                "id": id, "owner": userID, "title": remote.title,
                "description": ["_content": remote.description],
                "tags": remote.tags.map(normalized).joined(separator: " "),
                "url_o": "https://live.staticflickr.com/1/\(id)_x_o.jpg",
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
        guard case let .data(data, type) = server.respond(to: url, body: body) else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!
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
    permission: FlickrPermission = .delete
) -> AppModel {
    let model = AppModel(libraryIndex: index, flickrSession: FakeFlickrProtocol.makeSession(for: server))
    model.app = FlickrAppCredentials(key: "k", secret: "s")
    model.token = FlickrAccessToken(
        token: "t", secret: "ts", userID: FakeFlickr.userID, username: "u", fullName: "U"
    )
    model.permission = permission
    return model
}

/// A model that has finished its first sync with `server`.
@MainActor
func makeSyncedModel(_ server: FakeFlickr) async throws -> AppModel {
    let model = makeModel(server)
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
