import Foundation
import Network
import Synchronization

/// A single-shot HTTP listener on 127.0.0.1 used to catch the OAuth redirect.
///
/// Flickr will redirect a browser to any callback URL we nominate, so a local
/// listener avoids registering a custom URL scheme with LaunchServices — which
/// is fragile when the app is run from a build directory.
public final class LoopbackServer: Sendable {
    private struct State: @unchecked Sendable {
        var listener: NWListener?
        var connections: [NWConnection] = []
        var continuation: CheckedContinuation<[String: String], Error>?
        var bufferedResult: Result<[String: String], Error>?
        var matcher: (@Sendable ([String: String]) -> Bool)?
        var finished = false
        var port: UInt16 = 0
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.flickrino.loopback", qos: .userInitiated)

    public init() {}

    public var port: UInt16 {
        state.withLock { $0.port }
    }

    public var callbackURL: String { "http://127.0.0.1:\(port)/callback" }

    /// Starts listening on an ephemeral loopback port without blocking the cooperative thread pool.
    public func start(timeout: Duration = .seconds(5)) async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: parameters)
        state.withLock { $0.listener = listener }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        let assignedPort: UInt16 = try await withThrowingTaskGroup(of: UInt16.self) { group in
            let startup = Mutex<CheckedContinuation<UInt16, Error>?>(nil)

            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    startup.withLock { $0 = continuation }
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            if let cont = startup.withLock({ let c = $0; $0 = nil; return c }) {
                                if let port = listener.port?.rawValue {
                                    cont.resume(returning: port)
                                } else {
                                    cont.resume(throwing: FlickrError.oauth("could not determine local callback port"))
                                }
                            }
                        case let .failed(error):
                            if let cont = startup.withLock({ let c = $0; $0 = nil; return c }) {
                                cont.resume(throwing: FlickrError.oauth("callback listener failed: \(error.localizedDescription)"))
                            }
                        case .cancelled:
                            if let cont = startup.withLock({ let c = $0; $0 = nil; return c }) {
                                cont.resume(throwing: CancellationError())
                            }
                        default:
                            break
                        }
                    }
                    listener.start(queue: self.queue)
                }
            }

            group.addTask {
                try await Task.sleep(for: timeout)
                if let cont = startup.withLock({ let c = $0; $0 = nil; return c }) {
                    listener.cancel()
                    cont.resume(throwing: FlickrError.oauth("could not open a local callback port"))
                }
                throw FlickrError.oauth("could not open a local callback port")
            }

            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw FlickrError.oauth("could not open a local callback port")
            }
            return result
        }

        state.withLock { $0.port = assignedPort }
    }

    /// Resolves once the browser hits `/callback` (optionally matching a predicate),
    /// or throws on timeout/cancellation.
    public func waitForCallback(
        timeout: TimeInterval = 300,
        matching: (@Sendable ([String: String]) -> Bool)? = nil
    ) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: [String: String].self) { group in
                group.addTask {
                    try await withCheckedThrowingContinuation { continuation in
                        let immediate: Result<[String: String], Error>? = self.state.withLock { s in
                            s.matcher = matching
                            if let buffered = s.bufferedResult {
                                s.bufferedResult = nil
                                if case let .success(params) = buffered,
                                   let matching,
                                   !matching(params) {
                                    // A stray request arrived before waitForCallback registered a matcher;
                                    // ignore it and keep waiting for the expected callback.
                                    s.finished = false
                                    s.continuation = continuation
                                    return nil
                                }
                                return buffered
                            }
                            if s.finished {
                                return .failure(CancellationError())
                            }
                            s.continuation = continuation
                            return nil
                        }
                        if let immediate {
                            continuation.resume(with: immediate)
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    let error = FlickrError.oauth("timed out waiting for the browser to come back")
                    self.finish(with: .failure(error))
                    throw error
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else {
                    throw FlickrError.oauth("callback listener ended unexpectedly")
                }
                return result
            }
        } onCancel: {
            self.finish(with: .failure(CancellationError()))
        }
    }

    struct HTTPResponse: Sendable {
        let statusCode: Int
        let rawResponse: String
        let headers: [String: String]
        let body: String
        let matchedParams: [String: String]?
    }

    private func accept(_ connection: NWConnection) {
        state.withLock { $0.connections.append(connection) }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self else {
                connection.cancel()
                return
            }
            guard error == nil, let data, !data.isEmpty else {
                self.closeConnection(connection)
                return
            }
            let request = String(decoding: data, as: UTF8.self)
            let response = self.evaluateRequest(request)
            connection.send(
                content: Data(response.rawResponse.utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] _ in
                    if let self {
                        self.closeConnection(connection)
                        if let params = response.matchedParams {
                            self.finish(with: .success(params))
                        }
                    } else {
                        connection.cancel()
                    }
                }
            )
        }
    }

    func evaluateRequest(_ request: String, port overridePort: UInt16? = nil) -> HTTPResponse {
        guard Self.requestMethod(fromRequestLine: request) == "GET" else {
            return Self.statusResponse(code: 405, reason: "Method Not Allowed", extraHeaders: [("Allow", "GET")])
        }
        let listeningPort = overridePort ?? state.withLock { $0.port }
        guard Self.isValidHostHeader(request, port: listeningPort) else {
            return Self.statusResponse(code: 403, reason: "Forbidden")
        }
        guard let path = Self.requestPath(fromRequestLine: request),
              path == "/callback" || path.hasPrefix("/callback?") else {
            return Self.statusResponse(code: 404, reason: "Not Found")
        }
        let params = Self.queryParameters(fromRequestLine: request)
        let (matcher, alreadyFinished) = state.withLock { ($0.matcher, $0.finished) }
        if alreadyFinished {
            return Self.statusResponse(code: 404, reason: "Not Found")
        }
        if let matcher, !matcher(params) {
            return Self.statusResponse(code: 400, reason: "Bad Request")
        }
        let isSuccess = params["oauth_verifier"] != nil || params["code"] != nil
        return Self.htmlResponse(success: isSuccess, matchedParams: params)
    }

    /// Evaluates a raw HTTP request and completes the callback wait if matched (used in tests).
    func processRequest(_ request: String, port overridePort: UInt16? = nil) -> HTTPResponse {
        let response = evaluateRequest(request, port: overridePort)
        if let params = response.matchedParams {
            finish(with: .success(params))
        }
        return response
    }

    private func closeConnection(_ connection: NWConnection) {
        state.withLock { s in
            s.connections.removeAll { $0 === connection }
        }
        connection.cancel()
    }

    private static func statusResponse(
        code: Int,
        reason: String,
        extraHeaders: [(String, String)] = []
    ) -> HTTPResponse {
        var orderedHeaders = extraHeaders
        orderedHeaders.append(("Cache-Control", "no-store"))
        orderedHeaders.append(("Content-Length", "0"))
        orderedHeaders.append(("Connection", "close"))

        var lines = ["HTTP/1.1 \(code) \(reason)"]
        var headerMap: [String: String] = [:]
        for (name, value) in orderedHeaders {
            lines.append("\(name): \(value)")
            headerMap[name] = value
        }
        lines.append("")
        lines.append("")

        return HTTPResponse(
            statusCode: code,
            rawResponse: lines.joined(separator: "\r\n"),
            headers: headerMap,
            body: "",
            matchedParams: nil
        )
    }

    private static func htmlResponse(
        success: Bool,
        matchedParams: [String: String]
    ) -> HTTPResponse {
        let title = success ? "You're signed in" : "Something went wrong"
        let detail = success
            ? "\(AppInfo.name) received your sign-in confirmation. You can close this tab."
            : "Sign-in did not complete. Return to \(AppInfo.name) and try again."
        let html = """
        <!doctype html><meta charset="utf-8"><title>\(title)</title>
        <body style="font:16px -apple-system,system-ui,sans-serif;margin:15vh auto;max-width:28rem;text-align:center;color:#1a1a1a">
        <h1 style="font-size:1.4rem">\(title)</h1><p style="color:#555">\(detail)</p></body>
        """
        let orderedHeaders: [(String, String)] = [
            ("Content-Type", "text/html; charset=utf-8"),
            ("Content-Length", "\(html.utf8.count)"),
            ("Cache-Control", "no-store"),
            ("Pragma", "no-cache"),
            ("Referrer-Policy", "no-referrer"),
            ("X-Frame-Options", "DENY"),
            ("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'"),
            ("Connection", "close"),
        ]
        var lines = ["HTTP/1.1 200 OK"]
        var headerMap: [String: String] = [:]
        for (name, value) in orderedHeaders {
            lines.append("\(name): \(value)")
            headerMap[name] = value
        }
        lines.append("")
        lines.append(html)

        return HTTPResponse(
            statusCode: 200,
            rawResponse: lines.joined(separator: "\r\n"),
            headers: headerMap,
            body: html,
            matchedParams: matchedParams
        )
    }

    private func finish(with result: Result<[String: String], Error>) {
        let continuation: CheckedContinuation<[String: String], Error>? = state.withLock { s in
            guard !s.finished else { return nil }
            s.finished = true
            if let cont = s.continuation {
                s.continuation = nil
                return cont
            }
            s.bufferedResult = result
            return nil
        }
        continuation?.resume(with: result)
    }

    public func stop() {
        let (listener, connections, continuation) = state.withLock { s -> (NWListener?, [NWConnection], CheckedContinuation<[String: String], Error>?) in
            let l = s.listener
            let c = s.connections
            let cont = s.continuation
            s.listener = nil
            s.connections.removeAll()
            s.continuation = nil
            s.matcher = nil
            s.finished = true
            return (l, c, cont)
        }
        listener?.cancel()
        connections.forEach { $0.cancel() }
        continuation?.resume(throwing: CancellationError())
    }

    /// Extracts the HTTP method out of `GET /callback?a=1 HTTP/1.1`.
    static func requestMethod(fromRequestLine request: String) -> String? {
        guard let line = request.split(separator: "\r\n").first ?? request.split(separator: "\n").first
        else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { return nil }
        return String(fields[0])
    }

    /// Validates that the `Host` header (when present) targets strictly loopback on this server's port
    /// (or loopback without an explicit port), preventing DNS rebinding attacks.
    static func isValidHostHeader(_ request: String, port: UInt16) -> Bool {
        let headerSection: Substring
        if let range = request.range(of: "\r\n\r\n") {
            headerSection = request[..<range.lowerBound]
        } else if let range = request.range(of: "\n\n") {
            headerSection = request[..<range.lowerBound]
        } else {
            headerSection = request[...]
        }
        let lines = headerSection
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1 else { return true }

        var hostValues: [String] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "host" {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                hostValues.append(value)
            }
        }
        guard !hostValues.isEmpty else { return true }
        guard hostValues.count == 1, let host = hostValues.first, !host.isEmpty else { return false }

        var allowed: Set<String> = ["127.0.0.1", "localhost", "[::1]"]
        if port > 0 {
            allowed.insert("127.0.0.1:\(port)")
            allowed.insert("localhost:\(port)")
            allowed.insert("[::1]:\(port)")
        }
        return allowed.contains(host)
    }

    /// Extracts the raw target path (including query) out of `GET /callback?a=1 HTTP/1.1`.
    static func requestPath(fromRequestLine request: String) -> String? {
        guard let line = request.split(separator: "\r\n").first ?? request.split(separator: "\n").first
        else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { return nil }
        return String(fields[1])
    }

    /// Pulls the query out of `GET /callback?a=1&b=2 HTTP/1.1`.
    static func queryParameters(fromRequestLine request: String) -> [String: String] {
        guard let target = requestPath(fromRequestLine: request),
              let queryStart = target.firstIndex(of: "?") else { return [:] }
        let query = String(target[target.index(after: queryStart)...])
        return OAuth1.parseFormEncoded(query)
    }

    deinit { stop() }
}
