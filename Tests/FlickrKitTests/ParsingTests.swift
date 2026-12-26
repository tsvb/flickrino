import Foundation
import Testing
@testable import FlickrKit

@Suite("Flickr response parsing")
struct ParsingTests {
    @Test("coerces Flickr's mixed-type JSON and preserves bool vs int fidelity")
    func looseJSON() throws {
        let rawData = Data(#"{"views":"412","ispublic":1,"flag":true,"zero":0,"title":{"_content":"Harbour at dusk"}}"#.utf8)
        let json = try JSONValue(data: rawData)

        #expect(json["views"].int == 412)
        #expect(json["ispublic"].bool == true)
        #expect(json["ispublic"] == .int(1))
        #expect(json["flag"] == .bool(true))
        #expect(json["zero"] == .int(0))
        #expect(json["title"].content == "Harbour at dusk")
        #expect(json["missing"].string == nil)
    }

    @Test("JSONValue.int safely returns nil on NaN, Infinity, and overflowing numbers without trapping")
    func jsonIntNonFiniteSafety() {
        #expect(JSONValue.double(.nan).int == nil)
        #expect(JSONValue.double(.infinity).int == nil)
        #expect(JSONValue.double(-.infinity).int == nil)
        #expect(JSONValue.double(1e30).int == nil)
        #expect(JSONValue.double(Double(Int.max)).int == nil)
        #expect(JSONValue.double(42.7).int == 42)
        #expect(JSONValue.string("NaN").int == nil)
        #expect(JSONValue.string("Infinity").int == nil)
        #expect(JSONValue.string("-Infinity").int == nil)
        #expect(JSONValue.string("1e30").int == nil)
        #expect(JSONValue.string("123.4").int == 123)
    }

    @Test("builds a photo, including the zero-means-absent geo convention")
    func photoDecoding() {
        let photo = Photo(json: JSONValue([
            "id": "5432", "owner": "12345@N00", "secret": "abc", "server": "65535", "farm": 66,
            "title": "Boats", "tags": "harbour boats dusk", "views": "88",
            "datetaken": "2026-03-14 18:22:05", "dateupload": "1773500000",
            "latitude": 0, "longitude": 0, "ispublic": 0,
            "url_q": "https://live.staticflickr.com/65535/5432_abc_q.jpg",
        ] as [String: Any]))

        #expect(photo.id == "5432")
        #expect(photo.ownerID == "12345@N00")
        #expect(photo.tags == ["harbour", "boats", "dusk"])
        #expect(photo.views == 88)
        #expect(photo.isPublic == false)
        #expect(photo.hasLocation == false)
        #expect(photo.dateTaken != nil)
        #expect(photo.url(size: .thumbnail)?.absoluteString.hasSuffix("_q.jpg") == true)
        // No url_z in extras, so this one has to be constructed.
        #expect(photo.url(size: .medium)?.absoluteString == "https://live.staticflickr.com/65535/5432_abc_z.jpg")
        #expect(photo.webURL?.absoluteString == "https://www.flickr.com/photos/12345@N00/5432")
    }

    @Test("preserves valid coordinates on the equator or prime meridian")
    func geoOnAxes() {
        let london = Photo(json: JSONValue([
            "id": "1", "latitude": 51.4769, "longitude": 0,
        ] as [String: Any]))
        #expect(london.hasLocation == true)
        #expect(london.latitude == 51.4769)
        #expect(london.longitude == 0)

        let quito = Photo(json: JSONValue([
            "id": "2", "latitude": 0, "longitude": -78.4678,
        ] as [String: Any]))
        #expect(quito.hasLocation == true)
        #expect(quito.latitude == 0)
        #expect(quito.longitude == -78.4678)
    }

    @Test("builds valid Flickr web URLs with or without owner")
    func photoWebURLs() {
        let withoutOwner = Photo(json: JSONValue(["id": "999"] as [String: Any]))
        #expect(withoutOwner.webURL?.absoluteString == "https://www.flickr.com/photo.gne?id=999")
        #expect(withoutOwner.webURL(fallbackOwner: "42@N01")?.absoluteString == "https://www.flickr.com/photos/42@N01/999")
    }

    @Test("reads the upload endpoint's XML including entities and error attributes")
    func uploadResponse() throws {
        let ok = "<?xml version=\"1.0\" encoding=\"utf-8\" ?>\n<rsp stat=\"ok\"><photoid>54321</photoid></rsp>"
        #expect(try FlickrClient.parseUploadResponse(ok) == "54321")

        let bad = "<rsp stat='fail'><err code='5' msg='Filetype &amp; format rejected' /></rsp>"
        do {
            _ = try FlickrClient.parseUploadResponse(bad)
            Issue.record("expected FlickrError.api")
        } catch let FlickrError.api(code, message) {
            #expect(code == 5)
            #expect(message == "Filetype & format rejected")
        }
    }

    @Test("rejects upload XML responses containing DTD entity declarations (XXE / billion laughs)")
    func uploadResponseRejectsDTDEntities() {
        let xxe = """
        <?xml version="1.0"?>
        <!DOCTYPE foo [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
        <rsp stat="ok"><photoid>&xxe;</photoid></rsp>
        """
        #expect(throws: FlickrError.self) {
            _ = try FlickrClient.parseUploadResponse(xxe)
        }

        let internalEntity = """
        <?xml version="1.0"?>
        <!DOCTYPE lolz [ <!ENTITY lol "lol"> ]>
        <rsp stat="ok"><photoid>&lol;</photoid></rsp>
        """
        #expect(throws: FlickrError.self) {
            _ = try FlickrClient.parseUploadResponse(internalEntity)
        }

