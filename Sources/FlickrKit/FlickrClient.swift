import Foundation

/// Talks to Flickr's REST endpoint. Value type, so it is safe to hand around and
/// cheap to rebuild whenever credentials change.
public struct FlickrClient: Sendable {
    public static let restEndpoint = "https://www.flickr.com/services/rest/"
    public static let uploadEndpoint = "https://up.flickr.com/services/upload/"

    public var app: FlickrAppCredentials
    public var token: FlickrAccessToken?
    public var permission: FlickrPermission

    /// Short REST calls. Its overall deadline is far too tight for moving whole files.
    let session: URLSession
    /// Originals and video streams: long deadline, redirects allowed within Flickr's media hosts.
    let downloadSession: URLSession
    /// Photo and video uploads: long deadline, no redirects.
    let uploadSession: URLSession

    private let pacerOverride: CallPacer?
    private var counter: CallCounter?

    private static let retryableURLErrorCodes: Set<URLError.Code> = [
        .timedOut,
        .networkConnectionLost,
        .cannotConnectToHost,
        .dnsLookupFailed,
    ]

    /// - Parameters:
    ///   - session: when supplied (tests), carries REST calls and file transfers alike.
    ///   - bulkPacer: when supplied (tests), paces large jobs whatever the key.
    public init(
        app: FlickrAppCredentials,
        token: FlickrAccessToken? = nil,
        permission: FlickrPermission = .read,
        session: URLSession? = nil,
        bulkPacer: CallPacer? = nil
    ) {
        self.app = app
        self.token = token
        self.permission = permission
        self.session = session ?? HardenedSession.api
        self.downloadSession = session ?? HardenedSession.download
        self.uploadSession = session ?? HardenedSession.upload
        self.pacerOverride = bulkPacer
    }

    public var isAuthenticated: Bool { token != nil }

    public var userID: String? { token?.userID }

    // MARK: - Sharing the Hourly Limit

    /// Flickr allows a key 3,600 calls an hour, for everyone who uses it together. With the key that came
    /// with the app, one person's large jobs share this pace, which is a quarter of that. The burst lets
    /// everyday edits go ahead at once.
    static let sharedKeyPacer = CallPacer(interval: .seconds(4), burst: 100)

    /// What paces jobs that make calls for each of many photos. Someone's own key is theirs to use up.
    var bulkPacer: CallPacer? { pacerOverride ?? Self.pacer(for: app, builtIn: .builtIn) }

    static func pacer(for app: FlickrAppCredentials, builtIn: FlickrAppCredentials) -> CallPacer? {
        builtIn.isFilled && app == builtIn ? sharedKeyPacer : nil
    }

    /// Whether jobs over many photos may have to wait between them.
    public var isPaced: Bool { bulkPacer != nil }

    /// About how long a job over this many photos has to take, or `nil` if it can go ahead at full speed.
    public func pacedDuration(forPhotos count: Int) -> Duration? {
        guard let bulkPacer, count > bulkPacer.burst else { return nil }
        return bulkPacer.interval * (count - bulkPacer.burst)
    }

    /// About how long this many calls have to take now, or `nil` if they can go ahead at full speed.
    public func pacedDuration(forCalls count: Int) async -> Duration? {
        guard let bulkPacer else { return nil }
        let duration = await bulkPacer.duration(ofCalls: count)
        return duration > .zero ? duration : nil
    }

    /// Does the work on one photo of a larger job when its turn comes, and counts the calls it makes.
    ///
    /// It waits before the work starts, never in the middle, so that stopping can't leave a photo half
    /// changed and nothing read for an edit gets old before it is used.
    /// - Parameter waits: `false` for something the user does to a single photo, which is only counted.
    public func inTurn<Value: Sendable>(
        waits: Bool = true,
        isStopped: @Sendable () -> Bool = { false },
        _ work: @Sendable (FlickrClient) async throws -> Value
    ) async throws -> Value {
        guard let bulkPacer else { return try await work(self) }
        if waits { try await bulkPacer.waitForTurn(isStopped: isStopped) }
        let counter = CallCounter()
        var client = self
        client.counter = counter
        let result: Result<Value, Error>
        do {
            result = .success(try await work(client))
        } catch {
            result = .failure(error)
        }
        await bulkPacer.count(counter.count - (waits ? 1 : 0))
        return try result.get()
    }

    func requireToken() throws -> FlickrAccessToken {
        guard let token else { throw FlickrError.notAuthenticated }
        return token
    }

    func require(_ needed: FlickrPermission) throws {
        let ranking: [FlickrPermission] = [.read, .write, .delete]
        guard let have = ranking.firstIndex(of: permission),
              let want = ranking.firstIndex(of: needed),
              have >= want else {
            throw FlickrError.permissionRequired(needed)
        }
    }

    // MARK: - Calling

    /// Invokes a `flickr.*` method. Signs the request when an access token is present,
    /// which is required for anything touching private photos or making changes.
    ///
    /// Empty string values are preserved intentionally so write methods like `setMeta`
    /// and `setTags` can clear descriptions or remove all tags.
    @discardableResult
    public func call(
        _ method: String,
        _ parameters: [String: String] = [:],
        httpMethod: String = "GET"
    ) async throws -> JSONValue {
        try await callWithDate(method, parameters, httpMethod: httpMethod).json
    }

