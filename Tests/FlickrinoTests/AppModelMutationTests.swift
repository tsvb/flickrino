import FlickrKit
import Foundation
import Synchronization
import Testing
@testable import Flickrino

/// An in-memory Flickr that applies writes, so tests can check what ends up on the server.
private final class FakeFlickr: Sendable {
    struct Remote {
        var title = ""
        var description = ""
        var tags: [String] = []
    }

    let photos: Mutex<[String: Remote]>
    let undeletable: Set<String>
    let calls = Mutex<[String]>([])

    init(_ photos: [String: Remote], undeletable: Set<String> = []) {
        self.photos = Mutex(photos)
        self.undeletable = undeletable
    }

    subscript(id: String) -> Remote? { photos.withLock { $0[id] } }

    func respond(to parameters: [String: String]) -> Data {
        let method = parameters["method"] ?? ""
        let id = parameters["photo_id"] ?? ""
        calls.withLock { $0.append(method) }

        return photos.withLock { photos in
            guard var remote = photos[id] else { return Self.failure(1, "Photo not found") }
            switch method {
            case "flickr.photos.getInfo":
                return Self.json(["stat": "ok", "photo": [
                    "id": id,
                    "title": ["_content": remote.title],
                    "description": ["_content": remote.description],
                    "tags": ["tag": remote.tags.map { ["raw": $0, "_content": $0.lowercased().filter { $0 != " " }] }],
                ] as [String: Any]])
            case "flickr.photos.setMeta":
                remote.title = parameters["title"] ?? ""
                remote.description = parameters["description"] ?? ""
            case "flickr.photos.setTags":
                remote.tags = Self.split(parameters["tags"] ?? "")
            case "flickr.photos.addTags":
                remote.tags += Self.split(parameters["tags"] ?? "")
            case "flickr.photos.delete":
                guard !undeletable.contains(id) else {
                    return Self.failure(105, "Service currently unavailable")
                }
                photos[id] = nil
                return Self.json(["stat": "ok"])
            default:
                return Self.failure(112, "Unexpected method \(method)")
            }
            photos[id] = remote
            return Self.json(["stat": "ok"])
        }
    }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func failure(_ code: Int, _ message: String) -> Data {
        json(["stat": "fail", "code": code, "message": message])
    }

    /// Splits Flickr's space-separated tag syntax, where multi-word tags are quoted.
    private static func split(_ encoded: String) -> [String] {
        encoded.split(separator: "\"", omittingEmptySubsequences: false).enumerated().flatMap { index, part in
            index.isMultiple(of: 2) ? part.split(separator: " ").map(String.init) : [String(part)]
        }
    }
}

private final class FakeFlickrProtocol: URLProtocol, @unchecked Sendable {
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
        guard let token = request.value(forHTTPHeaderField: "X-Fake-Flickr"),
              let server = Self.servers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: server.respond(to: parameters))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private var parameters: [String: String] {
        var body = Data(request.url?.query?.utf8 ?? "".utf8)
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            body = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(contentsOf: buffer[..<count])
            }
        }
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: body, as: UTF8.self)
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
    }
}

/// These run against an in-memory index and a fake server. They never call `loadCredentials`,
/// `adopt`, or `signOut`, which would reach the real keychain.
@MainActor
@Suite("AppModel tag, metadata, and delete operations")
struct AppModelMutationTests {
    private func makeModel(
        _ server: FakeFlickr,
        local: [Photo],
        permission: FlickrPermission = .delete
    ) async throws -> AppModel {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(local)
        try await index.setMetaValue("1", for: "last_full_sync")
        let model = AppModel(libraryIndex: index, flickrSession: FakeFlickrProtocol.makeSession(for: server))
        model.app = FlickrAppCredentials(key: "k", secret: "s")
        model.token = FlickrAccessToken(token: "t", secret: "ts", userID: "42@N00", username: "u", fullName: "U")
        model.permission = permission
        model.photos = local
        await model.refreshIndexStats()
        return model
    }

    // MARK: Metadata

    @Test("Saving only a title keeps a description that was edited on flickr.com")
    func titleEditKeepsWebDescription() async throws {
        let server = FakeFlickr(["1": .init(title: "Old", description: "Edited on the web")])
        let model = try await makeModel(server, local: [Photo(id: "1", title: "Old", description: "Stale")])

        await model.saveMetadataAndTags(photoID: "1", title: "New", description: nil, tags: nil)

        #expect(server["1"]?.title == "New")
        #expect(server["1"]?.description == "Edited on the web")
        #expect(model.photos.first?.title == "New")
        #expect(try await model.libraryIndex.photo(id: "1")?.description == "Edited on the web")
    }

