import CoreGraphics
import Foundation
import ImageIO
import SQLite3
import Testing
import UniformTypeIdentifiers
@testable import FlickrKit

@Suite("Security Regression Suite")
struct SecurityRegressionTests {

    @Test("URLValidator enforces strict HTTPS, host allowlists, and rejects injection vectors")
    func urlValidatorEnforcesAllowlists() {
        // Flickr media URLs
        #expect(URLValidator.isValidFlickrMediaURL(URL(string: "https://live.staticflickr.com/65535/12345_abc_b.jpg")!))
        #expect(URLValidator.isValidFlickrMediaURL(URL(string: "https://farm66.staticflickr.com/1/2_3_q.jpg")!))
        #expect(!URLValidator.isValidFlickrMediaURL(URL(string: "http://live.staticflickr.com/65535/12345_abc_b.jpg")!))
        #expect(!URLValidator.isValidFlickrMediaURL(URL(string: "file:///etc/passwd")!))
        #expect(!URLValidator.isValidFlickrMediaURL(URL(string: "https://evil-staticflickr.com/a.jpg")!))
        #expect(!URLValidator.isValidFlickrMediaURL(URL(string: "https://user:pass@live.staticflickr.com/a.jpg")!))

        // Flickr video URLs
        #expect(URLValidator.isValidFlickrVideoURL(URL(string: "https://www.flickr.com/photos/user/12345/play/hd/abc/")!))
        #expect(URLValidator.isValidFlickrVideoURL(URL(string: "https://cdn.yimg.com/video.mp4")!))
        #expect(!URLValidator.isValidFlickrVideoURL(URL(string: "http://www.flickr.com/play.mp4")!))
        #expect(!URLValidator.isValidFlickrVideoURL(URL(string: "https://attacker.example/video.mp4")!))

        // Web URL path injection prevention
        #expect(URLValidator.buildFlickrPhotoWebURL(owner: "12345@N01", photoID: "987654321") != nil)
        #expect(URLValidator.buildFlickrPhotoWebURL(owner: "../logout", photoID: "987654321") == nil)
        #expect(URLValidator.buildFlickrPhotoWebURL(owner: "12345@N01", photoID: "987?evil=1") == nil)
        #expect(URLValidator.buildFlickrAlbumWebURL(userID: "12345@N01", albumID: "721576") != nil)
        #expect(URLValidator.buildFlickrAlbumWebURL(userID: "", albumID: "721576") == nil)
        #expect(URLValidator.buildFlickrAlbumWebURL(userID: "12345@N01", albumID: "../delete") == nil)

        // Apple Maps query parameter injection prevention
        let mapsURL = URLValidator.buildAppleMapsURL(latitude: 37.7749, longitude: -122.4194, label: "Pier 39 & Bay = Fun#1")
        #expect(mapsURL != nil)
        if let mapsURL, let comps = URLComponents(url: mapsURL, resolvingAgainstBaseURL: false) {
            let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(items.count == 2)
            #expect(items["ll"] == "37.774900,-122.419400")
            #expect(items["q"] == "Pier 39 & Bay = Fun#1")
        }
        #expect(URLValidator.buildAppleMapsURL(latitude: .nan, longitude: 0, label: "x") == nil)
        #expect(URLValidator.buildAppleMapsURL(latitude: 95, longitude: 0, label: "x") == nil)
        #expect(URLValidator.buildAppleMapsURL(latitude: 0, longitude: -181, label: "x") == nil)

        // Local server SSRF / cleartext policy
        if case .validLoopback = URLValidator.validateLocalServerURL("http://127.0.0.1:11434/v1", allowRemoteHTTPS: false) {
            // expected
        } else {
            Issue.record("Loopback http://127.0.0.1 should be accepted")
        }
        if case .invalid = URLValidator.validateLocalServerURL("http://169.254.169.254/latest/meta-data", allowRemoteHTTPS: true) {
            // expected
        } else {
            Issue.record("Non-loopback cleartext http:// must always be rejected")
        }
        if case .invalid = URLValidator.validateLocalServerURL("file:///etc/passwd", allowRemoteHTTPS: true) {
            // expected
        } else {
            Issue.record("file:// scheme must be rejected")
        }
        if case .invalid = URLValidator.validateLocalServerURL("https://gpu.internal.example/v1", allowRemoteHTTPS: false) {
            // expected
        } else {
            Issue.record("Remote https:// must require explicit allowRemoteHTTPS opt-in")
        }
        if case .validRemoteHTTPS = URLValidator.validateLocalServerURL("https://gpu.internal.example/v1", allowRemoteHTTPS: true) {
            // expected
        } else {
            Issue.record("Remote https:// with opt-in should be accepted")
        }

        // Gemini model ID path/query injection
        #expect(URLValidator.validatedGeminiModelName("gemini-2.5-flash") == "gemini-2.5-flash")
        #expect(URLValidator.validatedGeminiModelName("models/gemma-3-12b-it") == "gemma-3-12b-it")
        #expect(URLValidator.validatedGeminiModelName("../v1/files?key=leak") == nil)
        #expect(URLValidator.validatedGeminiModelName("gemini?alt=media") == nil)
        #expect(URLValidator.validatedGeminiModelName("gemini#frag") == nil)
        #expect(URLValidator.validatedGeminiModelName("gemini 2.5") == nil)
    }

