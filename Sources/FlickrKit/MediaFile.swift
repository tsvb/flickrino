import Foundation
import ImageIO

/// Tells whether a photo or video file is all there, from its structure alone.
///
/// ImageIO can't be asked: it calls half a JPEG, PNG, or HEIC complete.
enum MediaFile {
    enum Condition: Equatable {
        case whole
        case truncated
        /// A known format that doesn't say where it ends.
        case unverifiable
        /// Not a photo or video.
        case unrecognized
    }

    static func condition(of url: URL) -> Condition {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unrecognized }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd(), length > 0 else { return .truncated }
        let file = Reader(handle: handle, length: length)
        let head = file.bytes(at: 0, count: 16)

        if head.starts(with: [0xFF, 0xD8]) { return jpeg(file) }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return png(file) }
        if head.starts(with: Array("GIF8".utf8)) { return gif(file) }
        if head.starts(with: Array("RIFF".utf8)) { // WebP and AVI
            guard let size = file.littleEndian32(at: 4) else { return .truncated }
            return UInt64(size) + 8 <= length ? .whole : .truncated
        }
        if head.starts(with: Array("BM".utf8)) {
            guard let size = file.littleEndian32(at: 2) else { return .truncated }
            return UInt64(size) <= length ? .whole : .truncated
        }
        if head.starts(with: [0x49, 0x49, 0x2A, 0x00]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { // TIFF
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return .truncated }
            return CGImageSourceGetCount(source) > 0 ? .whole : .truncated
        }
        if head.count >= 8, boxNames.contains(String(decoding: head[4..<8], as: UTF8.self)) { return boxes(file) }
        // WMV, MPEG, Matroska or WebM, and MPEG transport streams.
        let openEnded: [[UInt8]] = [[0x30, 0x26, 0xB2, 0x75], [0, 0, 1, 0xBA], [0, 0, 1, 0xB3], [0x1A, 0x45, 0xDF, 0xA3]]
        if openEnded.contains(where: head.starts(with:)) || head.first == 0x47 || head.dropFirst(4).first == 0x47 {
            return .unverifiable
        }
        return .unrecognized
    }

    /// The end marker counts only after the image data starts, because an embedded thumbnail has its own.
    private static func jpeg(_ file: Reader) -> Condition {
        var offset: UInt64 = 2
        while true {
            let marker = file.bytes(at: offset, count: 4)
            guard marker.count == 4 else { return .truncated }
            if marker[0] == 0xFF, marker[1] == 0xFF { offset += 1; continue } // Padding.
            if marker[0] != 0xFF || marker[1] == 0xDA { break }
            offset += 2 + (UInt64(marker[2]) << 8 | UInt64(marker[3]))
        }
        let chunk: UInt64 = 64 * 1024
        var end = file.length
        while end > offset {
            let start = max(offset, end > chunk ? end - chunk : 0)
            let bytes = file.bytes(at: start, count: Int(end - start))
            if zip(bytes, bytes.dropFirst()).contains(where: { $0 == 0xFF && $1 == 0xD9 }) { return .whole }
            // Overlap by one byte, in case the marker straddles two chunks.
            guard start > offset else { break }
            end = start + 1
        }
        return .truncated
    }

    private static func png(_ file: Reader) -> Condition {
        var offset: UInt64 = 8
        while offset < file.length {
            guard let size = file.bigEndian32(at: offset) else { return .truncated }
            let next = offset + 12 + UInt64(size)
            guard next <= file.length else { return .truncated }
            if file.bytes(at: offset + 4, count: 4) == Array("IEND".utf8) { return .whole }
            offset = next
        }
        return .truncated
    }

    /// A GIF is a list of blocks that ends with a trailer. Its data can contain the trailer's value too.
    private static func gif(_ file: Reader) -> Condition {
        func colorTableSize(_ flags: UInt8) -> UInt64 { flags & 0x80 == 0 ? 0 : 3 << (UInt64(flags & 7) + 1) }
        guard let flags = file.bytes(at: 10, count: 1).first else { return .truncated }
        var offset = 13 + colorTableSize(flags)
        while let block = file.bytes(at: offset, count: 1).first {
            switch block {
            case 0x3B:
                return .whole
            case 0x21: // Extension: a label, then data.
                offset += 2
            case 0x2C: // Image: position and size, maybe a color table, the code size, then data.
                guard let flags = file.bytes(at: offset + 9, count: 1).first else { return .truncated }
                offset += 10 + colorTableSize(flags) + 1
            default:
                return .unverifiable
            }
            while true {
                guard let size = file.bytes(at: offset, count: 1).first else { return .truncated }
                offset += 1 + UInt64(size)
                if size == 0 { break }
            }
        }
        return .truncated
    }

    private static let boxNames: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "pnot"]

    /// MP4, MOV, and HEIC are a list of boxes, each starting with its size.
    private static func boxes(_ file: Reader) -> Condition {
        var offset: UInt64 = 0
        var hasIndex = false
        while offset < file.length {
            guard let short = file.bigEndian32(at: offset) else {
                // QuickTime files may end in a few zero bytes.
                return hasIndex ? .whole : .truncated
            }
            let name = String(decoding: file.bytes(at: offset + 4, count: 4), as: UTF8.self)
            if name == "moov" || name == "meta" { hasIndex = true }
            var size = UInt64(short)
            if size == 1 {
                guard let high = file.bigEndian32(at: offset + 8), let low = file.bigEndian32(at: offset + 12) else { return .truncated }
                size = UInt64(high) << 32 | UInt64(low)
            }
            if size < 8 { break } // The last box runs to the end of the file, or this is padding.
            guard size <= file.length - offset else { return .truncated }
            offset += size
        }
        return hasIndex ? .whole : .truncated
    }

    private struct Reader {
        let handle: FileHandle
        let length: UInt64

        /// Fewer bytes than asked for at the end of the file.
        func bytes(at offset: UInt64, count: Int) -> [UInt8] {
            guard offset < length, count > 0, (try? handle.seek(toOffset: offset)) != nil else { return [] }
            return autoreleasepool { (try? handle.read(upToCount: count)).flatMap { $0.map(Array.init) } ?? [] }
        }

        func bigEndian32(at offset: UInt64) -> UInt32? {
            let b = bytes(at: offset, count: 4)
            return b.count == 4 ? b.reduce(0) { $0 << 8 | UInt32($1) } : nil
        }

        func littleEndian32(at offset: UInt64) -> UInt32? {
            let b = bytes(at: offset, count: 4)
            return b.count == 4 ? b.reversed().reduce(0) { $0 << 8 | UInt32($1) } : nil
        }
    }
}
