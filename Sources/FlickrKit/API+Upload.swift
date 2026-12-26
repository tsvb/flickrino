import Foundation
import Synchronization

public struct UploadOptions: Sendable {
    public var title: String
    public var description: String
    public var tags: [String]
    public var isPublic: Bool
    public var isFriend: Bool
    public var isFamily: Bool
    /// 0 = no, 1 = safe, 2 = moderate, 3 = restricted
    public var safetyLevel: Int
    public var hidden: Bool

    public init(
        title: String = "",
        description: String = "",
        tags: [String] = [],
        isPublic: Bool = false,
        isFriend: Bool = false,
        isFamily: Bool = false,
        safetyLevel: Int = 1,
        hidden: Bool = false
    ) {
        self.title = title
        self.description = description
        self.tags = tags
        self.isPublic = isPublic
        self.isFriend = isFriend
        self.isFamily = isFamily
        self.safetyLevel = safetyLevel
        self.hidden = hidden
    }
}

public enum UploadError: LocalizedError {
    /// The whole file was sent, or may have been, but Flickr's answer never came. Sending it again
    /// without looking for it first could put it on Flickr twice.
    case unconfirmed(reason: any Error)
    case fileChanged

    public var errorDescription: String? {
        switch self {
        case .unconfirmed: "The connection ended before Flickr confirmed this upload."
        case .fileChanged: "This file changed while it was being read. Try again once it has finished saving."
        }
    }
}

/// Follows how much of an upload has left this Mac.
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let progress = Mutex<(sent: Int64, expected: Int64)>((0, 0))

    var sent: Int64 { progress.withLock { $0.sent } }
    var expected: Int64 { progress.withLock { $0.expected } }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        // The count starts over if the system sends the body again on a new connection.
        progress.withLock { $0 = (max($0.sent, totalBytesSent), totalBytesExpectedToSend) }
    }
}

public extension FlickrClient {
    /// Uploads one file and returns the new photo ID.
    ///
    /// Throws `UploadError.unconfirmed` if the file may be on Flickr anyway. Look for it with
    /// `findUpload` before sending it again. After any other error the file was not uploaded.
    ///
    /// The upload endpoint is not part of the REST API: it takes multipart form data
    /// and answers in XML. The OAuth signature covers only the text parameters —
    /// the binary `photo` part is excluded from the signature base string.
    ///
    /// Streams the multipart body to a temporary file so large RAWs and videos do not
    /// double memory usage.
    func upload(fileURL: URL, options: UploadOptions) async throws -> String {
        try require(.write)
        let token = try requireToken()
        guard SecureFileIO.isRegularNonSymlinkFile(fileURL) else {
            throw FlickrError.malformedResponse("Refusing to upload non-regular or symlinked file")
        }

        var params: [String: String] = [
            "is_public": options.isPublic ? "1" : "0",
            "is_friend": options.isFriend ? "1" : "0",
            "is_family": options.isFamily ? "1" : "0",
            "safety_level": String(options.safetyLevel),
            "hidden": options.hidden ? "2" : "1",
        ]
        let title = options.title.isEmpty
            ? fileURL.deletingPathExtension().lastPathComponent
            : options.title
        params["title"] = title
        if !options.description.isEmpty { params["description"] = options.description }
        if !options.tags.isEmpty {
            params["tags"] = FlickrTags.encodeForAPI(options.tags)
        }

        let signed = OAuth1.sign(
            httpMethod: "POST",
            url: Self.uploadEndpoint,
            params: params,
            consumerKey: app.key,
            consumerSecret: app.secret,
            token: token.token,
            tokenSecret: token.secret
        )

        let boundary = "----FlickrinoBoundary\(UUID().uuidString)"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-upload-\(UUID().uuidString).body")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await Self.writeMultipartBodyAsync(
            to: tempURL,
            boundary: boundary,
            fields: signed,
            fileURL: fileURL
        )

        guard let uploadURL = URL(string: Self.uploadEndpoint) else {
            throw FlickrError.malformedResponse("invalid upload URL")
        }
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300

