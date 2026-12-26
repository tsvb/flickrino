import FlickrKit
import Foundation
import Testing
@testable import Flickrino

@MainActor
@Suite("Backup runs")
struct BackupRunTests {
    private func makeServer() -> FakeFlickr {
        FakeFlickr(
            Dictionary(uniqueKeysWithValues: (1...5).map {
                (String($0), .init(title: "P\($0)", tags: ["tag"], file: Data("file \($0)".utf8)))
            }),
            albums: [
                .init(id: "a1", title: "Trip", photoIDs: ["1", "2"]),
                .init(id: "a2", title: "Best", photoIDs: ["2"]),
            ]
        )
    }

    private func start(
        _ run: BackupRun,
        _ scope: BackupRun.Scope,
        into folder: URL,
        model: AppModel,
        sidecars: Bool = false,
        retryFailuresOnly: Bool = false
    ) async {
        await run.start(
            scope: scope, into: folder, size: .original, skipExisting: true,
            writeSidecars: sidecars, organizeByAlbum: true, retryFailuresOnly: retryFailuresOnly, model: model
        )
    }

    /// Every visible file under `folder`, as a relative path.
    private func files(in folder: URL) -> Set<String> {
        Set((FileManager.default.subpaths(atPath: folder.path) ?? ["unreadable"]).filter {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue
        })
    }

    private let libraryFiles: Set<String> = [
        "Trip/P1_1.jpg", "Trip/P2_2.jpg", "Best/P2_2.jpg",
        "Not in an Album/P3_3.jpg", "Not in an Album/P4_4.jpg", "Not in an Album/P5_5.jpg",
    ]

    @Test("A library backup saves every photo into its albums, and the next one fetches only what is new")
    func fullLibrary() async throws {
        let server = makeServer()
        let model = try await makeSyncedModel(server)
        try await withTemporaryFolder { folder in
            let run = BackupRun()
            await start(run, .fullLibrary, into: folder, model: model)

            #expect(files(in: folder) == libraryFiles.union(["backup-manifest.json"]))
            #expect(FileManager.default.contents(atPath: folder.appendingPathComponent("Best/P2_2.jpg").path) == Data("file 2".utf8))
            #expect(server.requestCount("download") == 5)
            #expect(model.banner?.message == "Backup finished: 5 downloaded.")
            #expect(model.banner?.kind == .success)
            #expect(!run.isBusy)

            server.state.withLock {
                $0.photos["6"] = .init(title: "P6")
                $0.recent = ["6"]
                $0.requests = []
            }
            model.startIndexSync()
            try await finishSync(model)
            await start(run, .fullLibrary, into: folder, model: model)
            #expect(server.requests.filter { $0.hasPrefix("download") } == ["download:6"])
            #expect(model.banner?.message == "Backup finished: 1 downloaded, 5 skipped.")
        }
    }

    @Test("While the library is still being indexed, a backup lists every page from Flickr instead")
    func incompleteIndex() async throws {
        let server = makeServer()
        server.state.withLock { $0.pageSize = 2 }
        let model = makeModel(server)
        // The state after the first page of a first sync.
        try await model.libraryIndex.upsertPhotos([Photo(id: "1", title: "P1")])
        try await model.libraryIndex.setMetaValue(FakeFlickr.userID, for: "user_id")
        await model.refreshIndexStats()
        #expect(model.isLocalIndexReady && !model.isLocalIndexComplete)

        try await withTemporaryFolder { folder in
            await start(BackupRun(), .fullLibrary, into: folder, model: model)
            #expect(files(in: folder) == libraryFiles.union(["backup-manifest.json"]))
        }
    }

    @Test("If Flickr cannot list every photo, the backup does not start", arguments: [
        "flickr.people.getPhotos:3", "flickr.photosets.getPhotos",
    ])
    func refusesPartialList(failing: String) async throws {
        let server = makeServer()
        server.state.withLock { $0.pageSize = 2; $0.failing = [failing] }
        let model = makeModel(server)
        try await withTemporaryFolder { folder in
            let run = BackupRun()
            await start(run, .fullLibrary, into: folder, model: model)

            #expect(files(in: folder).isEmpty)
            #expect(server.requestCount("download") == 0)
            #expect(model.banner?.kind == .failure)
            #expect(model.banner?.message.hasPrefix("Backup not started") == true)
            #expect(!run.isBusy && run.lastSummary == nil)
        }
    }

