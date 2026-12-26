import FlickrKit
import Foundation
import Synchronization
import Testing
@testable import Flickrino

/// Opening Duplicates, and the full visual scan.
@MainActor
@Suite("Duplicate Scan", .serialized)
struct DuplicateScanTests {
    /// 1 and 2 are copies under different titles; 3 and 4 only share a camera's file name; 5 has no match.
    private let library: [Photo] = [
        ("1", "IMG_1234", "2015-06-01 12:20:31"), ("2", "Beach day", "2015-06-01 12:20:31"),
        ("3", "IMG_0001", "2012-03-04 10:11:12"), ("4", "IMG_0001", "2019-08-09 20:21:22"),
        ("5", "Forest", "2020-01-02 03:04:05"),
    ].map { id, title, taken in
        Photo(id: id, title: title, dateTaken: Photo.parseDateTaken(taken), originalWidth: 4000, originalHeight: 3000)
    }

    private final class Fingerprints: Sendable {
        let requested = Mutex<[String]>([])
        let error = Mutex<(any Error)?>(nil)

        func make(for photo: Photo) throws -> VisualFeatureExtractor.Embedding {
            requested.withLock { $0.append(photo.id) }
            if let error = error.withLock({ $0 }) { throw error }
            let vectors: [String: [Float]] = ["1": [1, 0, 0], "2": [1, 0, 0], "3": [0, 1, 0], "4": [0, 0, 1], "5": [0, -1, 0]]
            return .init(revision: 2, vector: vectors[photo.id] ?? [])
        }

        func takeRequests() -> [String] { requested.withLock { defer { $0 = [] }; return $0.sorted() } }
    }

    private func open() async throws -> (AppModel, Fingerprints) {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(library)
        let model = makeModel(FakeFlickr([:]), index: index)
        let fingerprints = Fingerprints()
        model.makeFingerprint = { try fingerprints.make(for: $0) }
        return (model, fingerprints)
    }

    private func scan(_ model: AppModel, everything: Bool = false) async throws {
        model.startDuplicateScan(in: library, runVisualExtraction: everything, options: .init())
        try await eventually("the scan ends") { !model.activity.isScanningDuplicates }
    }

    @Test("Opening Duplicates compares only likely copies, and says how many photos are left")
    func comparesLikelyCopies() async throws {
        let (model, fingerprints) = try await open()
        try await scan(model)
        #expect(fingerprints.takeRequests() == ["1", "2", "3", "4"])
        #expect(model.duplicateGroups.map(\.kind) == [.visualDuplicate])
        #expect(model.duplicateGroups.first.map { Set($0.photos.map(\.id)) } == ["1", "2"])
        #expect(model.duplicateScanUncomparedCount == 1)

        // What was learned is kept.
        try await scan(model)
        #expect(fingerprints.takeRequests().isEmpty)
        try await scan(model, everything: true)
        #expect(fingerprints.takeRequests() == ["5"])
        #expect(model.duplicateScanUncomparedCount == 0)
    }

    @Test("Copies that can't be compared stay possible, and are tried a few more times")
    func failedComparisons() async throws {
        let (model, fingerprints) = try await open()
        fingerprints.error.withLock { $0 = URLError(.notConnectedToInternet) }
        for _ in 1...4 {
            try await scan(model)
            #expect(fingerprints.takeRequests().count == 4)
        }
        #expect(model.duplicateGroups.map(\.kind) == [.possible])
        #expect(model.duplicateScanUncomparedCount == 5 && !model.areUncomparedPhotosUnreadable)

        fingerprints.error.withLock { $0 = VisionError.imageUnreadable }
        for attempt in 1...4 {
            try await scan(model)
            #expect(fingerprints.takeRequests().count == (attempt < 4 ? 4 : 0))
        }
        #expect(model.duplicateGroups.map(\.kind) == [.possible])
        #expect(model.duplicateScanUncomparedCount == 5 && !model.areUncomparedPhotosUnreadable)

        // Asking for a scan tries them all.
        try await scan(model, everything: true)
        #expect(fingerprints.takeRequests().count == 5)
        #expect(model.duplicateScanUncomparedCount == 5 && model.areUncomparedPhotosUnreadable)
        fingerprints.error.withLock { $0 = nil }
        try await scan(model, everything: true)
        #expect(model.duplicateGroups.map(\.kind) == [.visualDuplicate])
        #expect(model.duplicateScanUncomparedCount == 0)
    }