    /// Like `call`, plus the time on Flickr's own clock when it answered.
    func callWithDate(
        _ method: String,
        _ parameters: [String: String] = [:],
        httpMethod: String = "GET"
    ) async throws -> (json: JSONValue, serverDate: Date?) {
        counter?.add()
        var params = parameters
        params["method"] = method
        params["format"] = "json"
        params["nojsoncallback"] = "1"

        let upperMethod = httpMethod.uppercased()
        let isRead = upperMethod == "GET"
        let maxAttempts = 3
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()

            let request: URLRequest
            if let token {
                let signed = OAuth1.sign(
                    httpMethod: upperMethod,
                    url: Self.restEndpoint,
                    params: params,
                    consumerKey: app.key,
                    consumerSecret: app.secret,
                    token: token.token,
                    tokenSecret: token.secret
                )
                request = try Self.buildRequest(url: Self.restEndpoint, httpMethod: upperMethod, params: signed)
            } else {
                var unsigned = params
                unsigned["api_key"] = app.key
                request = try Self.buildRequest(url: Self.restEndpoint, httpMethod: upperMethod, params: unsigned)
            }

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await HardenedSession.boundedData(
                    for: request,
                    session: session,
                    maxBytes: 16 * 1024 * 1024
                )
            } catch let urlError as URLError
                where isRead && Self.retryableURLErrorCodes.contains(urlError.code) && attempt + 1 < maxAttempts {
                lastError = urlError
                try await Task.sleep(for: RetryPolicy.backoffDelay(attempt: attempt))
                continue
            }

            guard let http = response as? HTTPURLResponse else {
                throw FlickrError.malformedResponse("no HTTP response")
            }

            // Flickr turns a 429 away before doing anything. After any other failure a change may
            // already have been made, so sending it again could make it twice.
            let isRetryable = http.statusCode == 429 || (isRead && (500...504).contains(http.statusCode))
            if isRetryable, attempt + 1 < maxAttempts {
                let safeBody = HardenedSession.redactSensitiveText(String(decoding: data, as: UTF8.self))
                lastError = FlickrError.http(status: http.statusCode, body: safeBody)
                try await Task.sleep(for: RetryPolicy.delay(for: http, attempt: attempt))
                continue
            }

            guard (200..<300).contains(http.statusCode) else {
                let safeBody = HardenedSession.redactSensitiveText(String(decoding: data, as: UTF8.self))
                throw FlickrError.http(status: http.statusCode, body: safeBody)
            }

            let json = try JSONValue(data: data)
            guard let stat = json["stat"].string else {
                let safeExcerpt = HardenedSession.redactSensitiveText(String(decoding: data.prefix(300), as: UTF8.self))
                throw FlickrError.malformedResponse(safeExcerpt)
            }
            guard stat == "ok" else {
                let error = FlickrError.api(
                    code: json["code"].int ?? -1,
                    message: json["message"].string ?? "unknown"
                )
                if isRead, json["code"].int == Self.serviceUnavailableCode, attempt + 1 < maxAttempts {
                    lastError = error
                    try await Task.sleep(for: RetryPolicy.delay(for: http, attempt: attempt))
                    continue
                }
                throw error
            }
            return (json, Self.serverDate(from: http))
        }

        throw lastError ?? FlickrError.malformedResponse("request failed")
    }

    private static let serviceUnavailableCode = 105

    /// Reads the HTTP `Date` header (RFC 9110 §5.6.7).
    static func serverDate(from response: HTTPURLResponse) -> Date? {
        guard let raw = response.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: raw)
    }

    /// Builds a `URLRequest` sending `oauth_*` parameters in the RFC 5849 §3.5.1
    /// `Authorization` header and non-OAuth parameters in the GET query or POST form body.
    static func buildRequest(url: String, httpMethod: String, params: [String: String]) throws -> URLRequest {
        let oauthParams = params.filter { $0.key.hasPrefix("oauth_") }
        let payloadParams = params.filter { !$0.key.hasPrefix("oauth_") }
        let upperMethod = httpMethod.uppercased()
        let encodedPayload = OAuth1.query(from: payloadParams)

        var request: URLRequest
        if upperMethod == "GET" {
            let target = encodedPayload.isEmpty ? url : "\(url)?\(encodedPayload)"
            guard let requestURL = URL(string: target) else {
                throw FlickrError.malformedResponse("invalid request URL")
            }
            request = URLRequest(url: requestURL)
            request.httpMethod = "GET"
        } else {
            guard let requestURL = URL(string: url) else {
                throw FlickrError.malformedResponse("invalid request URL")
            }
            request = URLRequest(url: requestURL)
            request.httpMethod = upperMethod
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(encodedPayload.utf8)
        }

        if !oauthParams.isEmpty {
            request.setValue(OAuth1.authorizationHeader(params: oauthParams), forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Verifies the stored token still works and reports who it belongs to.
    public func verifyLogin() async throws -> (userID: String, username: String) {
        let json = try await call("flickr.test.login")
        return (
            json["user"]["id"].string ?? "",
            json["user"]["username"].content ?? ""
        )
    }
}