        let unparsed = """
        <?xml version="1.0"?>
        <!DOCTYPE foo [ <!ENTITY ext SYSTEM "https://example.com/a.gif" NDATA gif> ]>
        <rsp stat="ok"><photoid>123</photoid></rsp>
        """
        #expect(throws: FlickrError.self) {
            _ = try FlickrClient.parseUploadResponse(unparsed)
        }
    }

    @Test("pulls query parameters out of a raw HTTP request line and distinguishes paths")
    func callbackParsing() {
        let request = "GET /callback?oauth_token=72157&oauth_verifier=123-456-789 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        #expect(LoopbackServer.requestPath(fromRequestLine: request)?.hasPrefix("/callback?") == true)
        let params = LoopbackServer.queryParameters(fromRequestLine: request)
        #expect(params["oauth_token"] == "72157")
        #expect(params["oauth_verifier"] == "123-456-789")

        let favicon = "GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        #expect(LoopbackServer.requestPath(fromRequestLine: favicon) == "/favicon.ico")
    }

    @Test("parses and encodes Flickr tags cleanly")
    func tagHelpers() {
        #expect(FlickrTags.parse(" street, night , street, golden hour , ") == ["street", "night", "golden hour"])
        #expect(FlickrTags.encodeForAPI(["street", "golden hour", "bad\"quote"]) == "street \"golden hour\" badquote")
        #expect(FlickrTags.encodeForAPI([]) == "")
    }

    @Test("normalizes EXIF's several ways of writing the same number")
    func exifNormalization() {
        #expect(MetadataAnalyzer.normalizeFocalLength("350/10") == "35mm")
        #expect(MetadataAnalyzer.normalizeFocalLength("85.0 mm") == "85mm")
        #expect(MetadataAnalyzer.normalizeFocalLength("23.5") == "23.5mm")
        #expect(MetadataAnalyzer.normalizeAperture("f/1.8") == "f/1.8")
        #expect(MetadataAnalyzer.normalizeAperture("18/10") == "f/1.8")
        #expect(MetadataAnalyzer.normalizeAperture("4") == "f/4")
    }

    @Test("aggregates a small library and sorts apertures, ISOs, and focal lengths numerically")
    func analysis() {
        let photos = (1...4).map { index in
            Photo(json: JSONValue([
                "id": "\(index)", "secret": "s", "server": "1",
                "title": "P\(index)", "tags": "street night",
                "views": "\(index * 10)", "datetaken": "2026-03-14 18:22:05",
            ] as [String: Any]))
        }
        let exif: [String: [ExifEntry]] = [
            "1": [
                ExifEntry(tag: "Make", raw: "NIKON CORPORATION"),
                ExifEntry(tag: "Model", raw: "NIKON Z 7"),
                ExifEntry(tag: "ISO", raw: "1600"),
                ExifEntry(tag: "FNumber", raw: "11"),
                ExifEntry(tag: "FocalLength", raw: "135mm"),
            ],
            "2": [
                ExifEntry(tag: "ISO", raw: "100"),
                ExifEntry(tag: "FNumber", raw: "1.8"),
                ExifEntry(tag: "FocalLength", raw: "24mm"),
            ],
            "3": [
                ExifEntry(tag: "ISO", raw: "400"),
                ExifEntry(tag: "FNumber", raw: "2.8"),
                ExifEntry(tag: "FocalLength", raw: "50mm"),
            ],
            "4": [
                ExifEntry(tag: "ISO", raw: "6400"),
                ExifEntry(tag: "FNumber", raw: "8"),
                ExifEntry(tag: "FocalLength", raw: "35mm"),
            ],
        ]

        let result = MetadataAnalyzer.analyze(photos: photos, exif: exif)
        #expect(result.photoCount == 4)
        #expect(result.withExif == 4)
        #expect(result.totalViews == 100)
        #expect(result.untaggedCount == 0)
        #expect(result.cameras.first?.label == "NIKON Z 7")
        #expect(result.byHour.first { $0.label == "18:00" }?.count == 4)

        // Verify numeric sorting on all three numeric charts (f/1.8 -> f/11, ISO 100 -> ISO 6400, 24mm -> 135mm).
        #expect(result.apertures.map(\.label) == ["f/1.8", "f/2.8", "f/8", "f/11"])
        #expect(result.isoValues.map(\.label) == ["ISO 100", "ISO 400", "ISO 1600", "ISO 6400"])
        #expect(result.focalLengths.map(\.label) == ["24mm", "35mm", "50mm", "135mm"])
    }

    @Test("joins make and model without repeating the brand")
    func cameraNaming() {
        // Nikon repeats the brand in the model; Sony does not.
        #expect(MetadataAnalyzer.cameraName(make: "NIKON CORPORATION", model: "NIKON Z 7") == "NIKON Z 7")
        #expect(MetadataAnalyzer.cameraName(make: "SONY", model: "ILCE-7M3") == "SONY ILCE-7M3")
        #expect(MetadataAnalyzer.cameraName(make: "Canon", model: "Canon EOS 5D") == "Canon EOS 5D")
        #expect(MetadataAnalyzer.cameraName(make: "NIKON CORPORATION", model: "D850") == "NIKON D850")
        #expect(MetadataAnalyzer.cameraName(make: "", model: "iPhone 15 Pro") == "iPhone 15 Pro")
    }

    @Test("picks the highest-quality playable MP4 video stream and ignores Flash/photo sizes")
    func videoStreamSelection() {
        let entries = [
            PhotoSizeInfo(label: "Square", source: "https://live.staticflickr.com/1/thumb.jpg", width: 75, height: 75, media: "photo"),
            PhotoSizeInfo(label: "Video Player", source: "https://flickr.com/player.swf", width: 500, height: 281, media: "video"),
            PhotoSizeInfo(label: "Mobile MP4", source: "https://live.staticflickr.com/video/mobile.mp4", width: 480, height: 270, media: "video"),
            PhotoSizeInfo(label: "720p", source: "https://live.staticflickr.com/video/720p.mp4", width: 1280, height: 720, media: "video"),
            PhotoSizeInfo(label: "1080p", source: "https://live.staticflickr.com/video/1080p.mp4", width: 1920, height: 1080, media: "video"),
        ]
        #expect(FlickrClient.selectBestVideoURL(from: entries)?.absoluteString == "https://live.staticflickr.com/video/1080p.mp4")

        let onlyFlash = [
            PhotoSizeInfo(label: "Video Player", source: "https://flickr.com/player.swf", width: 500, height: 281, media: "video"),
        ]
        #expect(FlickrClient.selectBestVideoURL(from: onlyFlash) == nil)

        // Rejects non-HTTPS, non-Flickr, and credential-bearing video URLs.
        let untrusted = [
            PhotoSizeInfo(label: "1080p", source: "https://evil.example/video.mp4", width: 1920, height: 1080, media: "video"),
            PhotoSizeInfo(label: "720p", source: "http://live.staticflickr.com/video/720p.mp4", width: 1280, height: 720, media: "video"),
            PhotoSizeInfo(label: "HD MP4", source: "https://user:pass@live.staticflickr.com/video/hd.mp4", width: 1280, height: 720, media: "video"),
            PhotoSizeInfo(label: "Mobile MP4", source: "https://live.staticflickr.com/video/mobile.mp4", width: 480, height: 270, media: "video"),
        ]
        #expect(FlickrClient.selectBestVideoURL(from: untrusted)?.absoluteString == "https://live.staticflickr.com/video/mobile.mp4")
    }

    @Test("maps all five Flickr visibility levels cleanly")
    func photoVisibilityMapping() {
        for level in PhotoVisibility.allCases {
            let roundTripped = PhotoVisibility(
                isPublic: level.isPublic,
                isFriend: level.isFriend,
                isFamily: level.isFamily
            )
            #expect(roundTripped == level)
        }
        // Public takes precedence even if friend/family bits were set.
        #expect(PhotoVisibility(isPublic: true, isFriend: true, isFamily: true) == .publicAll)
    }

    @Test("computes bulk tag and description edits accurately and skips no-ops")
    func bulkMetadataTransforms() {
        // Case-insensitive remove + deduped add
        let updated = BulkMetadata.updatedTags(
            existing: ["Street", "night", "blurry"],
            adding: ["street", "kyoto", "2025"],
            removing: ["BLURRY"]
        )
        #expect(updated == ["Street", "night", "kyoto", "2025"])

        // No-op returns nil so callers skip redundant API calls
        #expect(BulkMetadata.updatedTags(existing: ["street"], adding: ["STREET"], removing: ["absent"]) == nil)
        #expect(BulkMetadata.updatedTags(existing: ["newyork"], adding: ["New York"], removing: []) == nil)
        #expect(BulkMetadata.updatedTags(existing: ["newyork", "+++"], adding: [], removing: ["New York", " "]) == ["+++"])

        // Description modes
        #expect(BulkMetadata.updatedDescription(existing: "", mode: .fillEmpty, text: "Kyoto") == "Kyoto")
        #expect(BulkMetadata.updatedDescription(existing: "Already set", mode: .fillEmpty, text: "Kyoto") == nil)
        #expect(BulkMetadata.updatedDescription(existing: "Shot on Z7", mode: .append, text: "Kyoto") == "Shot on Z7\nKyoto")
        #expect(BulkMetadata.updatedDescription(existing: "Old", mode: .replace, text: "") == "")
        #expect(BulkMetadata.updatedDescription(existing: "Same", mode: .replace, text: "Same") == nil)
    }

    @Test("sorts shutter speeds numerically and exports CSV and JSON analytics cleanly")
    func shutterSortingAndExports() throws {
        let photos = [
            Photo(id: "1", title: "Fast, \"Quoted\"", tags: ["action", "sport"], views: 42),
            Photo(id: "2", title: "Slow", tags: ["night"], views: 10),
            Photo(id: "3", title: "Medium", tags: [], views: 5),
        ]
        let exif: [String: [ExifEntry]] = [
            "1": [ExifEntry(tag: "ExposureTime", raw: "1/1000"), ExifEntry(tag: "Model", raw: "NIKON Z 7")],
            "2": [ExifEntry(tag: "ExposureTime", raw: "2")],
            "3": [ExifEntry(tag: "ExposureTime", raw: "1/60")],
        ]

        let analysis = MetadataAnalyzer.analyze(photos: photos, exif: exif)
        #expect(analysis.shutterSpeeds.map(\.label) == ["1/1000", "1/60", "2"])

        let csv = MetadataAnalyzer.exportCSV(photos: photos, exif: exif)
        let lines = csv.split(separator: "\n")
        #expect(lines.count == 4)
        #expect(lines[1].contains("\"Fast, \"\"Quoted\"\"\""))
        #expect(lines[1].contains("NIKON Z 7"))
        #expect(lines[1].contains("action; sport"))

        let jsonData = try MetadataAnalyzer.exportSummaryJSON(analysis)
        let decoded = try JSONValue(data: jsonData)
        #expect(decoded["photoCount"].int == 3)
        #expect(decoded["totalViews"].int == 57)
        #expect(decoded["shutterSpeeds"].array.count == 3)
    }

    @Test("decodes legacy VisionSettings without provider and cleans local model JSON fences")
    func visionSettingsAndLocalJSON() throws {
        let legacyJSON = Data(#"{"model":"claude-sonnet-5","effort":"high","describe":true,"suggestTitle":true,"suggestTags":false,"assessQuality":true,"maxImageDimension":1568,"extraInstructions":""}"#.utf8)
        let settings = try JSONDecoder().decode(VisionSettings.self, from: legacyJSON)
        #expect(settings.provider == .claude)
        #expect(settings.model == "claude-sonnet-5")
        #expect(settings.suggestTags == false)
        #expect(settings.localServerURL == "http://127.0.0.1:11434/v1")

        let fenced = """
        Here is the analysis:
        ```json
        {"summary":"Harbour","suggestedTitle":"Harbour","suggestedTags":["harbour"],"subjects":["boats"],"quality":"Sharp","notes":""}
        ```
        """
        let extracted = LocalServerVision.extractJSONObject(from: fenced)
        let analysis = try JSONDecoder().decode(VisionAnalysis.self, from: Data(extracted.utf8))
        #expect(analysis.summary == "Harbour")
        #expect(analysis.suggestedTags == ["harbour"])

        let status = AppleVisionAnalyzer.status()
        #expect(!status.onDeviceSummary.isEmpty)
        #expect(!status.privateCloudSummary.isEmpty)
    }
}