        let progress = UploadProgressDelegate()
        let data: Data, response: URLResponse
        do {
            (data, response) = try await uploadSession.upload(for: request, fromFile: tempURL, delegate: progress)
        } catch {
            guard Self.mayHaveArrived(after: error, sent: progress.sent, expected: progress.expected) else { throw error }
            throw UploadError.unconfirmed(reason: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw UploadError.unconfirmed(reason: FlickrError.malformedResponse("no HTTP response from upload"))
        }
        let xml = String(decoding: data, as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else {
            let error = FlickrError.http(
                status: http.statusCode,
                body: HardenedSession.redactSensitiveText(xml)
            )
            // A 4xx answer turns the request down. Anything else can come from a server in front of
            // the one that already has the file.
            guard (400..<500).contains(http.statusCode), http.statusCode != 408 else {
                throw UploadError.unconfirmed(reason: error)
            }
            throw error
        }
        do {
            return try Self.parseUploadResponse(xml)
        } catch FlickrError.api(code: 6, _) {
            throw TransferProblem.uploadLimitReached
        } catch let error as FlickrError {
            if case .api = error { throw error }
            throw UploadError.unconfirmed(reason: error)
        }
    }

    /// Whether Flickr may have received the whole file even though the request ended with `error`.
    static func mayHaveArrived(after error: any Error, sent: Int64, expected: Int64) -> Bool {
        // Without its last bytes the request is not complete, and Flickr has nothing to save.
        if expected > 0 { return sent >= expected }
        // The system reported no progress, which usually, but not always, means nothing was sent.
        guard let error = error as? URLError else { return !(error is CancellationError) }
        switch error.code {
        case .cancelled, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
             .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed, .cannotOpenFile, .fileDoesNotExist:
            return false
        default:
            return true
        }
    }

    /// Looks for an upload whose answer never came, and returns its photo ID or nil if it is not there.
    ///
    /// Compares the title, the kind of file, and, for photos, the size and capture time, among photos
    /// that arrived around the attempt. Taking another photo for this one would lose the file, so
    /// anything that differs rules a photo out.
    /// - Parameter excluding: photos known to be something else, such as this queue's other uploads.
    func findUpload(
        of fileURL: URL,
        title: String,
        isVideo: Bool,
        startedAt: Date,
        endedAt: Date,
        excluding: Set<String> = []
    ) async throws -> String? {
        // Flickr turns down requests from a clock that is off by more than a few minutes, so it can't be
        // off by more. Afterward, it can take a while to finish with a file it already has.
        let earliest = startedAt.addingTimeInterval(-10 * 60)
        let latest = endedAt.addingTimeInterval(60 * 60)
        let (recent, isComplete) = try await photosUploaded(from: earliest, to: latest)

        let local = isVideo ? nil : await Task.detached { UploadDuplicateChecker.fingerprint(for: fileURL) }.value
        let wanted = Self.comparableTitle(title)
        let match = recent.first { photo in
            guard !excluding.contains(photo.id),
                  Self.comparableTitle(photo.title) == wanted,
                  (photo.media.lowercased() == "video") == isVideo else { return false }
            if let uploaded = photo.dateUploaded, uploaded < earliest || uploaded > latest { return false }
            if let width = local?.pixelWidth, let height = local?.pixelHeight,
               let remoteWidth = photo.originalWidth, let remoteHeight = photo.originalHeight,
               // Flickr turns photos upright, which swaps the sides.
               Set([width, height]) != Set([remoteWidth, remoteHeight]) { return false }
            if let taken = local?.dateTaken, let remoteTaken = photo.dateTaken,
               abs(taken.timeIntervalSince(remoteTaken)) > 2 { return false }
            return true
        }
        // A list with gaps can show that the photo is there, but not that it is missing.
        guard match != nil || isComplete else {
            throw FlickrError.malformedResponse("Flickr returned an incomplete photo list")
        }
        return match?.id
    }

    /// The photos that arrived between two dates, and whether that is all of them.
    private func photosUploaded(from earliest: Date, to latest: Date) async throws -> (photos: [Photo], isComplete: Bool) {
        let token = try requireToken()
        var found: [String: Photo] = [:]
        var page = 1
        while true {
            try Task.checkCancellation()
            let list = try await call("flickr.people.getPhotos", [
                "user_id": token.userID,
                "min_upload_date": String(Int(earliest.timeIntervalSince1970)),
                "max_upload_date": String(Int(latest.timeIntervalSince1970.rounded(.up))),
                "extras": Self.photoExtras,
                "per_page": "500",
                "page": String(page),
            ])["photos"]
            guard let total = list["total"].int else {
                throw FlickrError.malformedResponse("photo list has no total")
            }
            let known = found.count
            for photo in try Self.page(from: list).photos { found[photo.id] = photo }
            if found.count >= total { return (Array(found.values), true) }
            // Flickr answers a page past the end with the last one, so look for new photos, not for an empty page.
            guard found.count > known else { return (Array(found.values), false) }
            page += 1
        }
    }

    private static func comparableTitle(_ title: String) -> String {
        title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Removes abandoned `flickrino-upload-*.body` staging files older than `age` seconds.
    static func cleanupStaleUploadTempFiles(
        in directory: URL = FileManager.default.temporaryDirectory,
        olderThan age: TimeInterval = 3600
    ) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix("flickrino-upload-"), name.hasSuffix(".body") else { continue }
            guard let values = try? item.resourceValues(
                forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            ),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fm.removeItem(at: item)
        }
    }