    @Test("A new scan keeps the fingerprints that the one it replaces had finished")
    func replacedScanKeepsItsWork() async throws {
        let (model, fingerprints) = try await open()
        let isBlocked = Mutex(true)
        model.makeFingerprint = { photo in
            if photo.id == "4" { while isBlocked.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) } }
            return try fingerprints.make(for: photo)
        }
        model.startDuplicateScan(in: library, runVisualExtraction: false, options: .init())
        try await eventually("three are done") { fingerprints.requested.withLock { $0.count } == 3 }
        try await Task.sleep(for: .milliseconds(100)) // For the model to receive the third.
        // The groups can be dealt with meanwhile.
        #expect(model.activity.isScanningDuplicates && !model.activity.isDuplicateScanBlocking)
        isBlocked.withLock { $0 = false }
        _ = fingerprints.takeRequests()
        try await scan(model)
        #expect(Set(fingerprints.takeRequests()).isSubset(of: ["4"]))
        #expect(model.duplicateGroups.map(\.kind) == [.visualDuplicate])
    }

    @Test("Stop also ends the comparisons that would have started on their own")
    func stopMeansStop() async throws {
        let (model, fingerprints) = try await open()
        model.makeFingerprint = { photo in
            _ = try? fingerprints.make(for: photo)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        model.startDuplicateScan(in: library, runVisualExtraction: true, options: .init())
        try await eventually("it is comparing") { fingerprints.requested.withLock { $0.count } == 4 }
        #expect(model.activity.isDuplicateScanBlocking)
        model.startDuplicateScan(in: library, runVisualExtraction: false, options: .init(sensitivity: .broad))
        _ = fingerprints.takeRequests()
        model.stopDuplicateScan()
        try await eventually("everything stops") { !model.activity.isScanningDuplicates }
        try await scan(model)
        #expect(fingerprints.takeRequests().isEmpty)

        model.makeFingerprint = { try fingerprints.make(for: $0) }
        model.allowAutomaticDuplicateComparison()
        try await scan(model)
        #expect(fingerprints.takeRequests() == ["1", "2", "3", "4"])
    }

    @Test("A photo deleted during a scan doesn't come back when it ends")
    func deletedDuringScan() async throws {
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(library)
        let model = makeModel(FakeFlickr(["1": .init(), "2": .init()]), index: index)
        let fingerprints = Fingerprints()
        let isBlocked = Mutex(true)
        model.makeFingerprint = { photo in
            while isBlocked.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
            return try fingerprints.make(for: photo)
        }
        model.startDuplicateScan(in: library, runVisualExtraction: false, options: .init())
        try await eventually("the first groups are shown") { model.activity.isDuplicateScanInBackground }
        let group = try #require(model.duplicateGroups.first)
        await model.resolveDuplicateGroup(
            group, keeper: library[0], others: [library[1]], mergeTags: false, mergeAlbums: false, deleteOthers: true
        )
        #expect(model.deletedPhotoIDs == ["2"])
        isBlocked.withLock { $0 = false }
        try await eventually("the scan ends") { !model.activity.isScanningDuplicates }
        #expect(model.duplicateGroups.isEmpty)
        #expect(model.duplicateScanUncomparedCount == 1)
    }

    @Test("A scan of many photos waits for every comparison")
    func manyPhotos() async throws {
        // An optimized build once let the scan go on while photos were still being compared, and crashed.
        let photos = (1...200).map { id in
            Photo(id: "\(id)", title: "Harbor", dateTaken: Photo.parseDateTaken("2015-06-01 12:20:31"), originalWidth: 4000, originalHeight: 3000)
        }
        let index = LibraryIndex(inMemory: true)
        try await index.upsertPhotos(photos)
        let model = makeModel(FakeFlickr([:]), index: index)
        let running = Mutex(0)
        model.makeFingerprint = { photo in
            running.withLock { $0 += 1 }
            defer { running.withLock { $0 -= 1 } }
            try await Task.sleep(for: .microseconds(Int.random(in: 0...400)))
            if photo.id == "7" { throw VisionError.imageUnreadable }
            return .init(revision: 2, vector: [1, 0, 0])
        }
        for scan in 1...5 {
            model.startDuplicateScan(in: photos, runVisualExtraction: true, options: .init())
            try await eventually("scan \(scan) ends") { !model.activity.isScanningDuplicates }
            #expect(running.withLock { $0 } == 0)
            #expect(model.duplicateScanUncomparedCount == 1)
        }
        #expect(try await index.loadEmbeddings().count == 199)
    }
}
