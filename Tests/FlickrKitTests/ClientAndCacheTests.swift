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

    @Test("A change is sent again only when Flickr turned it away for being too busy")
    func postRetryPolicy() async throws {
        for (status, expected) in [(429, 2), (502, 1), (503, 1)] {
            let attempts = Mutex(0)
            let session = MockURLProtocol.makeSession { request in
                let isFirst = attempts.withLock { $0 += 1; return $0 == 1 }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: isFirst ? status : 200, httpVersion: nil,
                    headerFields: ["Retry-After": "0.01"]
                )!
                return (response, Data(#"{"stat":"ok"}"#.utf8))
            }
            let client = FlickrClient(app: creds, token: token, permission: .write, session: session)
            if status == 429 {
                try await client.setTags(photoID: "1", tags: ["a"])
            } else {
                await #expect(throws: FlickrError.self) { try await client.setTags(photoID: "1", tags: ["a"]) }
            }
            #expect(attempts.withLock { $0 } == expected, "HTTP \(status)")
        }
    }

    @Test("Reads wait out Flickr's own 'service unavailable' reply; changes are not repeated")
    func serviceUnavailableRetry() async throws {
        let attempts = Mutex(0)
        let session = MockURLProtocol.makeSession { request in
            let isFirst = attempts.withLock { $0 += 1; return $0 == 1 }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Retry-After": "0.01"]
            )!
            let body = isFirst
                ? #"{"stat":"fail","code":105,"message":"Service currently unavailable"}"#
                : #"{"stat":"ok","photo":{"id":"1"}}"#
            return (response, Data(body.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)
        #expect(try await client.photo(for: "1").id == "1")
        #expect(attempts.withLock { $0 } == 2)

        attempts.withLock { $0 = 0 }
        await #expect(throws: FlickrError.self) { try await client.setTags(photoID: "1", tags: []) }
        #expect(attempts.withLock { $0 } == 1)
    }

    @Test("Details of a photo are refused unless they are for the photo that was asked for", arguments: [
        #"{"stat":"ok"}"#, #"{"stat":"ok","photo":{}}"#, #"{"stat":"ok","photo":{"id":"2"}}"#,
    ])
    func infoForWrongPhoto(body: String) async throws {
        let session = MockURLProtocol.makeSession { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .read, session: session)
        await #expect(throws: FlickrError.self) { try await client.info(for: "1") }
        await #expect(throws: FlickrError.self) { try await client.photo(for: "1") }
    }

    @Test("Outages read as plain language, not as the web page Flickr sent")
    func outageMessage() {
        let expected = "Flickr is having trouble (HTTP 502). Try again shortly."
        #expect(FlickrError.http(status: 502, body: "<html><body>Bad Gateway").localizedDescription == expected)
        #expect(FlickrError.http(status: 502, body: "").localizedDescription == expected)
        #expect(FlickrError.http(status: 403, body: "\n<!DOCTYPE html>").localizedDescription.contains("(HTTP 403)"))
        #expect(FlickrError.http(status: 429, body: "slow down").localizedDescription == "HTTP 429: slow down")
    }

    @Test("A photo whose visibility Flickr left out is not called public")
    func missingVisibility() {
        #expect(!Photo(infoJSON: JSONValue(["id": "1"])).isPublic)
        #expect(Photo(infoJSON: JSONValue(["id": "1", "visibility": ["ispublic": 1]] as [String: Any])).isPublic)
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

    @Test("Paced EXIF calls wait after the burst, and stopping keeps what was fetched")
    func pacedExif() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let session = MockURLProtocol.makeSession { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok","photo":{"exif":[]}}"#.utf8))
        }
        func client(every interval: Duration, burst: Int) -> FlickrClient {
            FlickrClient(
                app: creds, token: token, permission: .read, session: session,
                bulkPacer: CallPacer(interval: interval, burst: burst)
            )
        }
        let photos = (1...5).map { Photo(json: JSONValue(["id": "p\($0)"] as [String: Any])) }

        let cache = ExifCache(fileURL: tempDir.appendingPathComponent("paced.json"))
        let elapsed = await ContinuousClock().measure {
            await cache.fetchMissing(for: photos, using: client(every: .milliseconds(100), burst: 2)) { _, _ in }
        }
        // Two at once, and then three that each wait; a little less for rounding.
        #expect(elapsed >= .milliseconds(290))
        for photo in photos { #expect(await cache.cached(photo.id) != nil) }

        // The burst goes ahead at once; the others would wait for minutes.
        let stopped = ExifCache(fileURL: tempDir.appendingPathComponent("stopped.json"))
        let (firstDone, signal) = AsyncStream<Void>.makeStream()
        let run = Task {
            await stopped.fetchMissing(for: photos, using: client(every: .seconds(300), burst: 1)) { _, _ in signal.yield() }
        }
        for await _ in firstDone { break }
        run.cancel()
        await run.value
        var kept = 0
        for photo in photos where await stopped.cached(photo.id) != nil { kept += 1 }
        #expect(kept == 1)
    }

    @Test("Each photo's calls are counted, and one that needed none gives its turn back")
    func turnsCountCalls() async throws {
        let session = MockURLProtocol.makeSession { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }
        let client = FlickrClient(
            app: creds, token: token, permission: .read, session: session,
            bulkPacer: CallPacer(interval: .seconds(300), burst: 4)
        )
        struct Stopped: Error {}
        /// Whether a turn is available now. Asking takes none.
        func isReady() async -> Bool {
            (try? await client.inTurn(isStopped: Stopper().stopsAfterFirstLook) { _ in true }) ?? false
        }

        for _ in 1...10 { try await client.inTurn { _ in } }
        #expect(await isReady())
        // Three calls for one photo use three turns, also when the work fails.
        await #expect(throws: Stopped.self) {
            try await client.inTurn {
                for _ in 1...3 { _ = try await $0.call("flickr.test.echo") }
                throw Stopped()
            }
        }
        #expect(await isReady())
        // An edit of a single photo never waits, but counts.
        try await client.inTurn(waits: false) { _ = try await $0.call("flickr.test.echo") }
        #expect(await !isReady())
        try await client.inTurn(waits: false) { _ = try await $0.call("flickr.test.echo") }
        #expect(await !isReady())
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

    @Test("buildRequest separates oauth_* into Authorization header and excludes them from query/body")
    func oauthHeaderSeparation() throws {
        let signed = OAuth1.sign(
            httpMethod: "GET",
            url: FlickrClient.restEndpoint,
            params: ["method": "flickr.test.login", "format": "json", "nojsoncallback": "1"],
            consumerKey: creds.key,
            consumerSecret: creds.secret,
            token: token.token,
            tokenSecret: token.secret
        )

        let getReq = try FlickrClient.buildRequest(url: FlickrClient.restEndpoint, httpMethod: "GET", params: signed)
        let authHeader = try #require(getReq.value(forHTTPHeaderField: "Authorization"))
        #expect(authHeader.hasPrefix("OAuth "))
        #expect(authHeader.contains("oauth_consumer_key="))
        #expect(authHeader.contains("oauth_signature="))
        #expect(authHeader.contains("oauth_token="))
        let query = getReq.url?.query ?? ""
        #expect(!query.contains("oauth_"))
        #expect(query.contains("method=flickr.test.login"))

        let postReq = try FlickrClient.buildRequest(url: FlickrClient.restEndpoint, httpMethod: "POST", params: signed)
        let postAuth = try #require(postReq.value(forHTTPHeaderField: "Authorization"))
        #expect(postAuth.hasPrefix("OAuth "))
        let body = readBody(of: postReq)
        #expect(!body.contains("oauth_"))
        #expect(body.contains("method=flickr.test.login"))

        // Unsigned request omits Authorization header and keeps api_key in query.
        let unsignedReq = try FlickrClient.buildRequest(
            url: FlickrClient.restEndpoint,
            httpMethod: "GET",
            params: ["api_key": creds.key, "method": "flickr.test.echo"]
        )
        #expect(unsignedReq.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(unsignedReq.url?.query?.contains("api_key=") == true)
    }

    @Test("retries transient URLErrors on GET, never retries TLS failures or POST")
    func urlErrorRetryPolicy() async throws {
        // GET retries transient .timedOut and succeeds.
        let getAttempts = Mutex(0)
        let retrySession = MockURLProtocol.makeSession { request in
            let count = getAttempts.withLock { v -> Int in v += 1; return v }
            if count == 1 {
                throw URLError(.timedOut)
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok","user":{"id":"42@N00","username":{"_content":"tim"}}}"#.utf8))
        }
        let getClient = FlickrClient(app: creds, token: token, permission: .read, session: retrySession)
        let login = try await getClient.verifyLogin()
        #expect(login.userID == "42@N00")
        #expect(getAttempts.withLock { $0 } == 2)

        // TLS error (.secureConnectionFailed) must NEVER be retried.
        let tlsAttempts = Mutex(0)
        let tlsSession = MockURLProtocol.makeSession { _ in
            tlsAttempts.withLock { $0 += 1 }
            throw URLError(.secureConnectionFailed)
        }
        let tlsClient = FlickrClient(app: creds, token: token, permission: .read, session: tlsSession)
        do {
            _ = try await tlsClient.verifyLogin()
            Issue.record("expected TLS error")
        } catch let error as URLError {
            #expect(error.code == .secureConnectionFailed)
        }
        #expect(tlsAttempts.withLock { $0 } == 1)

        // POST must NEVER be retried even on transient .timedOut.
        let postAttempts = Mutex(0)
        let postSession = MockURLProtocol.makeSession { _ in
            postAttempts.withLock { $0 += 1 }
            throw URLError(.timedOut)
        }
        let postClient = FlickrClient(app: creds, token: token, permission: .write, session: postSession)
        do {
            try await postClient.setMeta(photoID: "1", title: "T", description: "D")
            Issue.record("expected timeout error")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        #expect(postAttempts.withLock { $0 } == 1)
    }

    @Test("checkTokenPermission parses effective scope from flickr.auth.oauth.checkToken")
    func checkTokenPermission() async throws {
        let session = MockURLProtocol.makeSession { request in
            let query = OAuth1.parseFormEncoded(request.url?.query ?? "")
            #expect(query["method"] == "flickr.auth.oauth.checkToken")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("oauth_token=") == true)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok","oauth":{"perms":{"_content":"write"}}}"#.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .read, session: session)
        let perm = try await client.checkTokenPermission()
        #expect(perm == .write)
    }

    @Test("setLocation rejects invalid GPS coordinates and formats valid ones in POSIX locale")
    func setLocationValidation() async throws {
        let captured = Mutex<[String: String]>([:])
        let session = MockURLProtocol.makeSession { request in
            captured.withLock { $0 = OAuth1.parseFormEncoded(readBody(of: request)) }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"stat":"ok"}"#.utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)

        for (lat, lon) in [(Double.nan, 0.0), (0.0, Double.infinity), (91.0, 0.0), (0.0, -181.0)] {
            do {
                try await client.setLocation(photoID: "1", latitude: lat, longitude: lon)
                Issue.record("expected invalid coordinates error for (\(lat), \(lon))")
            } catch let FlickrError.malformedResponse(msg) {
                #expect(msg.contains("Invalid GPS coordinates"))
            }
        }

        try await client.setLocation(photoID: "1", latitude: 35.6762, longitude: 139.6503)
        let params = captured.withLock { $0 }
        #expect(params["lat"] == "35.676200")
        #expect(params["lon"] == "139.650300")
    }

    @Test("upload rejects symlinks and cleanupStaleUploadTempFiles removes only stale staging files")
    func uploadSymlinkAndTempCleanup() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-upload-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let target = tempDir.appendingPathComponent("real.jpg")
        try Data("jpeg".utf8).write(to: target)
        let symlink = tempDir.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

        let session = MockURLProtocol.makeSession { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("<rsp stat='ok'><photoid>1</photoid></rsp>".utf8))
        }
        let client = FlickrClient(app: creds, token: token, permission: .write, session: session)

        do {
            _ = try await client.upload(fileURL: symlink, options: UploadOptions())
            Issue.record("expected symlink rejection")
        } catch let FlickrError.malformedResponse(detail) {
            #expect(detail.contains("symlink"))
        }

        // Verify stale temp file cleanup
        let stale = tempDir.appendingPathComponent("flickrino-upload-old.body")
        let fresh = tempDir.appendingPathComponent("flickrino-upload-new.body")
        let unrelated = tempDir.appendingPathComponent("other.body")
        try Data("old".utf8).write(to: stale)
        try Data("new".utf8).write(to: fresh)
        try Data("keep".utf8).write(to: unrelated)
        let twoHoursAgo = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: unrelated.path)

        FlickrClient.cleanupStaleUploadTempFiles(in: tempDir, olderThan: 3600)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test("FlickrError redacts sensitive tokens and API keys in errorDescription")
    func errorRedaction() {
        let httpErr = FlickrError.http(
            status: 401,
            body: "oauth_token_secret=supersecret&oauth_token=tok123 Authorization: Bearer eyJhbGciOiJIUzI1NiJ9 sk-ant-secretkey123456"
        )
        let desc = httpErr.errorDescription ?? ""
        #expect(!desc.contains("supersecret"))
        #expect(!desc.contains("tok123"))
        #expect(!desc.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!desc.contains("sk-ant-secretkey123456"))
        #expect(desc.contains("[REDACTED]"))
    }

    @Test("RetryPolicy parses numeric and HTTP-date Retry-After headers and jitters backoff")
    func retryPolicyParsingAndJitter() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(RetryPolicy.parseRetryAfter("2.5", now: now) == 2.5)
        #expect(RetryPolicy.parseRetryAfter("-5", now: now) == nil)

        let future = now.addingTimeInterval(12)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let parsed = RetryPolicy.parseRetryAfter(formatter.string(from: future), now: now)
        #expect(parsed != nil && abs((parsed ?? 0) - 12) < 1.5)

        for _ in 0..<20 {
            let d = RetryPolicy.backoffDelay(attempt: 1, baseSeconds: 1.0)
            let secs = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
            #expect(secs >= 1.5 && secs <= 2.5)
        }
    }

    @Test("AuthService sends OAuth params in Authorization header and redacts error bodies")
    func authServiceHeaderAndRedaction() async throws {
        let capturedRequest = Mutex<URLRequest?>(nil)
        let session = MockURLProtocol.makeSession { request in
            capturedRequest.withLock { $0 = request }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("oauth_token=reqtok&oauth_token_secret=reqsec&oauth_callback_confirmed=true".utf8))
        }
        let pending = try await AuthService.begin(
            app: creds,
            permission: .write,
            useLoopback: false,
            session: session
        )
        #expect(pending.requestToken == "reqtok")
        #expect(pending.requestSecret == "reqsec")

        let req = try #require(capturedRequest.withLock { $0 })
        #expect(req.url?.query == nil)
        let authHeader = try #require(req.value(forHTTPHeaderField: "Authorization"))
        #expect(authHeader.hasPrefix("OAuth "))
        #expect(authHeader.contains(#"oauth_callback="oob""#))

        // Error response body containing secrets must be redacted.
        let failSession = MockURLProtocol.makeSession { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, Data("oauth_problem=signature_invalid&oauth_token_secret=leakedSecret".utf8))
        }
        do {
            _ = try await AuthService.complete(app: creds, pending: pending, verifier: "123", session: failSession)
            Issue.record("expected HTTP error")
        } catch let error as FlickrError {
            #expect(!(error.errorDescription ?? "").contains("leakedSecret"))
        }
    }

    @Test("LoopbackServer validates Host headers, HTTP method, security headers, and callback matcher")
    func loopbackHardening() async throws {
        // Static Host & method validation unit checks
        #expect(LoopbackServer.requestMethod(fromRequestLine: "GET /callback HTTP/1.1\r\n") == "GET")
        #expect(LoopbackServer.requestMethod(fromRequestLine: "POST /callback HTTP/1.1\r\n") == "POST")
        #expect(LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n", port: 54321))
        #expect(LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: localhost:54321\r\n\r\n", port: 54321))
        #expect(LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: [::1]:54321\r\n\r\n", port: 54321))
        #expect(LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: 54321))
        #expect(LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\n\r\n", port: 54321))
        #expect(!LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: evil.com:54321\r\n\r\n", port: 54321))
        #expect(!LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: localhost.evil.com:54321\r\n\r\n", port: 54321))
        #expect(!LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: 127.0.0.1:9999\r\n\r\n", port: 54321))
        #expect(!LoopbackServer.isValidHostHeader("GET /callback HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: evil.com\r\n\r\n", port: 54321))

        // End-to-end LoopbackServer state machine & HTTP response verification (works in sandboxed environments).
        let server = LoopbackServer()
        defer { server.stop() }
        let testPort: UInt16 = 54321

        let waitTask = Task {
            try await server.waitForCallback(timeout: 10, matching: { $0["oauth_token"] == "expected-tok" })
        }
        try await Task.sleep(for: .milliseconds(30))

        // 1. Non-GET method -> 405 Method Not Allowed
        let postResp = server.processRequest(
            "POST /callback?oauth_token=expected-tok&oauth_verifier=v1 HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n",
            port: testPort
        )
        #expect(postResp.statusCode == 405)
        #expect(postResp.headers["Allow"] == "GET")

        // 2. DNS-rebinding Host header -> 403 Forbidden
        let rebindResp = server.processRequest(
            "GET /callback?oauth_token=expected-tok&oauth_verifier=v1 HTTP/1.1\r\nHost: evil.com:54321\r\n\r\n",
            port: testPort
        )
        #expect(rebindResp.statusCode == 403)

        // 3. Non-callback path -> 404 Not Found
        let notFoundResp = server.processRequest(
            "GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n",
            port: testPort
        )
        #expect(notFoundResp.statusCode == 404)

        // 4. Mismatched oauth_token -> 400 Bad Request, must NOT abort active auth wait!
        let badMatchResp = server.processRequest(
            "GET /callback?oauth_token=wrong&oauth_verifier=evil HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n",
            port: testPort
        )
        #expect(badMatchResp.statusCode == 400)
        #expect(badMatchResp.matchedParams == nil)

        // 5. Genuine matching callback -> 200 OK with security headers and resolved params
        let okResp = server.processRequest(
            "GET /callback?oauth_token=expected-tok&oauth_verifier=good-verifier HTTP/1.1\r\nHost: 127.0.0.1:54321\r\n\r\n",
            port: testPort
        )
        #expect(okResp.statusCode == 200)
        #expect(okResp.headers["Cache-Control"] == "no-store")
        #expect(okResp.headers["Pragma"] == "no-cache")
        #expect(okResp.headers["Referrer-Policy"] == "no-referrer")
        #expect(okResp.headers["X-Frame-Options"] == "DENY")
        #expect(okResp.headers["Content-Security-Policy"] == "default-src 'none'; style-src 'unsafe-inline'")
        #expect(okResp.body.contains("You're signed in"))

        let received = try await waitTask.value
        #expect(received["oauth_token"] == "expected-tok")
        #expect(received["oauth_verifier"] == "good-verifier")

        // 6. Google OAuth `code` parameter is also treated as a successful sign-in page
        let googleServer = LoopbackServer()
        defer { googleServer.stop() }
        let googleResp = googleServer.evaluateRequest(
            "GET /callback?code=4%2F0AfJoh&state=abc HTTP/1.1\r\nHost: localhost:54321\r\n\r\n",
            port: testPort
        )
        #expect(googleResp.statusCode == 200)
        #expect(googleResp.body.contains("You're signed in"))
        #expect(googleResp.matchedParams?["code"] == "4/0AfJoh")
    }
}

/// Lets a wait look once, and then stops it.
private final class Stopper: Sendable {
    private let looks = Mutex(0)
    var stopsAfterFirstLook: @Sendable () -> Bool {
        { self.looks.withLock { $0 += 1; return $0 > 1 } }
    }
}
