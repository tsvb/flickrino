import Foundation

/// Reads the three small JSON shapes `LibraryIndex` keeps in text columns: a string array (tags),
/// a flat string map (image URLs), and a list of EXIF entries.
///
/// `JSONDecoder` spends most of a whole-library load on these. Every function returns `nil` for
/// anything outside the exact shape it knows, including `\u` escapes, so callers can fall back to
/// `JSONDecoder` instead of guessing.
struct CompactJSON {
    private struct Token {
        var start: Int
        var end: Int
        var hasEscapes: Bool
    }

    private let bytes: UnsafeBufferPointer<UInt8>
    private var position = 0

    private init(_ bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    static func stringArray(_ bytes: UnsafeBufferPointer<UInt8>) -> [String]? {
        var reader = CompactJSON(bytes)
        guard reader.consume(UInt8(ascii: "[")) else { return nil }
        var values: [String] = []
        if !reader.consume(UInt8(ascii: "]")) {
            repeat {
                guard let token = reader.token(), let value = reader.string(token) else { return nil }
                values.append(value)
            } while reader.consume(UInt8(ascii: ","))
            guard reader.consume(UInt8(ascii: "]")) else { return nil }
        }
        return reader.isAtEnd ? values : nil
    }

    static func stringMap(_ bytes: UnsafeBufferPointer<UInt8>) -> [String: String]? {
        var reader = CompactJSON(bytes)
        guard reader.consume(UInt8(ascii: "{")) else { return nil }
        var values: [String: String] = [:]
        if !reader.consume(UInt8(ascii: "}")) {
            repeat {
                guard let keyToken = reader.token(), reader.consume(UInt8(ascii: ":")),
                      let valueToken = reader.token(),
                      let key = reader.string(keyToken), let value = reader.string(valueToken)
                else { return nil }
                values[key] = value
            } while reader.consume(UInt8(ascii: ","))
            guard reader.consume(UInt8(ascii: "}")) else { return nil }
        }
        return reader.isAtEnd ? values : nil
    }

    /// - Parameter tags: when given, other entries are skipped without allocating their strings.
    ///   A record with none of these tags still yields its first entry, so "has EXIF" stays true.
    static func exifEntries(_ bytes: UnsafeBufferPointer<UInt8>, onlyTags tags: Set<String>? = nil) -> [ExifEntry]? {
        var reader = CompactJSON(bytes)
        guard reader.consume(UInt8(ascii: "[")) else { return nil }
        if reader.consume(UInt8(ascii: "]")) { return reader.isAtEnd ? [] : nil }

        var entries: [ExifEntry] = []
        var firstSkipped: ExifEntry?
        repeat {
            guard reader.consume(UInt8(ascii: "{")) else { return nil }
            var tagspace: Token?, tag: Token?, label: Token?, raw: Token?, clean: Token?
            repeat {
                guard let key = reader.token(), !key.hasEscapes, reader.consume(UInt8(ascii: ":")),
                      let value = reader.token() else { return nil }
                if reader.matches(key, "tag") {
                    tag = value
                } else if reader.matches(key, "raw") {
                    raw = value
                } else if reader.matches(key, "label") {
                    label = value
                } else if reader.matches(key, "tagspace") {
                    tagspace = value
                } else if reader.matches(key, "clean") {
                    clean = value
                } else {
                    return nil
                }
            } while reader.consume(UInt8(ascii: ","))
            guard reader.consume(UInt8(ascii: "}")),
                  let tagspace, let tag, let label, let raw,
                  let tagName = reader.string(tag) else { return nil }

            let isWanted = tags?.contains(tagName) ?? true
            guard isWanted || (entries.isEmpty && firstSkipped == nil) else { continue }
            guard let tagspaceText = reader.string(tagspace),
                  let labelText = reader.string(label),
                  let rawText = reader.string(raw) else { return nil }
            var cleanText: String?
            if let clean {
                guard let text = reader.string(clean) else { return nil }
                cleanText = text
            }
            let entry = ExifEntry(tagspace: tagspaceText, tag: tagName, label: labelText, raw: rawText, clean: cleanText)
            if isWanted { entries.append(entry) } else { firstSkipped = entry }
        } while reader.consume(UInt8(ascii: ","))

        guard reader.consume(UInt8(ascii: "]")), reader.isAtEnd else { return nil }
        if entries.isEmpty, let firstSkipped { return [firstSkipped] }
        return entries
    }

    // MARK: - Scanning

    private var isAtEnd: Bool { position == bytes.count }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard position < bytes.count, bytes[position] == byte else { return false }
        position += 1
        return true
    }

    /// Finds the end of a quoted string without copying it.
    private mutating func token() -> Token? {
        guard consume(UInt8(ascii: "\"")), let base = bytes.baseAddress else { return nil }
        let start = position
        guard let quote = memchr(base + start, 0x22, bytes.count - start) else { return nil }
        let end = base.distance(to: quote.assumingMemoryBound(to: UInt8.self))
        if memchr(base + start, 0x5C, end - start) == nil {
            position = end + 1
            return Token(start: start, end: end, hasEscapes: false)
        }
        var index = start
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"):
                index += 2
            case UInt8(ascii: "\""):
                position = index + 1
                return Token(start: start, end: index, hasEscapes: true)
            default:
                index += 1
            }
        }
        return nil
    }

    private func matches(_ token: Token, _ name: StaticString) -> Bool {
        token.end - token.start == name.utf8CodeUnitCount
            && memcmp(bytes.baseAddress! + token.start, name.utf8Start, name.utf8CodeUnitCount) == 0
    }

    private func string(_ token: Token) -> String? {
        let slice = UnsafeBufferPointer(rebasing: bytes[token.start..<token.end])
        guard token.hasEscapes else { return String(decoding: slice, as: UTF8.self) }

        var output: [UInt8] = []
        output.reserveCapacity(slice.count)
        var index = 0
        while index < slice.count {
            guard slice[index] == UInt8(ascii: "\\") else {
                output.append(slice[index])
                index += 1
                continue
            }
            guard index + 1 < slice.count else { return nil }
            switch slice[index + 1] {
            case UInt8(ascii: "\""): output.append(0x22)
            case UInt8(ascii: "\\"): output.append(0x5C)
            case UInt8(ascii: "/"): output.append(0x2F)
            case UInt8(ascii: "b"): output.append(0x08)
            case UInt8(ascii: "f"): output.append(0x0C)
            case UInt8(ascii: "n"): output.append(0x0A)
            case UInt8(ascii: "r"): output.append(0x0D)
            case UInt8(ascii: "t"): output.append(0x09)
            default: return nil
            }
            index += 2
        }
        return String(decoding: output, as: UTF8.self)
    }
}
