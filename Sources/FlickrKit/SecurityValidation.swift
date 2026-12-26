import Foundation

/// Centralized URL, TLS/session, filesystem permission, and numeric safety helpers
/// shared across `FlickrKit` and `Flickrino`.
public enum URLValidator {
    public enum LocalServerResult: Sendable, Equatable {
        case validLoopback(URL)
        case validRemoteHTTPS(URL)
        case invalid(String)

        public var url: URL? {
            switch self {
            case let .validLoopback(url), let .validRemoteHTTPS(url):
                return url
            case .invalid:
                return nil
            }
        }
    }

    private static let flickrMediaSuffixes = [
        "staticflickr.com",
        "flickr.com",
    ]

    private static let flickrVideoSuffixes = [
        "staticflickr.com",
        "flickr.com",
        "yimg.com",
    ]

    private static let flickrWebHosts: Set<String> = [
        "www.flickr.com",
        "flickr.com",
    ]

    public static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost"
            || lower == "127.0.0.1"
            || lower == "::1"
            || lower == "[::1]"
    }

    private static func hostMatches(_ host: String, suffixes: [String]) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !lower.isEmpty else { return false }
        return suffixes.contains { suffix in
            lower == suffix || lower.hasSuffix(".\(suffix)")
        }
    }

    /// Validates that a URL is HTTPS, has no embedded credentials, and targets Flickr's media domains.
    public static func isValidFlickrMediaURL(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
              comps.scheme?.lowercased() == "https",
              comps.user == nil, comps.password == nil,
              let host = comps.host,
              hostMatches(host, suffixes: flickrMediaSuffixes)
        else { return false }
        return true
    }

    /// Validates that a video stream URL is HTTPS, has no embedded credentials, and targets Flickr/Yahoo media domains.
    public static func isValidFlickrVideoURL(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
              comps.scheme?.lowercased() == "https",
              comps.user == nil, comps.password == nil,
              let host = comps.host,
              hostMatches(host, suffixes: flickrVideoSuffixes)
        else { return false }
        return true
    }

    /// Validates a user-openable Flickr web URL (`https://www.flickr.com/...`).
    public static func isValidFlickrWebURL(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
              comps.scheme?.lowercased() == "https",
              comps.user == nil, comps.password == nil,
              let host = comps.host?.lowercased(),
              flickrWebHosts.contains(host)
        else { return false }
        return true
    }

    /// Safely constructs `https://www.flickr.com/photos/<owner>/<photoID>` without raw string path injection.
    public static func buildFlickrPhotoWebURL(owner: String, photoID: String) -> URL? {
        guard NumericGuards.isSafeFlickrPathComponent(owner),
              NumericGuards.isNumericID(photoID)
        else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "www.flickr.com"
        comps.path = "/photos/\(owner)/\(photoID)"
        guard let url = comps.url, isValidFlickrWebURL(url) else { return nil }
        return url
    }

    /// Safely constructs `https://www.flickr.com/photos/<userID>/albums/<albumID>`.
    public static func buildFlickrAlbumWebURL(userID: String, albumID: String) -> URL? {
        guard NumericGuards.isSafeFlickrPathComponent(userID),
              NumericGuards.isNumericID(albumID)
        else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "www.flickr.com"
        comps.path = "/photos/\(userID)/albums/\(albumID)"
        guard let url = comps.url, isValidFlickrWebURL(url) else { return nil }
        return url
    }

    /// Safely builds an Apple Maps link with validated WGS-84 coordinates and properly encoded query items.
    public static func buildAppleMapsURL(latitude: Double, longitude: Double, label: String) -> URL? {
        guard NumericGuards.isValidCoordinate(latitude: latitude, longitude: longitude) else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "maps.apple.com"
        comps.path = "/"
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        comps.queryItems = [
            URLQueryItem(
                name: "ll",
                value: String(format: "%.6f,%.6f", locale: Locale(identifier: "en_US_POSIX"), latitude, longitude)
            ),
            URLQueryItem(name: "q", value: cleanLabel.isEmpty ? "Photo" : String(cleanLabel.prefix(120))),
        ]
        return comps.url
    }

    /// Validates a user-configured OpenAI-compatible local AI server base URL.
    ///
    /// - `http://` is permitted strictly for loopback hosts (`127.0.0.1`, `localhost`, `::1`).
    /// - Non-loopback hosts require `https://` and explicit opt-in (`allowRemoteHTTPS: true`) before sending photos.
    /// - Rejects non-HTTP schemes (`file://`, etc.), embedded credentials, queries, and fragments.
    public static func validateLocalServerURL(_ raw: String, allowRemoteHTTPS: Bool = true) -> LocalServerResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid("Enter a local server URL (for example, http://127.0.0.1:11434/v1).")
        }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return .invalid("Server URL must start with http:// (localhost only) or https://.")
        }
        guard comps.user == nil, comps.password == nil else {
            return .invalid("Server URL must not contain embedded credentials.")
        }
        guard comps.query == nil, comps.fragment == nil else {
            return .invalid("Server URL must not include query parameters or fragments.")
        }
        guard let host = comps.host, !host.isEmpty else {
            return .invalid("Server URL is missing a valid host.")
        }
        guard let url = comps.url else {
            return .invalid("Server URL is malformed.")
        }

        if isLoopbackHost(host) {
            return .validLoopback(url)
        }
        if scheme == "http" {
            return .invalid("Cleartext http:// is only allowed for local loopback hosts (127.0.0.1, localhost, ::1). Use https:// for remote servers.")
        }
        if !allowRemoteHTTPS {
            return .invalid("Remote HTTPS server requires explicit confirmation in Settings → AI.")
        }
        return .validRemoteHTTPS(url)
    }

    /// Validates a Gemini model identifier (stripping an optional `"models/"` prefix).
    public static func validatedGeminiModelName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.hasPrefix("models/") ? String(trimmed.dropFirst(7)) : trimmed
        guard !name.isEmpty, name.count <= 128, !name.contains("..") else { return nil }
        guard let first = name.first, first.isASCII && (first.isLetter || first.isNumber) else { return nil }
        let ok = name.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-")
        }
        return ok ? name : nil
    }
}

