import Foundation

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

        try Self.writeMultipartBody(
            to: tempURL,
            boundary: boundary,
            fields: signed,
            fileURL: fileURL
        )

        var request = URLRequest(url: URL(string: Self.uploadEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300

        let (data, response) = try await session.upload(for: request, fromFile: tempURL)
        guard let http = response as? HTTPURLResponse else {
            throw FlickrError.malformedResponse("no HTTP response from upload")
        }
        let xml = String(decoding: data, as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else {
            throw FlickrError.http(status: http.statusCode, body: xml)
        }
        return try Self.parseUploadResponse(xml)
    }

    private static func writeMultipartBody(
        to destination: URL,
        boundary: String,
        fields: [String: String],
        fileURL: URL
    ) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        func write(_ string: String) throws {
            try output.write(contentsOf: Data(string.utf8))
        }

        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            try write("--\(boundary)\r\n")
            try write("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try write("\(value)\r\n")
        }

        let safeFilename = fileURL.lastPathComponent
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")

        try write("--\(boundary)\r\n")
        try write("Content-Disposition: form-data; name=\"photo\"; filename=\"\(safeFilename)\"\r\n")
        try write("Content-Type: \(mimeType(for: fileURL))\r\n\r\n")

        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        let chunkSize = 256 * 1024
        while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }

        try write("\r\n--\(boundary)--\r\n")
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

    init(xml: String) {
        self.xml = xml
    }

    func parse() throws -> String {
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = self
        guard parser.parse() else {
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
