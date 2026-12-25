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

public extension FlickrClient {
    /// Uploads one file and returns the new photo ID.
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

        let (data, response) = try await uploadSession.upload(for: request, fromFile: tempURL)
        guard let http = response as? HTTPURLResponse else {
            throw FlickrError.malformedResponse("no HTTP response from upload")
        }
        let xml = String(decoding: data, as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else {
            throw FlickrError.http(
                status: http.statusCode,
                body: HardenedSession.redactSensitiveText(xml)
            )
        }
        return try Self.parseUploadResponse(xml)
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

    private static func writeMultipartBody(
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
        let chunkSize = 256 * 1024
        while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
            if isCancelled() { throw CancellationError() }
            try output.write(contentsOf: chunk)
        }

        try write("\r\n--\(boundary)--\r\n")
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
        throw FlickrError.api(
            code: errorCode ?? -1,
            message: errorMessage ?? "upload rejected"
        )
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
