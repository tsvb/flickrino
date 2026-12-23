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

    /// Resolves once the browser hits `/callback`, or throws on timeout/cancellation.
    public func waitForCallback(timeout: TimeInterval = 300) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: [String: String].self) { group in
                group.addTask {
                    try await withCheckedThrowingContinuation { continuation in
                        let immediate: Result<[String: String], Error>? = self.state.withLock { s in
                            if let buffered = s.bufferedResult {
                                s.bufferedResult = nil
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

    private func accept(_ connection: NWConnection) {
        state.withLock { $0.connections.append(connection) }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            guard let path = Self.requestPath(fromRequestLine: request),
                  path == "/callback" || path.hasPrefix("/callback?") else {
                self.respondNotFound(on: connection)
                return
            }
            let params = Self.queryParameters(fromRequestLine: request)
            self.respond(on: connection, success: params["oauth_verifier"] != nil)
            self.finish(with: .success(params))
        }
    }

    private func respondNotFound(on connection: NWConnection) {
        let response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func respond(on connection: NWConnection, success: Bool) {
        let title = success ? "You're signed in" : "Something went wrong"
        let detail = success
            ? "Flickrino has your Flickr token. You can close this tab."
            : "No verifier came back from Flickr. Return to Flickrino and try again."
        let html = """
        <!doctype html><meta charset="utf-8"><title>\(title)</title>
        <body style="font:16px -apple-system,system-ui,sans-serif;margin:15vh auto;max-width:28rem;text-align:center;color:#1a1a1a">
        <h1 style="font-size:1.4rem">\(title)</h1><p style="color:#555">\(detail)</p></body>
        """
        let response = """
        HTTP/1.1 200 OK\r
        Content-Type: text/html; charset=utf-8\r
        Content-Length: \(html.utf8.count)\r
        Connection: close\r
        \r
        \(html)
        """
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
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
            s.finished = true
            return (l, c, cont)
        }
        listener?.cancel()
        connections.forEach { $0.cancel() }
        continuation?.resume(throwing: CancellationError())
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