    @Test("Failed photos are named, and retrying fetches only those into the same folders")
    func retriesFailures() async throws {
        let server = makeServer()
        let model = try await makeSyncedModel(server)
        server.state.withLock { $0.failing = ["download:2", "download:4"] }
        try await withTemporaryFolder { folder in
            let run = BackupRun()
            await start(run, .fullLibrary, into: folder, model: model)
            #expect(Set(run.failedPlanItems.map(\.photo.id)) == ["2", "4"])
            #expect(model.banner?.message == "Backup finished: 3 downloaded, 2 failed.")
            #expect(model.banner?.kind == .failure)

            server.state.withLock { $0.failing = []; $0.requests = [] }
            await start(run, .fullLibrary, into: folder, model: model, retryFailuresOnly: true)
            #expect(Set(server.requests) == ["download:2", "download:4"])
            #expect(model.banner?.message == "Backup finished: 2 downloaded.")
            #expect(run.failedPlanItems.isEmpty)
            #expect(files(in: folder) == libraryFiles.union(["backup-manifest.json"]))
        }
    }

    @Test("A stopped backup says it is incomplete, offers no partial retry, and can be resumed")
    func stopping() async throws {
        let server = makeServer()
        server.state.withLock { $0.photos["6"] = .init(title: "P6"); $0.photos["7"] = .init(title: "P7") }
        let model = try await makeSyncedModel(server)
        // Four downloads run at once, so after one finishes and four hang, two are never tried.
        let first = try #require(model.photos.first?.id)
        server.state.withLock { $0.held = Set($0.photos.keys.filter { $0 != first }.map { "download:\($0)" }) }
        try await withTemporaryFolder { folder in
            let run = BackupRun()
            let task = Task { await start(run, .fullLibrary, into: folder, model: model) }
            try await eventually("the first photo is saved and the rest are loading") {
                server.requestCount("download") == 5
            }
            #expect(run.isRunning)
            task.cancel()
            await task.value

            #expect(!run.isBusy)
            #expect(model.banner?.message == "Backup stopped: 1 of 7 photos saved. Start it again to get the rest.")
            #expect(model.banner?.kind == .info)
            #expect(run.failedPlanItems.isEmpty)
            #expect(run.lastSummary?.failures.isEmpty == true)
            #expect(run.progress?.completed == 1 && run.progress?.total == 7)
            #expect(files(in: folder).count == 1)

            server.state.withLock { $0.held = [] }
            await start(run, .fullLibrary, into: folder, model: model)
            #expect(model.banner?.message == "Backup finished: 6 downloaded, 1 skipped.")
            #expect(files(in: folder).count == libraryFiles.count + 3)
        }
    }

    @Test("Backing up one album or the selection saves just those photos, with details when asked")
    func smallerScopes() async throws {
        let model = try await makeSyncedModel(makeServer())
        try await withTemporaryFolder { folder in
            let album = try #require(model.albums.first { $0.title == "Trip" })
            await start(BackupRun(), .album(album), into: folder, model: model)
            #expect(files(in: folder) == ["Trip/P1_1.jpg", "Trip/P2_2.jpg", "backup-manifest.json"])
        }
        try await withTemporaryFolder { folder in
            model.selection = ["3", "5"]
            await start(BackupRun(), .selected, into: folder, model: model)
            #expect(files(in: folder) == ["P3_3.jpg", "P5_5.jpg"])
        }
        try await withTemporaryFolder { folder in
            await start(BackupRun(), .selected, into: folder, model: model, sidecars: true)
            #expect(files(in: folder) == [
                "P3_3.jpg", "P5_5.jpg", "P3_3.jpg.json", "P5_5.jpg.json", "backup-manifest.json",
            ])
            let sidecar = try String(contentsOf: folder.appendingPathComponent("P3_3.jpg.json"), encoding: .utf8)
            #expect(sidecar.contains(#""tag""#))
        }
    }
}
