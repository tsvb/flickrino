import FlickrKit
import Foundation
import Testing
@testable import Flickrino

/// SplitMix64, so that a failing seed can be run again.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Random sequences of edits, syncs, uploads, and backups on a Flickr that fails at random, checked
/// after every step and again once the faults are gone.
///
///     swift test --filter RandomizedTests                                 # a few fixed seeds
///     RANDOM_SEEDS=1000-1200 swift test --filter RandomizedTests          # many
///     RANDOM_SEEDS=1042-1042 RANDOM_LOG=1 swift test --filter RandomizedTests
@MainActor
@Suite("Randomized faults")
struct RandomizedTests {
    nonisolated static let seeds: [UInt64] = {
        let parts = (ProcessInfo.processInfo.environment["RANDOM_SEEDS"] ?? "1-6").split(separator: "-").compactMap { UInt64($0) }
        return parts.count == 2 && parts[0] <= parts[1] ? Array(parts[0]...parts[1]) : [1]
    }()

    @Test("Whatever fails, the app ends up agreeing with Flickr and says what it did", arguments: seeds)
    func survives(seed: UInt64) async throws {
        try await withTemporaryFolder { folder in
            let run = try await RandomRun(seed: seed, folder: folder)
            try await run.play(steps: 30)
            if !run.hasFailed { try await run.settle() }
        }
    }
}

@MainActor
private final class RandomRun {
    let seed: UInt64
    var random: SeededGenerator
    let folder: URL
    let server: FakeFlickr
    let model: AppModel
    let backup = BackupRun()
    let backupFolder: URL
    var log: [String] = []
    var hasFailed = false
    /// Whether the album list can't be read in this step, which leaves the sidebar as it was.
    var hidesAlbumList = false
    /// Photos whose copy on this Mac may be older than Flickr's: changed elsewhere, or a lost reply.
    var doubtful: Set<String> = []
    var doubtfulAlbums: Set<String> = []
    /// Albums whose order changed. The fake server gives no change dates, so only a full sync sees that.
    var reorderedAlbums: Set<String> = []
    var everChanged: [String] = []
    var fileCounter = 0
    var markerCounter = 0

    init(seed: UInt64, folder: URL) async throws {
        self.seed = seed
        self.folder = folder
        var generator = SeededGenerator(state: seed)
        backupFolder = folder.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)

