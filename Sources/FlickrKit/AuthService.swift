import Foundation

/// Drives Flickr's three-legged OAuth 1.0a handshake.
public enum AuthService {
    static let requestTokenURL = "https://www.flickr.com/services/oauth/request_token"
    static let authorizeURL = "https://www.flickr.com/services/oauth/authorize"
    static let accessTokenURL = "https://www.flickr.com/services/oauth/access_token"

    /// Leg one and two: swap the app secret for a request token, then build the
    /// URL the user has to visit to approve it.
    public struct Pending: Sendable {
        public let requestToken: String
        public let requestSecret: String
        public let authorizeURL: URL
        public let server: LoopbackServer?
        public let permission: FlickrPermission
    }

    /// - Parameter useLoopback: when false, uses Flickr's out-of-band mode, where
    ///   the site shows a nine-digit code for the user to type in. Needed for API
    ///   keys registered as desktop apps, which reject custom callback URLs.
    public static func begin(
        app: FlickrAppCredentials,
        permission: FlickrPermission,
        useLoopback: Bool,
        session: URLSession = HardenedSession.api
    ) async throws -> Pending {
        guard app.isFilled else { throw FlickrError.notConfigured }

        var server: LoopbackServer?
        var callback = "oob"
        if useLoopback {
            let listener = LoopbackServer()
            try await listener.start()
            server = listener
            callback = listener.callbackURL
        }

        let signed = OAuth1.sign(
            httpMethod: "GET",
            url: requestTokenURL,
            params: ["oauth_callback": callback],
            consumerKey: app.key,
            consumerSecret: app.secret
        )

        let body: String
        do {
            body = try await get(requestTokenURL, params: signed, session: session)
        } catch {
            server?.stop()
            throw error
        }

        let fields = OAuth1.parseFormEncoded(body)
        guard let token = fields["oauth_token"], let secret = fields["oauth_token_secret"] else {
            server?.stop()
            let detail = HardenedSession.redactSensitiveText(fields["oauth_problem"] ?? body)
            throw FlickrError.oauth(detail)
        }

        guard var components = URLComponents(string: authorizeURL) else {
            server?.stop()
            throw FlickrError.malformedResponse("invalid authorize URL")
        }
        components.queryItems = [
            URLQueryItem(name: "oauth_token", value: token),
            URLQueryItem(name: "perms", value: permission.rawValue),
        ]
        guard let builtAuthorizeURL = components.url else {
            server?.stop()
            throw FlickrError.malformedResponse("could not build authorize URL")
        }

        return Pending(
            requestToken: token,
            requestSecret: secret,
            authorizeURL: builtAuthorizeURL,
            server: server,
            permission: permission
        )
    }

    /// Leg three: trade the approved request token for a long-lived access token.
    public static func complete(
        app: FlickrAppCredentials,
        pending: Pending,
        verifier: String,
        session: URLSession = HardenedSession.api
    ) async throws -> FlickrAccessToken {
        let signed = OAuth1.sign(
            httpMethod: "GET",
            url: accessTokenURL,
            params: ["oauth_verifier": verifier.trimmingCharacters(in: .whitespacesAndNewlines)],
            consumerKey: app.key,
            consumerSecret: app.secret,
            token: pending.requestToken,
            tokenSecret: pending.requestSecret
        )

        let body = try await get(accessTokenURL, params: signed, session: session)
        let fields = OAuth1.parseFormEncoded(body)
        guard let token = fields["oauth_token"],
              let secret = fields["oauth_token_secret"],
              let userID = fields["user_nsid"] else {
            let detail = HardenedSession.redactSensitiveText(fields["oauth_problem"] ?? body)
            throw FlickrError.oauth(detail)
        }

        return FlickrAccessToken(
            token: token,
            secret: secret,
            userID: userID,
            username: fields["username"] ?? "",
            fullName: fields["fullname"] ?? ""
        )
    }

    /// Waits for the browser redirect and finishes the handshake in one step.
    public static func completeViaLoopback(
        app: FlickrAppCredentials,
        pending: Pending,
        session: URLSession = HardenedSession.api
    ) async throws -> FlickrAccessToken {
        guard let server = pending.server else {
            throw FlickrError.oauth("no callback listener is running")
        }
        defer { server.stop() }

        let expectedToken = pending.requestToken
        let params = try await server.waitForCallback(matching: { $0["oauth_token"] == expectedToken })
        guard let verifier = params["oauth_verifier"] else {
            throw FlickrError.oauth("Flickr did not return a verifier")
        }
        guard params["oauth_token"] == expectedToken else {
            throw FlickrError.oauth("callback token did not match the request token")
        }
        return try await complete(app: app, pending: pending, verifier: verifier, session: session)
    }

    private static func get(_ url: String, params: [String: String], session: URLSession) async throws -> String {
        let request = try FlickrClient.buildRequest(url: url, httpMethod: "GET", params: params)
        let (data, response) = try await HardenedSession.boundedData(
            for: request,
            session: session,
            maxBytes: 1 * 1024 * 1024
        )
        let body = String(decoding: data, as: UTF8.self)
        guard let http = response as? HTTPURLResponse else {
            throw FlickrError.malformedResponse("no HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FlickrError.http(
                status: http.statusCode,
                body: HardenedSession.redactSensitiveText(body)
            )
        }
        return body
    }
}
