import Foundation
import Testing
@testable import FlickrKit

@Suite("Tag Manager Taxonomy Variants and Global Cleanup")
struct TagTaxonomyTests {
    @Test("TagTaxonomy spots formatting, plural, and typo variants while avoiding false positives")
    func variantDetection() throws {
        let counts = [
            // Formatting variants
            TagCount(tag: "new york", count: 42),
            TagCount(tag: "newyork", count: 14),
            TagCount(tag: "new-york", count: 3),
            TagCount(tag: "café", count: 8),
            TagCount(tag: "cafe", count: 15),

            // Singular / plural splits
            TagCount(tag: "sunset", count: 30),
            TagCount(tag: "sunsets", count: 5),
            TagCount(tag: "city", count: 22),
            TagCount(tag: "cities", count: 4),

            // Typos & transpositions
            TagCount(tag: "portrait", count: 50),
            TagCount(tag: "portait", count: 2),
            TagCount(tag: "mountain", count: 25),
            TagCount(tag: "mountian", count: 1),

            // Must NOT be paired as typos (short words or numbered years)
            TagCount(tag: "cat", count: 10),
            TagCount(tag: "car", count: 12),
            TagCount(tag: "hat", count: 7),
            TagCount(tag: "trip2023", count: 9),
            TagCount(tag: "trip2024", count: 11),
            TagCount(tag: "paris", count: 20),
            TagCount(tag: "2024", count: 18),
            TagCount(tag: "2025", count: 16),
        ]

        let groups = TagTaxonomy.findVariantGroups(in: counts)
        let byCanonical = Dictionary(uniqueKeysWithValues: groups.map { ($0.suggestedCanonical, $0) })

        let ny = try #require(byCanonical["new york"])
        #expect(ny.kind == .formatting)
        #expect(Set(ny.tags.map(\.tag)) == ["new york", "newyork", "new-york"])

        let cafe = try #require(byCanonical["cafe"])
        #expect(cafe.kind == .formatting)
        #expect(Set(cafe.tags.map(\.tag)) == ["cafe", "café"])

        let sunset = try #require(byCanonical["sunset"])
        #expect(sunset.kind == .plural)
        #expect(Set(sunset.tags.map(\.tag)) == ["sunset", "sunsets"])

        let city = try #require(byCanonical["city"])
        #expect(city.kind == .plural)
        #expect(Set(city.tags.map(\.tag)) == ["city", "cities"])

        let portrait = try #require(byCanonical["portrait"])
        #expect(portrait.kind == .typo)
        #expect(Set(portrait.tags.map(\.tag)) == ["portrait", "portait"])

        let mountain = try #require(byCanonical["mountain"])
        #expect(mountain.kind == .typo)
        #expect(Set(mountain.tags.map(\.tag)) == ["mountain", "mountian"])

        // Ensure no false positives for cat/car/hat or numbered tags
        let allGroupedTags = Set(groups.flatMap { $0.tags.map(\.tag) })
        #expect(!allGroupedTags.contains("cat"))
        #expect(!allGroupedTags.contains("car"))
        #expect(!allGroupedTags.contains("hat"))
        #expect(!allGroupedTags.contains("trip2023"))
        #expect(!allGroupedTags.contains("trip2024"))
        #expect(!allGroupedTags.contains("2024"))
        #expect(!allGroupedTags.contains("paris"))
    }

    @Test("planMerge, planRename, and planDelete deduplicate cleanly and skip unaffected photos")
    func mergeRenameDeletePlanning() {
        let photos = [
            Photo(id: "1", tags: ["street", "newyork", "new york", "night"]),
            Photo(id: "2", tags: ["new-york", "architecture"]),
            Photo(id: "3", tags: ["new york", "bridge"]),
            Photo(id: "4", tags: ["tokyo", "street"]),
        ]

        let mergePlan = TagTaxonomy.planMerge(
            sourceTags: ["newyork", "new-york", "new york"],
            into: "new york",
            photos: photos
        )
        // Photo 1 collapses duplicate variant; Photo 2 replaces new-york; Photos 3 & 4 are unchanged!
        #expect(mergePlan.map(\.photo.id) == ["1", "2"])
        #expect(mergePlan[0].newTags == ["street", "new york", "night"])
        #expect(mergePlan[1].newTags == ["new york", "architecture"])

        let renamePlan = TagTaxonomy.planRename(from: "street", to: "street photography", photos: photos)
        #expect(renamePlan.map(\.photo.id) == ["1", "4"])
        #expect(renamePlan[0].newTags.first == "street photography")

        let deletePlan = TagTaxonomy.planDelete(tags: ["newyork", "new-york"], photos: photos)
        // Flickr treats every spelling as the same tag, so all of them go.
        #expect(deletePlan.map(\.photo.id) == ["1", "2", "3"])
        #expect(deletePlan[0].newTags == ["street", "night"])
        #expect(deletePlan[1].newTags == ["architecture"])

        let symbols = [Photo(id: "5", tags: ["+++", "!!!"])]
        #expect(TagTaxonomy.planDelete(tags: ["+++"], photos: symbols).first?.newTags == ["!!!"])
    }