    @Test("HardenedSession redacts OAuth secrets, bearer tokens, and AI API keys")
    func sensitiveTextRedaction() {
        let raw = "oauth_token=abc123&oauth_token_secret=topsecret&Authorization: Bearer eyJhbGciOi.payload.sig sk-ant-api03-secretvalue12345 AIzaSyDummySecretKey1234567890"
        let redacted = HardenedSession.redactSensitiveText(raw)
        #expect(!redacted.contains("abc123"))
        #expect(!redacted.contains("topsecret"))
        #expect(!redacted.contains("eyJhbGciOi"))
        #expect(!redacted.contains("sk-ant-api03"))
        #expect(!redacted.contains("AIzaSyDummy"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("NumericGuards and JSONValue never trap on NaN, Infinity, or Int overflow")
    func numericSafetyGuards() {
        #expect(NumericGuards.safeInt(.nan) == nil)
        #expect(NumericGuards.safeInt(.infinity) == nil)
        #expect(NumericGuards.safeInt(-.infinity) == nil)
        #expect(NumericGuards.safeInt(Double(Int.max)) == nil)
        #expect(NumericGuards.safeInt(1e30) == nil)
        #expect(NumericGuards.safeInt(42.9) == 42)

        #expect(JSONValue.double(.nan).int == nil)
        #expect(JSONValue.double(.infinity).int == nil)
        #expect(JSONValue.string("1e308").int == nil)
        #expect(JSONValue.string("NaN").int == nil)

        // MetadataAnalyzer EXIF normalizers must not trap on infinity/huge rationals
        #expect(MetadataAnalyzer.normalizeFocalLength("1e308/0.1") == "1e308/0.1")
        #expect(MetadataAnalyzer.normalizeAperture("f/1e308/0.1") == "f/1e308/0.1")
        #expect(!MetadataAnalyzer.normalizeAperture("f/99999999999999999999999999").isEmpty)
    }

    @Test("NaN/Infinity embeddings never collapse library into 100% duplicates")
    func nanEmbeddingCannotCollapseLibrary() {
        let valid: [Float] = [1, 0, 0, 0]
        let poisoned: [Float] = [Float.nan, 0, 0, 0]
        let infVec: [Float] = [Float.infinity, 0, 0, 0]

        #expect(VisualFeatureExtractor.distance(valid, poisoned) == .greatestFiniteMagnitude)
        #expect(VisualFeatureExtractor.distance(valid, infVec) == .greatestFiniteMagnitude)
        #expect(VisualFeatureExtractor.normalizeL2(poisoned).isEmpty)
        #expect(VisualFeatureExtractor.normalizeL2(infVec).isEmpty)

        let nanBlob = VisualFeatureExtractor.encodeVector(poisoned)
        #expect(VisualFeatureExtractor.decodeVector(nanBlob).isEmpty)
    }

    @Test("GPXParser blocks Billion Laughs internal DTD expansion and symlinks")
    func gpxDTDAndSymlinkRejection() throws {
        let billionLaughs = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE gpx [
          <!ENTITY lol "lol">
          <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
        ]>
        <gpx version="1.1"><trk><name>&lol2;</name><trkseg>
          <trkpt lat="37.77" lon="-122.41"><time>2025-05-01T12:00:00Z</time></trkpt>
        </trkseg></trk></gpx>
        """
        #expect(throws: Error.self) {
            _ = try GPXParser.parse(data: Data(billionLaughs.utf8))
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("flickrino-gpx-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let target = tmpDir.appendingPathComponent("real.gpx")
        try "<gpx version=\"1.1\"><trk><trkseg><trkpt lat=\"10\" lon=\"20\"><time>2025-05-01T12:00:00Z</time></trkpt></trkseg></trk></gpx>"
            .write(to: target, atomically: true, encoding: .utf8)
        let symlink = tmpDir.appendingPathComponent("link.gpx")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

        #expect(throws: Error.self) {
            _ = try GPXParser.parse(url: symlink)
        }
    }

    @Test("UploadScanner rejects symlinks in single-file and directory scans")
    func uploadScannerRejectsSymlinks() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("flickrino-upload-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let secretFile = tmpDir.appendingPathComponent("id_rsa")
        try Data("PRIVATE KEY MATERIAL".utf8).write(to: secretFile)

        let symlinkPhoto = tmpDir.appendingPathComponent("vacation.jpg")
        try FileManager.default.createSymbolicLink(at: symlinkPhoto, withDestinationURL: secretFile)

        // Single-file drop must reject symlink
        let singleScan = UploadScanner.scan(urls: [symlinkPhoto])
        #expect(singleScan.isEmpty)

        // Directory scan must also reject symlink
        let dirScan = UploadScanner.scan(urls: [tmpDir])
        #expect(dirScan.isEmpty)
    }

    @Test("MetadataAnalyzer.exportCSV neutralizes spreadsheet formula injection")
    func csvFormulaInjectionNeutralized() {
        let photo = Photo(json: JSONValue([
            "id": "1001",
            "title": "=CMD|' /C calc'!A0",
            "tags": "+SUM(A1:A2) @import -evil",
            "latitude": "37.7749",
            "longitude": "-122.4194",
        ] as [String: Any]))
        let exif: [String: [ExifEntry]] = [
            "1001": [
                ExifEntry(tag: "Model", raw: "=1+1"),
                ExifEntry(tag: "LensModel", raw: "  +HYPERLINK(\"http://evil\")"),
            ]
        ]

        let csv = MetadataAnalyzer.exportCSV(photos: [photo], exif: exif)
        let lines = csv.split(separator: "\n")
        #expect(lines.count == 2)
        let row = String(lines[1])
        #expect(row.contains("'=CMD|"))
        #expect(row.contains("'=1+1"))
        #expect(row.contains("'+HYPERLINK"))
        #expect(row.contains("'+SUM(A1:A2)"))
        // Negative numeric coordinates remain intact (not prefixed with quote)
        #expect(row.contains(",-122.419400,"))
    }

    @Test("CSV export quotes Windows line breaks and neutralizes formulas hidden behind combining marks")
    func csvUsesScalarsNotCharacters() {
        #expect(MetadataAnalyzer.csvTextField("a\r\nb") == "\"a\r\nb\"")
        #expect(MetadataAnalyzer.csvTextField("a\nb") == "\"a\nb\"")
        #expect(MetadataAnalyzer.csvTextField("say \"hi\", now") == "\"say \"\"hi\"\", now\"")
        #expect(MetadataAnalyzer.csvTextField("=\u{301}1+1") == "'=\u{301}1+1")
        #expect(MetadataAnalyzer.csvTextField("\r\n=1+1") == "\"'\r\n=1+1\"")
        #expect(MetadataAnalyzer.csvTextField("Café 1-2") == "Café 1-2")
        #expect(MetadataAnalyzer.csvTextField("") == "")
        #expect(MetadataAnalyzer.csvTextField("  ") == "  ")
    }

    @Test("BackupExporter blocks path traversal identifiers and verifies canonical containment")
    func backupExporterPathContainment() {
        let evilPhoto = Photo(json: JSONValue([
            "id": "../../etc/passwd",
            "title": "../../../escape",
        ] as [String: Any]))
        let filename = BackupExporter.canonicalFilename(for: evilPhoto, extension: "../sh")
        #expect(!filename.contains("/"))
        #expect(filename.hasSuffix("_etcpasswd.sh"))
        let resolved = URL(fileURLWithPath: "/tmp/flickrino-root-test", isDirectory: true).appendingPathComponent(filename)
        #expect(SecureFileIO.isContained(resolved, inside: URL(fileURLWithPath: "/tmp/flickrino-root-test", isDirectory: true)))

        let root = URL(fileURLWithPath: "/tmp/flickrino-root-test", isDirectory: true)
        let inside = root.appendingPathComponent("Album/photo_123.jpg")
        let escaped = root.appendingPathComponent("../outside.jpg")
        #expect(SecureFileIO.isContained(inside, inside: root))
        #expect(!SecureFileIO.isContained(escaped, inside: root))
    }

    @Test("LibraryIndex enforces 0o700/0o600 permissions and safe parameterized writes")
    func libraryIndexPermissionsAndSQLSafety() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flickrino-db-sec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbURL = tmpDir.appendingPathComponent("library.sqlite")
        let index = LibraryIndex(fileURL: dbURL)

        let photo = Photo(json: JSONValue([
            "id": "555",
            "title": "Secret\u{0000}Photo",
            "secret": "privsecret",
            "server": "65535",
            "ispublic": 0,
        ] as [String: Any]))
        try await index.upsertPhotos([photo])
        try await index.replaceAlbums([Album(id: "alb' OR '1'='1", title: "Private")])
        try await index.addPhoto("555", toAlbum: "alb' OR '1'='1")

        let dirPerms = try FileManager.default.attributesOfItem(atPath: tmpDir.path)[.posixPermissions] as? Int
        let dbPerms = try FileManager.default.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? Int
        #expect(dirPerms == 0o700)
        #expect(dbPerms == 0o600)

        let loadedIDs = try await index.photoIDs(inAlbum: "alb' OR '1'='1")
        #expect(loadedIDs == ["555"])

        // Search with NUL byte must not break FTS5 quoting
        var nulFilter = PhotoFilter()
        nulFilter.text = "Secret\u{0000}Photo"
        let search = try await index.search(scope: .all, filter: nulFilter)
        #expect(search.total >= 0)
    }

    @Test("ImagePreparer strips GPS/EXIF metadata even on small upright JPEGs")
    func imagePreparerStripsEXIF() throws {
        // Build a 64x64 JPEG containing GPS + EXIF metadata
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = ctx.makeImage() else {
            Issue.record("Failed to create synthetic CGImage")
            return
        }

        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            Issue.record("Failed to create JPEG destination")
            return
        }
        let props: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.7749,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 122.4194,
                kCGImagePropertyGPSLongitudeRef: "W",
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensSerialNumber: "SECRET-SERIAL-9999",
            ],
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        let rawWithGPS = mutable as Data

        guard let prepared = ImagePreparer.jpegData(from: rawWithGPS, maxDimension: 1568) else {
            Issue.record("ImagePreparer returned nil for valid JPEG")
            return
        }

        guard let outSource = CGImageSourceCreateWithData(prepared as CFData, nil),
              let outProps = CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any] else {
            Issue.record("Prepared JPEG is unreadable")
            return
        }
        #expect(outProps[kCGImagePropertyGPSDictionary] == nil)
        #expect(outProps[kCGImagePropertyExifDictionary] == nil)
        #expect(!String(decoding: prepared, as: UTF8.self).contains("SECRET-SERIAL-9999"))
    }
}
