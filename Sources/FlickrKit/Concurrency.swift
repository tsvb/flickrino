import Foundation
import Synchronization

/// Runs an async transform over `items` with a fixed concurrency cap, yielding each
/// result to `onResult` as soon as it finishes and honoring task cancellation.
///
/// In `operation`, await a value before building a tuple with it. Swift 6.4 can miscompile
/// `return (id, .success(try await …))` when optimizing: the group ends too early, and the app crashes.
public func runConcurrent<Item: Sendable, Output: Sendable>(
    _ items: [Item],
    maxConcurrent: Int,
    isolation: isolated (any Actor)? = #isolation,
    operation: @Sendable @escaping (Item) async -> Output,
    onResult: (Output, Int, Int) async -> Void
) async -> [Output] {
    guard !items.isEmpty else { return [] }
    let limit = max(1, min(maxConcurrent, items.count))
    let total = items.count
    var results: [Output] = []
    results.reserveCapacity(total)
    var completed = 0

    await withTaskGroup(of: Output.self) { group in
        var nextIndex = 0
        func enqueueNext() {
            guard !Task.isCancelled, nextIndex < total else { return }
            let item = items[nextIndex]
            nextIndex += 1
            group.addTask {
                await operation(item)
            }
        }

        for _ in 0..<limit { enqueueNext() }

        while let output = await group.next() {
            completed += 1
            results.append(output)
            await onResult(output, completed, total)
            enqueueNext()
        }
    }

    return results
}

/// Keeps calls under a rate, however many jobs make them. A burst goes ahead at once; after that, calls
/// come one interval apart. The burst builds up again at the same pace.
public actor CallPacer {
    public nonisolated let interval: Duration
    public nonisolated let burst: Int
    /// Calls that may be made now. Below zero after a job made more calls than it waited for.
    private var available: Double
    private var updated = ContinuousClock.now

    public init(interval: Duration, burst: Int) {
        self.interval = interval
        self.burst = max(1, burst)
        self.available = Double(self.burst)
    }

    /// Waits until a call may be made, and counts it. Throws `CancellationError` if the task is canceled or
    /// `isStopped` says so meanwhile, and then nothing is counted.
    func waitForTurn(isStopped: @Sendable () -> Bool = { false }) async throws {
        while true {
            try Task.checkCancellation()
            if isStopped() { throw CancellationError() }
            refill()
            // Rounding in the refill must not cost another round.
            if available >= 0.999 {
                available -= 1
                return
            }
            // Short enough that Stop takes effect right away.
            try await Task.sleep(for: min(interval * (1 - available), .milliseconds(250)))
        }
    }

    /// Counts calls beyond those waited for. Negative gives back a turn that wasn't used.
    func count(_ calls: Int) {
        refill()
        available = min(available - Double(calls), Double(burst))
    }

    /// How long this many calls have to take, given what is left of the burst.
    func duration(ofCalls calls: Int) -> Duration {
        refill()
        return interval * max(0, Double(calls) - available)
    }

    private func refill() {
        let now = ContinuousClock.now
        available = min(available + (now - updated) / interval, Double(burst))
        updated = now
    }
}

/// Counts the calls that one piece of work makes.
final class CallCounter: Sendable {
    private let calls = Mutex(0)
    var count: Int { calls.withLock { $0 } }
    func add() { calls.withLock { $0 += 1 } }
}

/// Shared helpers for parsing user-entered comma-separated tags and encoding them
/// in Flickr's space-delimited, quoted syntax.
public enum FlickrTags {
    /// Splits comma-separated input, trims whitespace, drops empties, and preserves order while deduplicating.
    public static func parse(_ input: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in input.split(separator: ",") {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Formats tags for Flickr write endpoints (`setTags`, `upload`).
    /// Tags containing any whitespace are wrapped in quotes; embedded double quotes are stripped so
    /// Flickr's parser cannot split a tag prematurely.
    ///
    /// Works on Unicode scalars, since a combining mark after a quote makes a different character.
    public static func encodeForAPI(_ tags: [String]) -> String {
        tags
            .map { tag in
                String(String.UnicodeScalarView(tag.unicodeScalars.filter { $0 != "\"" }))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
            .map { $0.unicodeScalars.contains { $0.properties.isWhitespace } ? "\"\($0)\"" : $0 }
            .joined(separator: " ")
    }
}

/// Computes retry delay from `Retry-After` header (delta-seconds or HTTP-date)
/// or jittered exponential backoff.
enum RetryPolicy {
    static func delay(for response: HTTPURLResponse, attempt: Int, baseSeconds: Double = 0.75) -> Duration {
        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = parseRetryAfter(header),
           seconds > 0 {
            return .seconds(min(seconds, 30))
        }
        return backoffDelay(attempt: attempt, baseSeconds: baseSeconds)
    }

    static func backoffDelay(attempt: Int, baseSeconds: Double = 0.75) -> Duration {
        let clampedAttempt = max(0, min(attempt, 10))
        let backoff = baseSeconds * pow(2.0, Double(clampedAttempt))
        let jitter = Double.random(in: 0.75...1.25)
        return .seconds(min(backoff * jitter, 30))
    }

    /// Parses RFC 9110 §10.2.3 `Retry-After` values (delta-seconds or HTTP-date).
    static func parseRetryAfter(_ raw: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed), seconds.isFinite {
            return seconds > 0 ? seconds : nil
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                let delta = date.timeIntervalSince(now)
                return delta > 0 ? delta : nil
            }
        }
        return nil
    }
}
