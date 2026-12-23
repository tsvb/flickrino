import Foundation

/// Runs an async transform over `items` with a fixed concurrency cap, yielding each
/// result to `onResult` as soon as it finishes and honoring task cancellation.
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
    /// Multi-word tags are wrapped in quotes; embedded double quotes are stripped so
    /// Flickr's parser cannot split a tag prematurely.
    public static func encodeForAPI(_ tags: [String]) -> String {
        tags
            .map { $0.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.contains(" ") ? "\"\($0)\"" : $0 }
            .joined(separator: " ")
    }
}

/// Computes retry delay from `Retry-After` header or exponential backoff.
enum RetryPolicy {
    static func delay(for response: HTTPURLResponse, attempt: Int, baseSeconds: Double = 0.75) -> Duration {
        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = Double(header.trimmingCharacters(in: .whitespaces)),
           seconds > 0 {
            return .seconds(min(seconds, 30))
        }
        let backoff = baseSeconds * pow(2.0, Double(attempt))
        return .seconds(min(backoff, 30))
    }
}