    @Test("LibraryIndex.photos(withAnyTag:) matches multi-word and Unicode tags exactly without substring false hits")
    func sqlitePhotosWithAnyTag() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos([
            Photo(id: "ny", title: "NYC", tags: ["new york", "street"]),
            Photo(id: "york", title: "York UK", tags: ["york", "cathedral"]),
            Photo(id: "cafe", title: "Paris Cafe", tags: ["Café", "morning"]),
        ])

        let nyHits = try await index.photos(withAnyTag: ["new york"])
        #expect(nyHits.map(\.id) == ["ny"])

        let yorkHits = try await index.photos(withAnyTag: ["york"])
        #expect(yorkHits.map(\.id) == ["york"])

        let unicodeHits = try await index.photos(withAnyTag: ["café"])
        #expect(unicodeHits.map(\.id) == ["cafe"])
    }

    @Test("Banded damerauLevenshtein, SymSpell distance-1 index, and long-tag distance-2 clustering match exact OSA semantics")
    func bandedEditDistanceAndLongTagVariants() throws {
        // Direct OSA Damerau-Levenshtein checks across maxDistance = 0, 1, 2
        #expect(TagTaxonomy.damerauLevenshtein(Array("portrait"), Array("portrait"), maxDistance: 1) == 0)
        #expect(TagTaxonomy.damerauLevenshtein(Array("portrait"), Array("portait"), maxDistance: 1) == 1)
        #expect(TagTaxonomy.damerauLevenshtein(Array("mountain"), Array("mountian"), maxDistance: 1) == 1)
        #expect(TagTaxonomy.damerauLevenshtein(Array("sunset"), Array("sunsat"), maxDistance: 1) == 1)
        #expect(TagTaxonomy.damerauLevenshtein(Array("sunset"), Array("sunxxx"), maxDistance: 1) == 2) // exceeds maxDistance=1

        #expect(TagTaxonomy.damerauLevenshtein(Array("photography"), Array("photogarpy"), maxDistance: 2) == 2)
        #expect(TagTaxonomy.damerauLevenshtein(Array("architecture"), Array("architecure"), maxDistance: 2) == 1)
        #expect(TagTaxonomy.damerauLevenshtein(Array("architecture"), Array("arhciteture"), maxDistance: 2) == 2)
        #expect(TagTaxonomy.damerauLevenshtein(Array("architecture"), Array("xxxxxxxxxxxx"), maxDistance: 2) == 3)
        #expect(TagTaxonomy.damerauLevenshtein(Array("abcdefghi"), Array("bacdefghi"), maxDistance: 2) == 1)

        // Long tags (>= 9 chars, maxDist=2), (8, 9) boundary, and leading-char transposition
        let counts = [
            TagCount(tag: "photography", count: 80),
            TagCount(tag: "photogarpy", count: 3),   // distance 2 (len >= 9)
            TagCount(tag: "landscape", count: 40),   // len 9
            TagCount(tag: "landscap", count: 2),     // len 8 -> (8,9) boundary distance 1
            TagCount(tag: "abxxxxxxx", count: 15),   // len 9 leading transposition
            TagCount(tag: "baxxxxxxx", count: 4),
            TagCount(tag: "day2023trip", count: 10), // differs only by digits -> NOT grouped
            TagCount(tag: "day2024trip", count: 12),
        ]

        let groups = TagTaxonomy.findVariantGroups(in: counts)
        let byCanonical = Dictionary(uniqueKeysWithValues: groups.map { ($0.suggestedCanonical, $0) })

        let photoGrp = try #require(byCanonical["photography"])
        #expect(photoGrp.kind == .typo)
        #expect(Set(photoGrp.tags.map(\.tag)) == ["photography", "photogarpy"])

        let landGrp = try #require(byCanonical["landscape"])
        #expect(landGrp.kind == .typo)
        #expect(Set(landGrp.tags.map(\.tag)) == ["landscape", "landscap"])

        let swapGrp = try #require(byCanonical["abxxxxxxx"])
        #expect(swapGrp.kind == .typo)
        #expect(Set(swapGrp.tags.map(\.tag)) == ["abxxxxxxx", "baxxxxxxx"])

        let allGrouped = Set(groups.flatMap { $0.tags.map(\.tag) })
        #expect(!allGrouped.contains("day2023trip"))
        #expect(!allGrouped.contains("day2024trip"))

        // Groups sorted descending by variantAssignmentCount
        let impacts = groups.map(\.variantAssignmentCount)
        #expect(impacts == impacts.sorted(by: >))
    }
}
