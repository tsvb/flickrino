import Foundation
import Testing
@testable import FlickrKit

@Suite("Photo filters")
struct PhotoFilterTests {
    private func date(_ string: String) -> Date {
        PhotoFilter.parseMySQLDate(string)!
    }

    @Test("a fresh filter sends nothing and reads as inactive")
    func empty() {
        let filter = PhotoFilter()
        #expect(filter.isActive == false)
        #expect(filter.activeCount == 0)
        #expect(filter.searchParameters().isEmpty)
    }

    @Test("builds the full search parameter set")
    func searchParameters() {
        var filter = PhotoFilter()
        filter.sort = .dateTakenAsc
        filter.text = "  harbour  "
        filter.tags = ["boats", "dusk"]
        filter.tagMode = .all
        filter.media = .photos
        filter.geo = .tagged
        filter.privacy = .privateOnly

        let params = filter.searchParameters()
        #expect(params["sort"] == "date-taken-asc")
        #expect(params["text"] == "harbour")
        #expect(params["tags"] == "boats,dusk")
        #expect(params["tag_mode"] == "all")
        #expect(params["media"] == "photos")
        #expect(params["has_geo"] == "1")
        #expect(params["privacy_filter"] == "5")
        // Every content type is selected, so the argument is left off entirely.
        #expect(params["content_types"] == nil)
    }

    @Test("excluding a content type sends the remaining ones")
    func contentTypes() {
        var filter = PhotoFilter()
        filter.contentTypes.remove(.screenshot)
        #expect(filter.searchParameters()["content_types"] == "0,2,3")
        #expect(filter.activeCount == 1)
    }

    @Test("'not geotagged' sends has_geo=0 rather than omitting it")
    func geoZeroIsNotAbsent() {
        var filter = PhotoFilter()
        filter.geo = .untagged
        #expect(filter.searchParameters()["has_geo"] == "0")
    }

    @Test("date bounds use each argument's expected format")
    func dateFormats() {
        var filter = PhotoFilter()
        filter.takenFrom = date("2026-03-01 00:00:00")
        filter.takenTo = date("2026-03-31 00:00:00")
        filter.uploadedFrom = date("2026-03-01 00:00:00")

        let params = filter.searchParameters()
        // Taken dates are MySQL datetimes; upload dates are Unix timestamps.
        #expect(params["min_taken_date"] == "2026-03-01 00:00:00")
        #expect(params["max_taken_date"]?.hasSuffix("23:59:59") == true)
        #expect(params["min_taken_date"]?.hasPrefix("2026-03-01") == true)
        #expect(Int(params["min_upload_date"] ?? "") != nil)
    }

    @Test("an inclusive 'to' bound covers the whole final day")
    func endOfDay() {
        var filter = PhotoFilter()
        filter.takenTo = date("2026-03-31 09:15:00")
        // A photo taken at 18:00 on the 31st must still fall inside the range.
        #expect(filter.searchParameters()["max_taken_date"] == "2026-03-31 23:59:59")
    }

    @Test("narrower methods only send what they accept")
    func methodSubsets() {
        var filter = PhotoFilter()
        filter.sort = .dateTakenDesc
        filter.text = "harbour"
        filter.tags = ["boats"]
        filter.geo = .tagged
        filter.media = .photos
        filter.privacy = .privateOnly
        filter.takenFrom = date("2026-03-01 00:00:00")

        let notInSet = filter.notInSetParameters()
        #expect(notInSet["media"] == "photos")
        #expect(notInSet["privacy_filter"] == "5")
        #expect(notInSet["min_taken_date"] != nil)
        #expect(notInSet["sort"] == nil)
        #expect(notInSet["text"] == nil)
        #expect(notInSet["has_geo"] == nil)

        let photoset = filter.photosetParameters()
        #expect(photoset.keys.sorted() == ["media", "privacy_filter"])
    }

    @Test("Flickr's own search gets the words, and the rest is reported as ignored")
    func searchTokensStayHere() {
        var filter = PhotoFilter()
        filter.text = #"beach is:untagged camera:nikon -"golden gate""#
        #expect(filter.searchParameters()["text"] == #"beach -"golden gate""#)
        #expect(filter.unsupported(by: .search).count == 1)

        filter.text = "is:untagged"
        #expect(filter.searchParameters()["text"] == nil)
        filter.text = "beach"
        #expect(filter.unsupported(by: .search).isEmpty)
    }