    @Test("A bulk description edit keeps titles that were edited on flickr.com")
    func descriptionEditKeepsWebTitle() async throws {
        let server = FakeFlickr(["1": .init(title: "Web title", description: "")])
        let model = try await makeModel(server, local: [Photo(id: "1", title: "Stale title")])

        await model.bulkEditDescription(mode: .replace, text: "Hello", for: model.photos)

        #expect(server["1"]?.title == "Web title")
        #expect(server["1"]?.description == "Hello")
    }

    // MARK: Tags

    @Test("Saving tags changes only the edited ones and keeps multi-word and web-added tags")
    func tagSaveIsADelta() async throws {
        let server = FakeFlickr(["1": .init(tags: ["New York", "Sunset", "Added On Web"])])
        let model = try await makeModel(server, local: [Photo(id: "1", tags: ["newyork", "sunset"])])

        await model.saveMetadataAndTags(photoID: "1", title: nil, description: nil, tags: ["newyork", "golden hour"])

        #expect(Set(server["1"]?.tags ?? []) == ["New York", "Added On Web", "golden hour"])
        #expect(model.photos.first?.tags == ["newyork", "golden hour"])
    }

    @Test("Renaming a tag library-wide leaves other tags alone")
    func globalRename() async throws {
        let server = FakeFlickr([
            "1": .init(tags: ["Beech", "New York"]),
            "2": .init(tags: ["forest"]),
        ])
        let model = try await makeModel(server, local: [
            Photo(id: "1", tags: ["beech", "newyork"]),
            Photo(id: "2", tags: ["forest"]),
        ])

        await model.globalMergeTags(sources: ["beech"], into: "beach")

        #expect(Set(server["1"]?.tags ?? []) == ["beach", "New York"])
        #expect(server["2"]?.tags == ["forest"])
    }

    @Test("Library-wide tag changes wait until every photo is indexed")
    func globalTagEditNeedsCompleteIndex() async throws {
        let server = FakeFlickr(["1": .init(tags: ["old"])])
        let model = try await makeModel(server, local: [Photo(id: "1", tags: ["old"])])
        try await model.libraryIndex.setMetaValue(nil, for: "last_full_sync")
        await model.refreshIndexStats()

        await model.globalDeleteTags(["old"])

        #expect(server["1"]?.tags == ["old"])
        #expect(server.calls.withLock { $0.isEmpty })
    }

    // MARK: Deleting

    @Test("Deleting removes only the photos Flickr actually deleted")
    func deleteKeepsFailures() async throws {
        let server = FakeFlickr(["1": .init(), "2": .init(), "3": .init()], undeletable: ["2"])
        let model = try await makeModel(server, local: ["1", "2", "3"].map { Photo(id: $0) })

        await model.delete(photos: Array(model.photos.prefix(2)))

        #expect(server["1"] == nil && server["2"] != nil && server["3"] != nil)
        #expect(Set(model.photos.map(\.id)) == ["2", "3"])
        #expect(try await model.libraryIndex.photo(id: "1") == nil)
        #expect(try await model.libraryIndex.photo(id: "2") != nil)
    }

    @Test("Nothing is deleted without delete permission")
    func deleteNeedsPermission() async throws {
        let server = FakeFlickr(["1": .init()])
        let model = try await makeModel(server, local: [Photo(id: "1")], permission: .write)
        await model.delete(photos: model.photos)
        #expect(server["1"] != nil)
        #expect(server.calls.withLock { $0.isEmpty })
    }

    private func resolve(_ model: AppModel, keep: String, others: [String], mergeTags: Bool = true) async {
        let byID = Dictionary(uniqueKeysWithValues: model.photos.map { ($0.id, $0) })
        await model.resolveDuplicateGroup(
            DuplicateGroup(id: "g", kind: .exactMetadata, photos: model.photos, recommendedKeeperID: keep, reason: ""),
            keeper: byID[keep]!,
            others: others.map { byID[$0]! },
            mergeTags: mergeTags,
            mergeAlbums: false,
            deleteOthers: true
        )
    }

    @Test("Merging duplicates moves tags to the kept photo, then deletes the copies")
    func duplicateMerge() async throws {
        let server = FakeFlickr(["1": .init(tags: ["New York"]), "2": .init(tags: ["Golden Hour"])])
        let model = try await makeModel(server, local: [Photo(id: "1", tags: ["newyork"]), Photo(id: "2", tags: ["goldenhour"])])

        await resolve(model, keep: "1", others: ["2"])

        #expect(server["1"]?.tags == ["New York", "Golden Hour"])
        #expect(server["2"] == nil)
        #expect(model.photos.map(\.id) == ["1"])
    }

    @Test("Duplicates are kept when the photo to keep is already gone from Flickr")
    func duplicateMergeChecksKeeper() async throws {
        let server = FakeFlickr(["2": .init()])
        let model = try await makeModel(server, local: [Photo(id: "1"), Photo(id: "2")])

        await resolve(model, keep: "1", others: ["2"], mergeTags: false)

        #expect(server["2"] != nil)
        #expect(model.photos.count == 2)
    }
}
