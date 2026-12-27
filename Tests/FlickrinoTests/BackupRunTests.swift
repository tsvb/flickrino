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
        retryFailuresOnly: Bool = false,
        acceptStaleLibrary: Bool = false
    ) async {
        await run.start(
            scope: scope, into: folder, size: .original, skipExisting: true,
            writeSidecars: sidecars, organizeByAlbum: true, retryFailuresOnly: retryFailuresOnly,
            acceptStaleLibrary: acceptStaleLibrary, model: model
        )
    }

    private func manifest(in folder: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: folder.appendingPathComponent("backup-manifest.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Every visible file under `folder`, as a relative path.
    private func files(in folder: URL) -> Set<String> {
        Set((FileManager.default.subpaths(atPath: folder.path) ?? ["unreadable"]).filter {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue && !$0.hasPrefix(".")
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
            let manifest = try manifest(in: folder)
            #expect(manifest["totalPhotos"] as? Int == 5)
            #expect(manifest["scope"] as? String == "Entire Library")
        }
    }

    @Test("A backup checks Flickr first, so photos added elsewhere since the last sync are in it")
    func syncsFirst() async throws {
        let server = makeServer()
        let model = try await makeSyncedModel(server)
        server.state.withLock {
            $0.photos["6"] = .init(title: "P6")
            $0.recent = ["6"]
            $0.albums[1].photoIDs.append("6")
        }
        try await withTemporaryFolder { folder in
            await start(BackupRun(), .fullLibrary, into: folder, model: model)
            #expect(files(in: folder).contains("Best/P6_6.jpg"))
            #expect(model.banner?.message == "Backup finished: 6 downloaded.")
        }
    }

    @Test("If Flickr can't be checked, nothing is backed up until that is accepted, and the manifest gives the library's date")
    func staleLibrary() async throws {
        let server = makeServer()
        let model = try await makeSyncedModel(server)
        server.state.withLock { $0.failing = ["flickr.photos.recentlyUpdated"] }
        try await withTemporaryFolder { folder in
            let run = BackupRun()
            await start(run, .fullLibrary, into: folder, model: model)
            #expect(run.staleLibrary?.lastSync != nil)
            #expect(!run.isBusy && run.lastSummary == nil)
            #expect(files(in: folder).isEmpty)

            await start(run, .fullLibrary, into: folder, model: model, acceptStaleLibrary: true)
            #expect(run.staleLibrary == nil)
            #expect(files(in: folder) == libraryFiles.union(["backup-manifest.json"]))
            let manifest = try manifest(in: folder)
            #expect(manifest["libraryAsOf"] != nil)
        }
    }

    @Test("If an album can't be read, a backup that needs it asks before leaving photos out")
    func unreadAlbum() async throws {
        let server = makeServer()
        let model = try await makeSyncedModel(server)
        server.state.withLock {
            $0.photos["9"] = .init(title: "P9", file: Data("file 9".utf8))
            $0.albums[0].photoIDs.append("9")
            $0.recent = ["9"]
            $0.failing = ["flickr.photosets.getPhotos:a1"]
        }
        let albums = server.state.withLock { $0.albums.map { Album(id: $0.id, title: $0.title) } }
        try await withTemporaryFolder { folder in
            for scope in [BackupRun.Scope.fullLibrary, .album(albums[0])] {
                let run = BackupRun()
                await start(run, scope, into: folder, model: model)
                #expect(run.staleLibrary?.unreadAlbums == 1)
                #expect(files(in: folder).isEmpty)
            }
            // The other album isn't affected.
            await start(BackupRun(), .album(albums[1]), into: folder, model: model)
            #expect(files(in: folder).contains("Best/P2_2.jpg"))

            server.state.withLock { $0.failing = [] }
            await start(BackupRun(), .fullLibrary, into: folder, model: model)
            #expect(files(in: folder).contains("Trip/P9_9.jpg"))
        }
    }

    @Test("A photo deleted while the library is being listed doesn't make the backup miss another one")
    func listShiftsWhileReading() async throws {
        let server = makeServer()
        let model = makeModel(server)
        server.state.withLock {
            $0.pageSize = 2
            $0.shiftsOnce = "1"
        }
        try await withTemporaryFolder { folder in
            await start(BackupRun(), .fullLibrary, into: folder, model: model)
            #expect(files(in: folder) == libraryFiles.subtracting(["Trip/P1_1.jpg"]).union(["backup-manifest.json"]))
        }
    }

    @Test("Without a connection, the backup stops with one message instead of a list of failures")
    func stopsWithoutConnection() async throws {
        let server = makeServer()
        server.state.withLock { state in (6...40).forEach { state.photos[String($0)] = .init(title: "P\($0)") } }
        let model = try await makeSyncedModel(server)
        server.state.withLock { $0.dropped = ["download", "flickr.test.login"] }
        try await withTemporaryFolder { folder in
            let run = BackupRun(reconnectPatience: .zero)
            await start(run, .fullLibrary, into: folder, model: model)
            #expect(run.lastSummary?.stopReason == .unreachable)
            #expect(run.failedPlanItems.isEmpty)
            #expect(model.banner?.message.hasPrefix("Backup stopped. ") == true)
            #expect(model.banner?.message.hasSuffix("0 of 40 photos saved. Start it again to get the rest.") == true)
            #expect(model.banner?.kind == .failure)
        }
    }

    @Test("Signing out stops a backup")
    func signingOutStops() async throws {
        let server = makeServer()
        let model = try await makeSyncedModel(server)
        server.state.withLock { $0.held = ["download"] }
        try await withTemporaryFolder { folder in
            let run = BackupRun()
            let task = Task { await start(run, .fullLibrary, into: folder, model: model) }
            try await eventually("photos are loading") { server.requestCount("download") > 0 }
            model.token = nil
            model.transfers.stopAll()
            await task.value
            #expect(!run.isBusy)
            #expect(files(in: folder).isEmpty)
        }
    }

    @Test("A backup folder that is gone is asked about, never replaced by Downloads")
    func missingDestination() async throws {
        try await withTemporaryFolder { folder in
            let fallback = folder.appendingPathComponent("Downloads")
            let backup = folder.appendingPathComponent("Backup", isDirectory: true)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let bookmark = try backup.bookmarkData()
            func restore(_ bookmark: Data?, _ path: String) -> BackupDestination? {
                BackupDestination.restore(bookmark: bookmark, path: path, fallback: fallback).0
            }
            func isBackup(_ destination: BackupDestination?) -> Bool {
                guard case let .available(url) = destination else { return false }
                return url.resolvingSymlinksInPath().path == backup.path
            }
            #expect(restore(nil, "") == .available(fallback))
            #expect(isBackup(restore(nil, backup.path)))
            #expect(isBackup(restore(bookmark, backup.path)))

            try FileManager.default.removeItem(at: backup)
            for destination in [restore(nil, backup.path), restore(bookmark, backup.path)] {
                guard case .missing = destination else { Issue.record("\(String(describing: destination))"); continue }
            }
        }
    }

    @Test("In the App Sandbox, no backup folder is suggested, because only a chosen one can be written to")
    func sandboxedDestination() {
        #expect(BackupDestination.fallback(isSandboxed: true) == nil)
        #expect(BackupDestination.fallback(isSandboxed: false)?.lastPathComponent == "Downloads")
        #expect(BackupDestination.restore(bookmark: nil, path: "", fallback: nil) == (nil, false))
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