    @Test("reports which filters a method will ignore")
    func capabilityReporting() {
        var filter = PhotoFilter()
        filter.text = "harbour"
        filter.geo = .tagged
        filter.takenFrom = date("2026-03-01 00:00:00")

        #expect(filter.unsupported(by: .search).isEmpty)
        #expect(filter.unsupported(by: .notInSet) == ["text search", "location"])
        // Albums additionally cannot filter by date.
        #expect(filter.unsupported(by: .photoset).contains("capture date range"))
    }

    @Test("knows when sorting has to happen on our side")
    func sortLocation() {
        var filter = PhotoFilter()
        #expect(filter.sortIsServerSide(for: .photoset) == true, "no sort set means nothing to do")

        filter.sort = .dateTakenDesc
        #expect(filter.sortIsServerSide(for: .search) == true)
        #expect(filter.sortIsServerSide(for: .photoset) == false)
        #expect(filter.sortIsServerSide(for: .notInSet) == false)
    }

    @Test("client-side sort orders by capture date and parks unknowns at the end")
    func clientSideSort() {
        func photo(_ id: String, taken: String?) -> Photo {
            var json: [String: Any] = ["id": id, "secret": "s", "server": "1", "title": id]
            if let taken { json["datetaken"] = taken }
            return Photo(json: JSONValue(json))
        }

        let photos = [
            photo("middle", taken: "2026-03-15 12:00:00"),
            photo("unknown", taken: nil),
            photo("oldest", taken: "2020-01-01 08:00:00"),
            photo("newest", taken: "2026-08-01 19:30:00"),
        ]

        let descending = photos.sorted(by: .dateTakenDesc).map(\.id)
        #expect(descending == ["newest", "middle", "oldest", "unknown"])

        let ascending = photos.sorted(by: .dateTakenAsc).map(\.id)
        #expect(ascending == ["oldest", "middle", "newest", "unknown"])

        #expect(photos.sorted(by: nil).map(\.id) == photos.map(\.id))
    }

    @Test("MySQL date formatting and parsing stay exact across midnight, end-of-day, GMT, and custom timezones")
    func mysqlDateRoundTripAcrossTimeZones() throws {
        let gmt = TimeZone.gmt
        let midnight = try #require(PhotoFilter.parseMySQLDate("2026-01-01 00:00:00", timeZone: gmt))
        #expect(PhotoFilter.formatMySQLDate(midnight, timeZone: gmt) == "2026-01-01 00:00:00")

        let late = try #require(PhotoFilter.parseMySQLDate("2026-12-31 23:59:59", timeZone: gmt))
        #expect(PhotoFilter.formatMySQLDate(late, timeZone: gmt) == "2026-12-31 23:59:59")

        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let tokyoNoon = try #require(PhotoFilter.parseMySQLDate("2026-07-15 12:34:56", timeZone: tokyo))
        #expect(PhotoFilter.formatMySQLDate(tokyoNoon, timeZone: tokyo) == "2026-07-15 12:34:56")
        #expect(PhotoFilter.formatMySQLDate(tokyoNoon, timeZone: gmt) == "2026-07-15 03:34:56")
    }

    @Test("SavedSmartView scopes UserDefaults keys per account and sanitizes user IDs")
    func savedSmartViewAccountScoping() throws {
        #expect(SavedSmartView.defaultsKey(forUserID: nil) == SavedSmartView.legacyDefaultsKey)
        #expect(SavedSmartView.defaultsKey(forUserID: "   ") == SavedSmartView.legacyDefaultsKey)

        let keyA = SavedSmartView.defaultsKey(forUserID: "42@N00")
        let keyB = SavedSmartView.defaultsKey(forUserID: "99@N05")
        #expect(keyA == "\(SavedSmartView.legacyDefaultsKey).42_N00")
        #expect(keyB == "\(SavedSmartView.legacyDefaultsKey).99_N05")
        #expect(keyA != keyB)

        // Sanitizes unsafe characters while remaining backward-compatible with Codable
        let sanitized = SavedSmartView.accountScope(userID: "../evil/user@N00")
        #expect(!sanitized.contains("/"))
        #expect(!sanitized.contains(".."))

        var filter = PhotoFilter()
        filter.text = "is:geotagged"
        let view = SavedSmartView(name: "Mapped", icon: "map", filter: filter)
        let data = try JSONEncoder().encode(view)
        let decoded = try JSONDecoder().decode(SavedSmartView.self, from: data)
        #expect(decoded == view)
    }
}