        var photos: [String: FakeFlickr.Remote] = [:]
        let count = Int.random(in: 6...30, using: &generator)
        for i in 1...count {
            photos[String(i)] = .init(
                title: "P\(i)", description: Bool.random(using: &generator) ? "D\(i)" : "",
                tags: ["red", "blue", "green", "gold"].filter { _ in Bool.random(using: &generator) },
                isPublic: Bool.random(using: &generator),
                dateTaken: String(format: "2024-05-%02d 10:00:00", i),
                location: Bool.random(using: &generator) ? (Double(i), Double(-i)) : nil,
                file: Data("file \(i) v1".utf8)
            )
        }
        var albums: [FakeFlickr.RemoteAlbum] = []
        for k in 1...3 {
            var ids: [String] = []
            for i in 1...count where Int.random(in: 0..<3, using: &generator) == 0 { ids.append(String(i)) }
            ids.shuffle(using: &generator)
            albums.append(.init(id: "a\(k)", title: "Album \(k)", photoIDs: ids.isEmpty ? ["1"] : ids))
        }
        let pageSize = [2, 5, 500].randomElement(using: &generator)!
        random = generator
        server = FakeFlickr(photos, albums: albums)
        server.state.withLock { $0.pageSize = pageSize }
        model = makeModel(server)
        model.startIndexSync(forceFull: true)
        try await finishSync(model)
        try #require(model.isLocalIndexComplete)
        await model.loadPhotos(reset: true)
    }

    // MARK: Faults

    private static let writes = [
        "setMeta", "setTags", "addTags", "setPerms", "setDates", "licenses.setLicense",
        "geo.setLocation", "geo.removeLocation", "delete", "getInfo",
    ].map { "flickr.photos." + $0 }
    private static let others = [
        "flickr.people.getPhotos", "flickr.photos.recentlyUpdated", "flickr.photosets.getList", "flickr.photosets.getPhotos",
        "flickr.photosets.addPhoto", "flickr.photosets.reorderPhotos", "flickr.photosets.removePhotos",
        "flickr.photosets.editMeta", "flickr.photosets.create", "upload", "download",
    ]

    private func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }

    private func pickKeys(_ methods: [String], _ percent: Int) -> Set<String> {
        var keys: Set<String> = []
        for method in methods {
            if chance(percent / 5) { keys.insert(method) }
            guard chance(percent) else { continue }
            let details = method.contains("photosets") ? server.state.withLock { $0.albums.map(\.id) }
                : method == "flickr.people.getPhotos" || method.hasSuffix("recentlyUpdated") ? ["1", "2", "3"]
                : method == "upload" ? (0...2).map { "up\(fileCounter + $0)" }
                : remoteIDs
            for detail in details where chance(35) { keys.insert("\(method):\(detail)") }
        }
        return keys
    }

    private func setFaults() {
        hidesAlbumList = false
        guard chance(70) else { return clearFaults() }
        let failing = pickKeys(Self.writes + Self.others, 25)
        let dropped = pickKeys(Self.writes + Self.others, 15)
        server.state.withLock { $0.failing = failing; $0.dropped = dropped }
        hidesAlbumList = failing.union(dropped).contains("flickr.photosets.getList")
        note("  failing \(failing.sorted()) dropped \(dropped.sorted())")
    }

    private func clearFaults() {
        server.state.withLock { $0.failing = []; $0.dropped = []; $0.held = [] }
    }

    // MARK: State

    private var remote: [String: FakeFlickr.Remote] { server.state.withLock { $0.photos } }
    private var remoteAlbums: [FakeFlickr.RemoteAlbum] { server.state.withLock { $0.albums } }
    private var remoteIDs: [String] { remote.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    private func note(_ line: String) {
        log.append(line)
        if ProcessInfo.processInfo.environment["RANDOM_LOG"] != nil { print("SEED \(seed) \(line)") }
    }

    private func check(_ condition: Bool, _ what: @autoclosure () -> String) {
        // Later problems mostly follow from the first.
        guard !condition, !hasFailed else { return }
        hasFailed = true
        Issue.record("seed \(seed): \(what())\n\(log.suffix(12).joined(separator: "\n"))")
    }

    private static func text(_ photo: FakeFlickr.Remote) -> String {
        let place = photo.location.map { "\($0.latitude),\($0.longitude)" } ?? "-"
        return "\(photo.title)|\(photo.description)|\(photo.tags.map { $0.lowercased() }.sorted())|\(photo.isPublic)\(photo.isFriend)\(photo.isFamily)|\(photo.dateTaken)|\(photo.license)|\(place)"
    }

    private static func text(_ photo: Photo) -> String {
        let place = photo.latitude.flatMap { lat in photo.longitude.map { "\(lat),\($0)" } } ?? "-"
        let date = photo.dateTaken.map(dateFormatter.string) ?? ""
        return "\(photo.title)|\(photo.description)|\(photo.tags.map { $0.lowercased() }.sorted())|\(photo.isPublic)\(photo.isFriend)\(photo.isFamily)|\(date)|\(photo.license)|\(place)"
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// Runs `work` and records which photos and albums changed on Flickr meanwhile.
    private func tracking(_ work: () async throws -> Void) async rethrows -> (photos: Set<String>, albums: Set<String>) {
        let before = remote.mapValues(Self.text), albumsBefore = remoteAlbums
        try await work()
        server.state.withLock { state in
            // On Flickr, a deleted photo leaves its albums too.
            for index in state.albums.indices { state.albums[index].photoIDs.removeAll { state.photos[$0] == nil } }
        }
        let after = remote.mapValues(Self.text), albumsAfter = remoteAlbums
        let photos = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        let old = Dictionary(uniqueKeysWithValues: albumsBefore.map { ($0.id, $0) })
        let new = Dictionary(uniqueKeysWithValues: albumsAfter.map { ($0.id, $0) })
        let albums = Set(old.keys).union(new.keys).filter {
            old[$0]?.photoIDs != new[$0]?.photoIDs || old[$0]?.title != new[$0]?.title
        }
        reorderedAlbums.formUnion(albums.filter { old[$0]?.photoIDs.count == new[$0]?.photoIDs.count })
        everChanged += photos.sorted()
        let recent = Array(Set(everChanged)).sorted()
        server.state.withLock { $0.recent = recent }
        return (photos, albums)
    }

    // MARK: Steps

    func play(steps: Int) async throws {
        for step in 1...steps where !hasFailed {
            setFaults()
            let choice = Int.random(in: 0..<18, using: &random)
            note("\(step): \(choice)")
            switch choice {
            case 0...5: try await bulkEdit()
            case 6: await relativeEdit()
            case 7: await saveOne()
            case 8: await deleteSome()
            case 9, 10: await changeAlbum()
            case 11: try await sync()
            case 12: try await uploadSome()
            case 13: try await backUp()
            case 14, 15, 16: try await overlap()
            default: await changeElsewhere()
            }
            note("  banner: \(model.banner.map { "\($0.kind) \($0.message)" } ?? "none")")
            if chance(40) { await changeView() }
            note("  selected \(model.selection.sorted())")
            try await checkIdle()
            await checkIndex()
        }
    }

    private func somePhotos() -> [Photo] {
        let shown = model.photos
        guard !shown.isEmpty else { return [] }
        return Array(shown.shuffled(using: &random).prefix(Int.random(in: 1...shown.count, using: &random)))
    }

    /// Edits with a fixed outcome, which can be compared with what is on Flickr afterward.
    private func bulkEdit() async throws {
        let targets = somePhotos()
        guard !targets.isEmpty else { return }
        model.selection = Set(targets.map(\.id))
        model.banner = nil
        let kind = Int.random(in: 0..<7, using: &random)
        let stops = chance(15)
        note("  edit \(kind) of \(targets.map(\.id)) stops \(stops)")
        var isDone: (FakeFlickr.Remote) -> Bool = { _ in true }
        let changed = await tracking {
            let work: Task<Void, Never>
            switch kind {
            case 0:
                let visibility = [PhotoVisibility.privateOnly, .publicAll].randomElement(using: &random)!
                isDone = { $0.isPublic == visibility.isPublic }
                work = Task { await model.bulkSetVisibility(visibility, for: targets) }
            case 1:
                isDone = { $0.license == "4" }
                work = Task { await model.bulkSetLicense(FlickrLicense(rawValue: "4")!, for: targets) }
            case 2:
                isDone = { $0.tags.contains("new") && !$0.tags.contains("red") }
                work = Task { _ = await model.bulkEditTags(adding: ["new"], removing: ["red"], for: targets) }
            case 3:
                isDone = { $0.description == "Same" }
                work = Task { _ = await model.bulkEditDescription(mode: .replace, text: "Same", for: targets) }
            case 4:
                isDone = { $0.location?.latitude == 12 }
                work = Task {
                    await model.bulkSetLocation(latitude: 12, longitude: 34, place: PlaceInfo(city: "Town"), for: targets)
                }
            case 5:
                isDone = { $0.location == nil }
                work = Task { await model.bulkRemoveLocation(for: targets) }
            default:
                isDone = { !$0.description.isEmpty }
                work = Task { _ = await model.bulkEditDescription(mode: .fillEmpty, text: "Filled", for: targets) }
            }
            if stops {
                try? await Task.sleep(for: .milliseconds(Int.random(in: 0...4, using: &random)))
                model.activity.stopRuns()
            }
            await work.value
        }
        let now = remote
        // A photo that is gone from Flickr can't be changed, and has to be reported as failed too,
        // unless the last known copy didn't need the change.
        let left = Set(targets.map(\.id).filter { id in now[id].map { !isDone($0) } ?? ![2, 3, 6].contains(kind) }).subtracting([2, 3, 6].contains(kind) ? doubtful : [])
        check(left.isSubset(of: model.selection), "not changed, but no longer selected: \(left.subtracting(model.selection))")
        check(left.isEmpty || model.banner?.kind != .success, "\(left) not changed, but reported as a success; Flickr has \(left.map { now[$0].map(Self.text) ?? "nothing" }), the grid had \(targets.filter { left.contains($0.id) }.map(Self.text))")
        check(model.banner != nil, "a bulk edit ended without a word")
        if model.banner?.kind != .success { doubtful.formUnion(changed.photos.intersection(model.selection)) }
    }

    /// A date shift and appended text apply exactly once, however often they are repeated for what was left over.
    private func relativeEdit() async {
        let targets = somePhotos().filter { remote[$0.id] != nil }
        guard !targets.isEmpty else { return }
        let ids = Set(targets.map(\.id))
        let before = remote
        let shiftsDates = chance(50)
        markerCounter += 1
        let marker = " +m\(markerCounter)."
        note("  relative edit \(shiftsDates ? "shift" : "append\(marker)") of \(targets.map(\.id))")
        model.selection = ids
        func apply() async -> Bool {
            let chosen = model.selectedPhotos
            if shiftsDates {
                return await model.bulkShiftCaptureDate(.init(hours: 1), for: chosen)
            }
            return await model.bulkEditDescription(mode: .append, text: marker, for: chosen)
        }
        _ = await tracking {
            var done = await apply()
            note("  first: \(done) \(model.banner?.message ?? "") left \(model.selection.sorted())")
            if !done, chance(50) {
                setFaults()
                done = await apply()
                note("  second: \(done) \(model.banner?.message ?? "") left \(model.selection.sorted())")
            }
            clearFaults()
            if !done {
                done = await apply()
                note("  last: \(done) \(model.banner?.message ?? "")")
            }
            check(done, "a relative edit without faults didn't finish")
        }
        let after = remote
        for id in ids {
            guard let old = before[id], let new = after[id] else { continue }
            if shiftsDates {
                let expected = Self.dateFormatter.date(from: old.dateTaken).map { Self.dateFormatter.string(from: $0 + 3_600) }
                check(new.dateTaken == expected, "photo \(id) went from \(old.dateTaken) to \(new.dateTaken) in a 1 h shift")
            } else {
                let count = new.description.components(separatedBy: marker.trimmingCharacters(in: .whitespaces)).count - 1
                check(count == 1, "photo \(id) has the appended text \(count) times: \(new.description)")
            }
        }
    }

    /// Several things at once. Which one reported what is not checked, only that Flickr, the index, and the
    /// grid agree afterward.
    private func overlap() async throws {
        if chance(50) { clearFaults() } else { server.state.withLock { $0.dropped = [] } }
        let failing = server.state.withLock { !$0.failing.isEmpty }
        hidesAlbumList = server.state.withLock { $0.failing.contains("flickr.photosets.getList") }
        server.state.withLock { $0.onRequest = { _ in usleep(UInt32.random(in: 0...1_500)) } }
        defer { server.state.withLock { $0.onRequest = nil } }
        var names: [String] = []
        let changed = try await tracking {
            var work: [Task<Void, Never>] = []
            for _ in 0..<Int.random(in: 2...4, using: &random) {
                let targets = somePhotos()
                let ids = targets.map(\.id)
                let kind = Int.random(in: 0..<11, using: &random)
                names.append("\(kind) \(ids)")
                let model = model
                switch kind {
                case 0: work.append(Task { await model.bulkSetVisibility(.publicAll, for: targets) })
                case 1: work.append(Task { await model.bulkSetVisibility(.privateOnly, for: targets) })
                case 2: work.append(Task { _ = await model.bulkEditTags(adding: ["both"], removing: ["blue"], for: targets) })
                case 3: work.append(Task { _ = await model.bulkEditTags(adding: ["blue"], removing: ["both"], for: targets) })
                case 4: work.append(Task { _ = await model.bulkEditDescription(mode: .append, text: " more", for: targets) })
                case 5: work.append(Task { await model.bulkShiftCaptureDate(.init(direction: .backward, hours: 1), for: targets) })
                case 6: work.append(Task { await model.delete(photos: Array(targets.prefix(1))) })
                case 7:
                    if let album = model.albums.randomElement(using: &random) {
                        work.append(Task { await model.addPhotoIDs(ids, toAlbum: album) })
                    }
                case 8:
                    model.startIndexSync(forceFull: chance(40))
                case 9:
                    let query = ["", "blue", "-both"].randomElement(using: &random)!
                    work.append(Task {
                        model.filter.text = query
                        await model.loadPhotos(reset: true)
                    })
                default:
                    guard !failing, let id = ids.first else { continue }
                    work.append(Task {
                        _ = await model.saveMetadataAndTags(photoID: id, title: "Both", description: "Both", tags: ["both"])
                    })
                }
                if chance(50) { try await Task.sleep(for: .milliseconds(Int.random(in: 0...15, using: &random))) }
            }
            for task in work { await task.value }
            while model.isSyncingIndex { try await Task.sleep(for: .milliseconds(2)) }
        }
        note("  overlapped \(names)")
        // Photos added to one album from two places at once can end up in another order on Flickr.
        reorderedAlbums.formUnion(changed.albums)
        doubtfulAlbums.formUnion(changed.albums)
    }

    private func saveOne() async {
        guard let photo = somePhotos().first else { return }
        markerCounter += 1
        let title = "T\(markerCounter)", tag = "t\(markerCounter)"
        note("  save \(photo.id) as \(title)")
        var saved = false
        let changed = await tracking {
            saved = await model.saveMetadataAndTags(
                photoID: photo.id, title: title, description: "Saved", tags: [tag], originalTags: photo.tags
            )
        }
        if saved {
            let now = remote[photo.id]
            check(now?.title == title && now?.description == "Saved" && now?.tags.contains(tag) == true,
                  "photo \(photo.id) was reported as saved but isn't")
        } else {
            check(model.banner?.kind == .failure, "saving failed without saying so")
            doubtful.formUnion(changed.photos)
        }
    }

    private func deleteSome() async {
        let targets = Array(somePhotos().prefix(3))
        guard !targets.isEmpty else { return }
        note("  delete \(targets.map(\.id))")
        model.selection = Set(targets.map(\.id))
        model.banner = nil
        let changed = await tracking { await model.delete(photos: targets) }
        let left = Set(targets.map(\.id)).intersection(remote.keys)
        check(left.isSubset(of: model.selection), "still on Flickr, but not selected: \(left.subtracting(model.selection))")
        check(left.isEmpty || model.banner?.kind == .failure, "\(left) not deleted, but not reported")
        let shown = Set(model.photos.map(\.id))
        // Lost replies leave a deleted photo in the grid until the next sync, reported as not deleted.
        doubtful.formUnion(changed.photos.intersection(shown))
        doubtfulAlbums.formUnion(changed.albums)
    }

    private func changeAlbum() async {
        guard let album = model.albums.randomElement(using: &random) else { return }
        let kind = Int.random(in: 0..<5, using: &random)
        note("  album \(kind) \(album.id)")
        model.banner = nil
        let changed = await tracking {
            switch kind {
            case 0:
                let ids = somePhotos().map(\.id)
                await model.addPhotoIDs(ids, toAlbum: album)
                let inside = Set(remoteAlbums.first { $0.id == album.id }?.photoIDs ?? [])
                check(ids.allSatisfy(inside.contains) || ids.isEmpty || model.banner?.kind == .failure,
                      "photos missing from \(album.id), but not reported")
            case 1:
                let ids = somePhotos().map(\.id)
                await model.createAlbum(title: "New \(fileCounter)", description: "", from: ids)
                fileCounter += 1
            case 2:
                await model.renameAlbum(album, title: "Renamed \(Int.random(in: 0...99, using: &random))", description: nil)
            case 3:
                model.select(source: .album(album.id))
                await model.loadPhotos(reset: true)
                guard let first = model.photos.first, let last = model.photos.last, first.id != last.id else { return }
                await model.reorderCurrentAlbum(moving: [last.id], before: first.id)
            default:
                model.select(source: .album(album.id))
                await model.loadPhotos(reset: true)
                model.selection = Set(somePhotos().prefix(2).map(\.id))
                await model.removeSelectedFromCurrentAlbum()
            }
        }
        if model.banner?.kind != .success || hidesAlbumList { doubtfulAlbums.formUnion(changed.albums) }
    }

    private func sync(full: Bool? = nil) async throws {
        let isFull = full ?? chance(30)
        let holds = full == nil && chance(30)
        note("  sync full \(isFull) replaced \(holds)")
        if holds {
            let key = Self.others[Int.random(in: 0..<4, using: &random)]
            server.state.withLock { $0.held = [key] }
            model.startIndexSync(forceFull: isFull)
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...20, using: &random)))
            server.state.withLock { $0.held = [] }
        }
        model.banner = nil
        model.startIndexSync(forceFull: isFull)
        try await finishSync(model)
        // Photos deleted elsewhere may wait for a sync that can list and look up everything.
        let faults = server.state.withLock { $0.failing.union($0.dropped) }
        let hidesDeletions = faults.contains { $0.hasPrefix("flickr.people.getPhotos") || $0.hasPrefix("flickr.photos.getInfo") }
        if model.banner?.kind != .failure {
            let live = remote
            doubtful = hidesDeletions ? doubtful.filter { live[$0] == nil } : []
            if isFull { reorderedAlbums = [] }
            doubtfulAlbums = reorderedAlbums
        }
    }

    private func changeElsewhere() async {
        note("  changed on flickr.com")
        let ids = remoteIDs
        let changed = await tracking {
            guard let id = ids.randomElement(using: &random) else { return }
            let kind = Int.random(in: 0..<4, using: &random)
            let number = Int.random(in: 0...999, using: &random)
            server.state.withLock { state in
                switch kind {
                case 0: state.photos[id]?.title = "Elsewhere \(number)"
                case 1: state.photos[id]?.tags = ["elsewhere\(number)"]
                case 2:
                    state.photos[id]?.file = Data("file \(id) v\(number)".utf8)
                    state.photos[id]?.secret = "s\(number)"
                    state.photos[id]?.title += "e"
                default:
                    state.photos[id] = nil
                    for index in state.albums.indices { state.albums[index].photoIDs.removeAll { $0 == id } }
                }
            }
        }
        doubtful.formUnion(changed.photos)
        doubtfulAlbums.formUnion(changed.albums)
    }

    private func changeView() async {
        switch Int.random(in: 0..<5, using: &random) {
        case 0: model.filter.text = ["blue", "P1", "is:untagged", "-new"].randomElement(using: &random)!
        case 1:
            if let album = model.albums.randomElement(using: &random) {
                model.filter.reset()
                model.select(source: .album(album.id))
            }
        case 2: model.select(source: .notInAlbum)
        default:
            model.filter.reset()
            model.select(source: .photostream)
        }
        // A second change right after the first; the last one wins.
        if chance(30) { model.applyFilter() }
        await model.loadPhotos(reset: true)
        note("  view \(model.source) '\(model.filter.text)' shows \(model.photos.map(\.id))")
    }

    private func uploadSome() async throws {
        let queue = UploadQueue(settleTime: 0, reconnectPatience: .zero)
        let staging = folder.appendingPathComponent("up\(fileCounter)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let count = Int.random(in: 1...3, using: &random)
        var urls: [URL] = [], contents: [URL: Data] = [:]
        for _ in 0..<count {
            let url = staging.appendingPathComponent("up\(fileCounter).jpg")
            contents[url.standardizedFileURL] = Data("upload \(fileCounter) of \(seed)".utf8)
            try contents[url.standardizedFileURL]!.write(to: url)
            urls.append(url)
            fileCounter += 1
        }
        queue.add(urls, model: model)
        try await eventually("files are scanned") { !queue.isScanning && !queue.isCheckingDuplicates }
        let albumID = chance(50) ? model.albums.randomElement(using: &random)?.id : nil
        let cancels = chance(20)
        note("  upload \(urls.map(\.lastPathComponent)) to \(albumID ?? "-") cancels \(cancels)")

        func upload() async {
            _ = await queue.upload(
                options: UploadOptions(), albumID: albumID, sendToAIQueue: false, autoApplyAI: false, startAI: false, model: model
            )
        }
        func copies(of item: UploadItem) -> [String] {
            let data = contents[item.url.standardizedFileURL]
            return remote.filter { $0.value.file == data }.map(\.key)
        }
        let changed = try await tracking {
            let work = Task { await upload() }
            if cancels {
                try await Task.sleep(for: .milliseconds(Int.random(in: 0...6, using: &random)))
                work.cancel()
            }
            await work.value
            for item in queue.items {
                let found = copies(of: item)
                check(found.count <= 1, "\(item.url.lastPathComponent) was uploaded \(found.count) times")
                switch item.state {
                case let .done(id): check(found == [id], "\(item.url.lastPathComponent) is done as \(id), but Flickr has \(found)")
                case .failed: check(found.isEmpty, "\(item.url.lastPathComponent) failed, but is on Flickr")
                case .waiting: check(found.isEmpty, "\(item.url.lastPathComponent) is waiting, but is on Flickr")
                case .uploading: check(false, "\(item.url.lastPathComponent) is stuck uploading")
                case .unconfirmed: break
                }
            }
            check(!queue.isUploading, "the upload queue is stuck")
            note("  states \(queue.items.map { "\($0.state)" }) missed \(queue.items.compactMap(\.missedAlbum))")
            // Whatever is left goes up exactly once on the next try.
            clearFaults()
            try await finishSync(model)
            if queue.items.contains(where: { if case .done = $0.state { false } else { true } }) { await upload() }
            await queue.retryMissedAlbums(model: model)
            for item in queue.items {
                let found = copies(of: item)
                guard case let .done(id) = item.state else {
                    check(false, "\(item.url.lastPathComponent) still \(item.state) without faults")
                    continue
                }
                check(found == [id], "\(item.url.lastPathComponent) is on Flickr \(found.count) times after a retry")
                if let albumID, let album = remoteAlbums.first(where: { $0.id == albumID }) {
                    check(album.photoIDs.contains(id), "\(id) is not in \(albumID), missed \(String(describing: item.missedAlbum))")
                }
            }
        }
        // The sync that follows an upload fetches the new photos.
        doubtful.formUnion(changed.photos)
        doubtfulAlbums.formUnion(changed.albums)
        queue.close()
        try await finishSync(model)
    }

    private func backUp() async throws {
        let cancels = chance(25)
        note("  backup cancels \(cancels)")
        func start(retry: Bool = false) async {
            await backup.start(
                scope: .fullLibrary, into: backupFolder, size: .original, skipExisting: true, writeSidecars: false,
                organizeByAlbum: true, retryFailuresOnly: retry, acceptStaleLibrary: true, model: model
            )
        }
        model.banner = nil
        let work = Task { await start() }
        if cancels {
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...20, using: &random)))
            work.cancel()
        }
        await work.value
        check(!backup.isBusy, "the backup is stuck")
        if !cancels, model.banner?.kind == .success {
            // Photos the index doesn't know about yet are covered by the stale-library question.
            let known = Set((try await model.libraryIndex.search(scope: .all, filter: PhotoFilter(), limit: .max)).photos.map(\.id))
            let saved = Set(savedFiles(in: backupFolder).map(\.id))
            check(known.subtracting(doubtful).isSubset(of: saved), "backed up, but missing: \(known.subtracting(doubtful).subtracting(saved))")
        }
        if !backup.failedPlanItems.isEmpty, chance(50) {
            clearFaults()
            await start(retry: true)
            note("  retried: \(model.banner?.message ?? "")")
        }
        checkBytes(in: backupFolder)
        try await finishSync(model)
    }

    // MARK: Checks

    /// Every photo file in a backup, with the ID from its name.
    private func savedFiles(in folder: URL) -> [(path: String, id: String, data: Data)] {
        (FileManager.default.subpaths(atPath: folder.path) ?? []).compactMap { path in
            guard path.hasSuffix(".jpg"), let id = path.dropLast(4).split(separator: "_").last else { return nil }
            return (path, String(id), FileManager.default.contents(atPath: folder.appendingPathComponent(path).path) ?? Data())
        }
    }

    /// A backed-up file is never empty, cut short, or another photo's.
    private func checkBytes(in folder: URL) {
        for file in savedFiles(in: folder) {
            let text = String(decoding: file.data, as: UTF8.self)
            let isOwn = text.hasPrefix("file \(file.id) v") || text.hasPrefix("upload ")
            check(isOwn, "\(file.path) contains \"\(text)\"")
        }
    }

    private func checkIdle() async throws {
        clearFaults()
        if model.isSyncingIndex { try await finishSync(model) }
        try await eventually("loading ends") { !model.isLoadingPhotos && !model.isLoadingMore }
        check(model.activity.activeRunCount == 0 && model.activity.busyMessage == nil && model.activity.progress == nil,
              "still busy: \(model.activity.busyMessage ?? "-")")
        check(!model.activity.canStop && !model.activity.isStopping, "the Stop button is still there")
        check(model.photosBeingEdited.isEmpty, "photos are still locked: \(model.photosBeingEdited)")
        check(!backup.isBusy, "the backup is still busy")
        let shown = Set(model.photos.map(\.id))
        check(shown.count == model.photos.count, "a photo is listed twice")
        check(model.selection.isSubset(of: shown), "selected, but not shown: \(model.selection.subtracting(shown))")
    }

    /// Outside of what a lost reply or another device left behind, this Mac agrees with Flickr at all times.
    private func checkIndex() async {
        guard let rows = try? await model.libraryIndex.search(scope: .all, filter: PhotoFilter(), limit: .max).photos else {
            return check(false, "the index can't be read")
        }
        let live = remote
        let indexed = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        for id in Set(live.keys).union(indexed.keys).subtracting(doubtful).sorted() {
            let expected = live[id].map(Self.text), actual = indexed[id].map(Self.text)
            check(expected == actual, "photo \(id) is \(actual ?? "missing") in the index, \(expected ?? "missing") on Flickr")
        }
        for photo in model.photos where !doubtful.contains(photo.id) {
            let expected = live[photo.id].map(Self.text)
            check(expected == Self.text(photo), "photo \(photo.id) is \(Self.text(photo)) in the grid, \(expected ?? "missing") on Flickr")
        }
        guard let memberships = try? await model.libraryIndex.allAlbumMemberships() else { return }
        for album in remoteAlbums where !doubtfulAlbums.contains(album.id) {
            let ids = album.photoIDs.filter { live[$0] != nil && !doubtful.contains($0) }
            let actual = (memberships[album.id] ?? []).filter { !doubtful.contains($0) }
            check(actual == ids, "album \(album.id) holds \(actual) in the index, \(ids) on Flickr")
            check(model.albums.first { $0.id == album.id }?.title == album.title, "album \(album.id) has an old title")
        }
    }

    /// Without faults, one sync and one backup bring everything into line.
    func settle() async throws {
        note("settling")
        clearFaults()
        // An ordinary refresh is enough for that; a full one must not change anything more.
        for isFull in [false, true] {
            try await sync(full: isFull)
            check(model.banner?.kind != .failure, "a sync without faults failed: \(model.banner?.message ?? "")")
            model.filter.reset()
            model.select(source: .photostream)
            await model.loadPhotos(reset: true)
            try await checkIdle()
            await checkIndex()
        }
        check(model.photos.count == remote.count && model.totalPhotos == remote.count, "the grid shows \(model.photos.count) of \(remote.count)")
        check(Set(model.albums.map(\.id)) == Set(remoteAlbums.map(\.id)), "albums differ")

        guard !remote.isEmpty else { return }
        // Into the folder that saw every fault, and into a new one.
        for (folder, isNew) in [(backupFolder, false), (folder.appendingPathComponent("fresh", isDirectory: true), true)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            await backup.start(
                scope: .fullLibrary, into: folder, size: .original, skipExisting: true, writeSidecars: false,
                organizeByAlbum: true, acceptStaleLibrary: false, model: model
            )
            note("  final backup: \(model.banner?.message ?? "")")
            check(model.banner?.kind == .success, "the last backup failed: \(model.banner?.message ?? "")")
            let files = savedFiles(in: folder)
            var expected = 0
            for (id, photo) in remote {
                let albums = remoteAlbums.filter { $0.photoIDs.contains(id) }.count
                expected += max(1, albums)
                let copies = files.filter { $0.id == id && $0.data == photo.file }.count
                check(isNew ? copies == max(1, albums) : copies >= max(1, albums),
                      "photo \(id) is in \(albums) albums, but has \(copies) good copies: \(files.filter { $0.id == id }.map { ($0.path, String(decoding: $0.data, as: UTF8.self)) })")
            }
            if isNew { check(files.count == expected, "a new backup has \(files.count) files instead of \(expected)") }
            let stray = (FileManager.default.subpaths(atPath: folder.path) ?? []).filter {
                let name = ($0 as NSString).lastPathComponent
                return name.hasPrefix(".") && name != ".flickrino-backup.json" || name.hasSuffix(".part") || name.hasSuffix(".tmp")
            }
            check(stray.isEmpty, "left behind: \(stray)")
        }
    }
}
