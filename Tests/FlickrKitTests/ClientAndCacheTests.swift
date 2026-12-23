import Foundation
import Synchronization
import Testing
@testable import FlickrKit

/// Isolated mock URLProtocol keyed by a test header so parallel Swift Testing tests never collide.
private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlers = Mutex<[String: Handler]>([:])

    static func makeSession(handler: @escaping Handler) -> URLSession {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Mock-Token": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Mock-Token"),
              let handler = Self.handlers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func readBody(of request: URLRequest) -> String {
    if let data = request.httpBody {
        return String(decoding: data, as: UTF8.self)
    }
    guard let stream = request.httpBodyStream else { return "" }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 { data.append(buffer, count: count) } else { break }
    }
    return String(decoding: data, as: UTF8.self)
}

@Suite("FlickrClient, ExifCache, and LoopbackServer")
struct ClientAndCacheTests {
    private let creds = FlickrAppCredentials(key: "test-key", secret: "test-secret")
    private let token = FlickrAccessToken(
        token: "tok", secret: "sec", userID: "42@N00", username: "tim", fullName: "Tim"
    )

    @Test("preserves empty string parameters when clearing descriptions or tags")
    func emptyParamsPreserved() async throws {
        let captured = Mutex<[String: String]>([:])
        let session = MockURLProtocol.makeSession { request in
            let body = readBody(of: request)
            captured.withLock { $0 = OAuth1.parseFormEncoded(body) }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)

        try await client.setMeta(photoID: "101", title: "Sunset", description: "")
        let metaParams = captured.withLock { $0 }
        #expect(metaParams["description"] == "")
        #expect(metaParams["title"] == "Sunset")

        try await client.setTags(photoID: "101", tags: [])
        let tagParams = captured.withLock { $0 }
        #expect(tagParams["tags"] == "")
    }

    @Test("setPerms does not overwrite comment/addmeta permissions unless explicitly supplied")
    func setPermsPreservesUnsetFields() async throws {
        let captured = Mutex<[String: String]>([:])
        let session = MockURLProtocol.makeSession { request in
            captured.withLock { $0 = OAuth1.parseFormEncoded(readBody(of: request)) }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)

        try await client.setPerms(photoID: "101", isPublic: false, isFriend: true, isFamily: false)
        let params = captured.withLock { $0 }
        #expect(params["is_public"] == "0")
        #expect(params["is_friend"] == "1")
        #expect(params["is_family"] == "0")
        #expect(params["perm_comment"] == nil)
        #expect(params["perm_addmeta"] == nil)
    }

    @Test("retries GET requests on HTTP 429 and succeeds")
    func retriesTransientRateLimit() async throws {
        let attempts = Mutex(0)
        let session = MockURLProtocol.makeSession { request in
            let current = attempts.withLock { val -> Int in
                val += 1
                return val
            }
            if current == 1 {
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "0.01"]
                )!
                return (resp, Data("rate limited".utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok","user":{"id":"42@N00","username":{"_content":"tim"}}}"#.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .read, session: session)

        let login = try await client.verifyLogin()
        #expect(login.userID == "42@N00")
        #expect(login.username == "tim")
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test("albums() paginates across multiple pages")
    func albumsPagination() async throws {
        let session = MockURLProtocol.makeSession { request in
            let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
            let page = query["page"] ?? "1"
            let body: String
            if page == "1" {
                body = #"{"stat":"ok","photosets":{"page":1,"pages":2,"photoset":[{"id":"a1","title":{"_content":"First"},"photos":3,"videos":0,"primary":"1","secret":"s","server":"1"}]}}"#
            } else {
                body = #"{"stat":"ok","photosets":{"page":2,"pages":2,"photoset":[{"id":"a2","title":{"_content":"Second"},"photos":5,"videos":0,"primary":"2","secret":"s","server":"1"}]}}"#
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .read, session: session)
        let albums = try await client.albums()
        #expect(albums.map(\.id) == ["a1", "a2"])
    }

    @Test("ExifCache caches genuine results and refuses to poison cache on transient errors")
    func exifCacheResilience() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-test-\(UUID().uuidString)", isDirectory: true)
        let cacheFile = tempDir.appendingPathComponent("exif.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = MockURLProtocol.makeSession { request in
            let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
            let photoID = query["photo_id"] ?? ""
            switch photoID {
            case "ok-photo":
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"stat":"ok","photo":{"exif":[{"tagspace":"IFD0","tag":"Model","label":"Model","raw":{"_content":"Z 7"}}]}}"#.utf8))
            case "hidden-exif":
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"stat":"fail","code":2,"message":"Permission denied"}"#.utf8))
            default:
                let resp = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (resp, Data("server error".utf8))
            }
        }
        let client = FlickrClient(app: creds, token: token, permission: .read, session: session)
        let cache = ExifCache(fileURL: cacheFile)

        let photos = [
            Photo(json: JSONValue(["id": "ok-photo"] as [String: Any])),
            Photo(json: JSONValue(["id": "hidden-exif"] as [String: Any])),
            Photo(json: JSONValue(["id": "transient-fail"] as [String: Any])),
        ]

        let fetched = await cache.fetch(for: photos, using: client, maxConcurrent: 2) { _, _ in }
        #expect(fetched["ok-photo"]?.first?.raw == "Z 7")
        #expect(await cache.cached("ok-photo")?.count == 1)
        #expect(await cache.cached("hidden-exif") == [])
        // Transient server error must NOT be cached as empty!
        #expect(await cache.cached("transient-fail") == nil)

        // Verify lazy disk reload in a brand-new ExifCache instance.
        let reloaded = ExifCache(fileURL: cacheFile)
        #expect(await reloaded.cached("ok-photo")?.first?.raw == "Z 7")
        #expect(await reloaded.cached("transient-fail") == nil)
    }

    @Test("LoopbackServer resumes pending continuation cleanly when stopped")
    func loopbackStopResumesContinuation() async throws {
        let server = LoopbackServer()
        let task = Task {
            try await server.waitForCallback(timeout: 30)
        }
        try await Task.sleep(for: .milliseconds(30))
        server.stop()

        do {
            _ = try await task.value
            Issue.record("expected CancellationError when stopping LoopbackServer")
        } catch is CancellationError {
            // Expected! Continuation resumed cleanly with no leak.
        }
    }
}