/// Hardened ephemeral `URLSession` factories that disable persistent `URLCache`, shared cookies,
/// and uncontrolled HTTP redirects (preventing `x-api-key` / `x-goog-api-key` header leaks and SSRF).
public enum HardenedSession {
    private final class RedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        let allowRedirect: (@Sendable (URL) -> Bool)?

        init(allowRedirect: (@Sendable (URL) -> Bool)?) {
            self.allowRedirect = allowRedirect
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let allowRedirect, let target = request.url, allowRedirect(target) else {
                completionHandler(nil)
                return
            }
            var sanitized = request
            // Never forward custom or standard auth headers across redirects.
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "x-api-key")
            sanitized.setValue(nil, forHTTPHeaderField: "x-goog-api-key")
            completionHandler(sanitized)
        }
    }

    /// Ephemeral session for authenticated REST & OAuth calls (blocks all HTTP redirects).
    public static let api: URLSession = makeSession(
        timeoutForRequest: 30,
        timeoutForResource: 300,
        maxConnectionsPerHost: 6,
        allowRedirect: nil
    )

    /// Ephemeral session for AI vision inference calls (longer timeouts, blocks all redirects).
    public static let vision: URLSession = makeSession(
        timeoutForRequest: 120,
        timeoutForResource: 600,
        maxConnectionsPerHost: 4,
        allowRedirect: nil
    )

    /// Ephemeral session for Flickr image/media downloads (permits redirects only within Flickr media domains).
    public static let media: URLSession = makeSession(
        timeoutForRequest: 30,
        timeoutForResource: 300,
        maxConnectionsPerHost: 12,
        waitsForConnectivity: true,
        allowRedirect: { URLValidator.isValidFlickrVideoURL($0) }
    )

    /// Longest a single original, video, or upload may take end to end. `timeoutForRequest` still ends
    /// a stalled transfer; this only has to be generous enough for multi-gigabyte files on slow links.
    static let maxTransferDuration: TimeInterval = 24 * 60 * 60

    /// Ephemeral session for full-size downloads (permits redirects only within Flickr media domains).
    public static let download: URLSession = makeSession(
        timeoutForRequest: 60,
        timeoutForResource: maxTransferDuration,
        maxConnectionsPerHost: 6,
        allowRedirect: { URLValidator.isValidFlickrVideoURL($0) }
    )

    /// Ephemeral session for uploads. Blocks all redirects, because the body carries OAuth parameters.
    public static let upload: URLSession = makeSession(
        timeoutForRequest: 300,
        timeoutForResource: maxTransferDuration,
        maxConnectionsPerHost: 4,
        allowRedirect: nil
    )

    public static func makeSession(
        timeoutForRequest: TimeInterval = 30,
        timeoutForResource: TimeInterval = 300,
        maxConnectionsPerHost: Int = 6,
        waitsForConnectivity: Bool = false,
        allowRedirect: (@Sendable (URL) -> Bool)? = nil
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.timeoutIntervalForRequest = timeoutForRequest
        config.timeoutIntervalForResource = timeoutForResource
        config.waitsForConnectivity = waitsForConnectivity
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let delegate = RedirectPolicyDelegate(allowRedirect: allowRedirect)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    /// `boundedData` for requests that cost money: once sent, one runs to its answer even if the caller
    /// is canceled, so that a paid answer isn't thrown away.
    static func uninterruptedData(
        for request: URLRequest,
        session: URLSession,
        maxBytes: Int
    ) async throws -> (Data, URLResponse) {
        try await Task { try await boundedData(for: request, session: session, maxBytes: maxBytes) }.value
    }

    /// Reads a response up to `maxBytes` in OS chunks using a per-task delegate, canceling immediately if exceeded.
    public static func boundedData(
        for request: URLRequest,
        session: URLSession,
        maxBytes: Int = 8 * 1024 * 1024
    ) async throws -> (Data, URLResponse) {
        final class Collector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private let maxBytes: Int
            private var response: URLResponse?
            private var buffer = Data()
            private var exceeded = false
            private var canceled = false
            private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
            private var bufferedResult: Result<(Data, URLResponse), Error>?

            init(maxBytes: Int) {
                self.maxBytes = maxBytes
            }

            func start(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
                lock.lock()
                if canceled {
                    lock.unlock()
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let buffered = bufferedResult {
                    bufferedResult = nil
                    lock.unlock()
                    continuation.resume(with: buffered)
                    return
                }
                self.continuation = continuation
                lock.unlock()
                task.resume()
            }

            func cancel(task: URLSessionDataTask) {
                lock.lock()
                canceled = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                task.cancel()
                cont?.resume(throwing: CancellationError())
            }

            private func finish(_ result: Result<(Data, URLResponse), Error>) {
                lock.lock()
                let cont = continuation
                continuation = nil
                if cont == nil, !canceled {
                    bufferedResult = result
                }
                lock.unlock()
                cont?.resume(with: result)
            }

            func urlSession(
                _ session: URLSession,
                dataTask: URLSessionDataTask,
                didReceive response: URLResponse,
                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
            ) {
                if response.expectedContentLength > Int64(maxBytes) {
                    lock.lock()
                    exceeded = true
                    lock.unlock()
                    completionHandler(.cancel)
                    finish(.failure(URLError(.dataLengthExceedsMaximum)))
                    return
                }
                lock.lock()
                self.response = response
                if response.expectedContentLength > 0, response.expectedContentLength <= Int64(maxBytes) {
                    buffer.reserveCapacity(Int(response.expectedContentLength))
                }
                lock.unlock()
                completionHandler(.allow)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                lock.lock()
                if exceeded {
                    lock.unlock()
                    return
                }
                if buffer.count + data.count > maxBytes {
                    exceeded = true
                    lock.unlock()
                    dataTask.cancel()
                    finish(.failure(URLError(.dataLengthExceedsMaximum)))
                    return
                }
                buffer.append(data)
                lock.unlock()
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                lock.lock()
                let wasExceeded = exceeded
                let capturedResponse = response ?? task.response
                let capturedData = buffer
                lock.unlock()

                if wasExceeded {
                    finish(.failure(URLError(.dataLengthExceedsMaximum)))
                } else if let error {
                    finish(.failure(error))
                } else if let capturedResponse {
                    finish(.success((capturedData, capturedResponse)))
                } else {
                    finish(.failure(URLError(.badServerResponse)))
                }
            }
        }

        let collector = Collector(maxBytes: maxBytes)
        let task = session.dataTask(with: request)
        task.delegate = collector
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                collector.start(task: task, continuation: continuation)
            }
        } onCancel: {
            collector.cancel(task: task)
        }
    }

    /// Redacts OAuth tokens, bearer tokens, and common API key patterns from error text before UI display.
    public static func redactSensitiveText(_ raw: String) -> String {
        var result = raw

        // JSON bodies: "access_token": "…"
        let jsonRegex = /(?i)"(oauth_token_secret|oauth_token|oauth_signature|oauth_verifier|oauth_consumer_key|access_token|refresh_token|id_token|client_secret|code_verifier|api_key)"\s*:\s*"(?:[^"\\]|\\.)*"/
        result = result.replacing(jsonRegex) { match in "\"\(match.1)\": \"[REDACTED]\"" }

        // Flickr's `debug_sbs` echoes the signed request with its parameters percent-encoded. This runs
        // first because an encoded value ends at `%26`, which the plain form below would read past.
        let encodedRegex = /(?i)(oauth_token_secret|oauth_token|oauth_signature|oauth_verifier|oauth_consumer_key|access_token|refresh_token|id_token|client_secret|code_verifier|api_key)%3D(?:(?!%26)[^&\s"'])+/
        result = result.replacing(encodedRegex) { match in "\(match.1)%3D[REDACTED]" }

        // Query strings and OAuth headers: oauth_token=… or oauth_token="…"
        let kvRegex = /(?i)(oauth_token_secret|oauth_token|oauth_signature|oauth_verifier|oauth_consumer_key|access_token|refresh_token|id_token|client_secret|code_verifier|api_key)=["']?[^&\s"']+["']?/
        result = result.replacing(kvRegex) { match in "\(match.1)=[REDACTED]" }

        let bearerRegex = /(?i)(Bearer\s+)[A-Za-z0-9._~+\/-]+=*/
        result = result.replacing(bearerRegex) { match in "\(match.1)[REDACTED]" }

        result = result.replacing(/sk-ant-[A-Za-z0-9_-]{8,}/, with: "[REDACTED]")
        result = result.replacing(/\bsk-[A-Za-z0-9_-]{16,}/, with: "[REDACTED]")
        result = result.replacing(/AIza[0-9A-Za-z_-]{16,}/, with: "[REDACTED]")
        // Google OAuth access tokens and client secrets.
        result = result.replacing(/\bya29\.[0-9A-Za-z_-]+/, with: "[REDACTED]")
        result = result.replacing(/\bGOCSPX-[0-9A-Za-z_-]+/, with: "[REDACTED]")
        return result
    }
}