    private static func writeMultipartBodyAsync(
        to destination: URL,
        boundary: String,
        fields: [String: String],
        fileURL: URL
    ) async throws {
        let isCanceled = Mutex(false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    Self.cleanupStaleUploadTempFiles()
                    do {
                        try Self.writeMultipartBody(
                            to: destination,
                            boundary: boundary,
                            fields: fields,
                            fileURL: fileURL,
                            isCancelled: { isCanceled.withLock { $0 } }
                        )
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            isCanceled.withLock { $0 = true }
        }
    }

    static func writeMultipartBody(
        to destination: URL,
        boundary: String,
        fields: [String: String],
        fileURL: URL,
        isCancelled: () -> Bool = { false }
    ) throws {
        if isCancelled() { throw CancellationError() }
        guard SecureFileIO.createPrivateFile(at: destination) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        func write(_ string: String) throws {
            try output.write(contentsOf: Data(string.utf8))
        }

        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            if isCancelled() { throw CancellationError() }
            try write("--\(boundary)\r\n")
            try write("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try write("\(value)\r\n")
        }

        let safeFilename = multipartFilename(fileURL.lastPathComponent)

        try write("--\(boundary)\r\n")
        try write("Content-Disposition: form-data; name=\"photo\"; filename=\"\(safeFilename)\"\r\n")
        try write("Content-Type: \(mimeType(for: fileURL))\r\n\r\n")

        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        let before = try FileVersion(of: input)
        let chunkSize = 256 * 1024
        var copied: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            // Without a pool of their own, the chunks would stay in memory until the whole file is read.
            let count = try autoreleasepool {
                guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else { return 0 }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            guard count > 0 else { break }
            copied += Int64(count)
            // Stop now: a file that is still being written could keep growing as fast as it is read.
            guard copied <= before.size else { throw UploadError.fileChanged }
        }
        // A photo still being exported or synced would otherwise arrive on Flickr damaged.
        guard copied == before.size, try FileVersion(of: input) == before else { throw UploadError.fileChanged }

        try write("\r\n--\(boundary)--\r\n")
    }

    private struct FileVersion: Equatable {
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(of handle: FileHandle) throws {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            size = Int64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    /// Makes a file name safe inside a quoted multipart header, so it cannot end the header early.
    /// Works on Unicode scalars, since a combining mark after a quote makes a different character.
    static func multipartFilename(_ raw: String) -> String {
        var safe = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\\": safe.append(contentsOf: "\\\\".unicodeScalars)
            case "\"": safe.append("_")
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: continue
            default: safe.append(scalar)
            }
        }
        return String(safe)
    }

    /// The upload endpoint answers with `<rsp stat="ok"><photoid>…</photoid></rsp>`.
    static func parseUploadResponse(_ xml: String) throws -> String {
        let parser = UploadResponseParser(xml: xml)
        return try parser.parse()
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "tif", "tiff": return "image/tiff"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "avi": return "video/x-msvideo"
        default: return "application/octet-stream"
        }
    }
}

private final class UploadResponseParser: NSObject, XMLParserDelegate {
    private let xml: String
    private var inPhotoID = false
    private var photoID = ""
    private var errorCode: Int?
    private var errorMessage: String?
    private var rejectedDTD = false

    init(xml: String) {
        self.xml = xml
    }

    func parse() throws -> String {
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces = false
        parser.delegate = self
        guard parser.parse(), !rejectedDTD else {
            if rejectedDTD {
                throw FlickrError.malformedResponse("XML DTD entity declarations are not permitted")
            }
            throw FlickrError.malformedResponse(String(xml.prefix(300)))
        }
        let trimmed = photoID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        guard let errorCode else {
            throw FlickrError.malformedResponse(String(xml.prefix(300)))
        }
        throw FlickrError.api(code: errorCode, message: errorMessage ?? "upload rejected")
    }

    func parser(
        _ parser: XMLParser,
        foundInternalEntityDeclarationWithName name: String,
        value: String?
    ) {
        rejectedDTD = true
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser,
        foundExternalEntityDeclarationWithName name: String,
        publicID: String?,
        systemID: String?
    ) {
        rejectedDTD = true
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser,
        foundUnparsedEntityDeclarationWithName name: String,
        publicID: String?,
        systemID: String?,
        notationName: String?
    ) {
        rejectedDTD = true
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        if elementName == "photoid" {
            inPhotoID = true
        } else if elementName == "err" {
            errorCode = attributeDict["code"].flatMap(Int.init)
            errorMessage = attributeDict["msg"]
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inPhotoID { photoID.append(string) }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "photoid" { inPhotoID = false }
    }
}