/// Filesystem permission, symlink, and directory containment utilities.
public enum SecureFileIO {
    /// Creates `url` (if missing) with `0o700` permissions and tightens permissions on existing directories.
    public static func ensurePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Sets `0o600` POSIX permissions on a file if it exists.
    public static func enforcePrivateFilePermissions(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Creates an empty file at `url` with `0o600` owner-only permissions.
    @discardableResult
    public static func createPrivateFile(at url: URL) -> Bool {
        FileManager.default.createFile(
            atPath: url.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
    }

    /// Atomically writes `data` to `url` with `0o600` permissions (via a `0o600` staging file in the same directory).
    public static func writePrivateData(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try ensurePrivateDirectory(dir)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard createPrivateFile(at: tmp) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            enforcePrivateFilePermissions(tmp)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            enforcePrivateFilePermissions(url)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// Returns true only when `url` is a local regular file and NOT a symbolic link.
    public static func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    /// Verifies that `target` resolves strictly inside `root` (preventing `../` and symlink escapes).
    public static func isContained(_ target: URL, inside root: URL) -> Bool {
        guard target.isFileURL, root.isFileURL else { return false }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        var resolved = target.resolvingSymlinksInPath().standardizedFileURL
        if !FileManager.default.fileExists(atPath: resolved.path) {
            // Only paths that exist are resolved in full, so `/private/var` would not match `/var`.
            resolved = resolved.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                .appendingPathComponent(resolved.lastPathComponent)
        }
        let canonicalTarget = resolved.path
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        return canonicalTarget.hasPrefix(prefix) || canonicalTarget == canonicalRoot
    }

    /// Restricts an identifier used in filenames to `[A-Za-z0-9_-]`.
    public static func sanitizedIdentifier(_ raw: String, fallback: String = "item") -> String {
        let filtered = String(raw.filter { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }.prefix(64))
        return filtered.isEmpty ? fallback : filtered
    }

    /// Restricts a file extension to lowercase ASCII alphanumerics (max 8 chars).
    public static func sanitizedExtension(_ raw: String, fallback: String = "jpg") -> String {
        let filtered = String(raw.lowercased().filter { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber)
        }.prefix(8))
        return filtered.isEmpty ? fallback : filtered
    }
}

/// Finite numeric, coordinate, and identifier validation helpers preventing Swift runtime traps.
public enum NumericGuards {
    /// Safely converts a `Double` to `Int` without trapping on `NaN`, `±Infinity`, or out-of-range values.
    public static func safeInt(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        // `Double(Int.max)` rounds up to `2^63`, which overflows `Int`; strictly require `< Double(Int.max)`.
        guard value >= Double(Int.min), value < Double(Int.max) else { return nil }
        return Int(value)
    }

    public static func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite
            && (-90.0...90.0).contains(latitude)
            && (-180.0...180.0).contains(longitude)
    }

    public static func isNumericID(_ raw: String) -> Bool {
        !raw.isEmpty && raw.count <= 32 && raw.allSatisfy { $0.isASCII && $0.isNumber }
    }

    public static func isSafeFlickrPathComponent(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128, raw != ".", raw != "..", !raw.contains("..") else {
            return false
        }
        return raw.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "@" || ch == "." || ch == "_" || ch == "-")
        }
    }
}
