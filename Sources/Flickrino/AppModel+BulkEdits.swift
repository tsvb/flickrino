import FlickrKit
import Foundation
import Synchronization

/// Lets the user stop a long edit between photos. Requests already sent are left to finish, so what
/// the app reports always matches what happened on Flickr.
final class StopSignal: Sendable {
    private let requested = Atomic<Bool>(false)

    var isStopped: Bool { requested.load(ordering: .relaxed) }
    func stop() { requested.store(true, ordering: .relaxed) }
}

/// Remembers relative edits (a date shift, appended text) whose reply got lost, so that repeating one
/// that did reach Flickr doesn't apply it twice.
final class UnconfirmedEdits: Sendable {
    private let targets = Mutex<[String: String]>([:])

    /// Sends an edit that should turn a photo's value into `target`. When the connection fails, asks
    /// Flickr whether the edit arrived before calling it a failure.
    func send(
        _ key: String,
        target: String,
        request: @Sendable () async throws -> Void,
        readBack: @Sendable () async throws -> String?
    ) async throws {
        targets.withLock { $0[key] = target }
        do {
            try await request()
        } catch let FlickrError.api(code, message) {
            // Flickr answered, so nothing is in doubt.
            forget(key)
            throw FlickrError.api(code: code, message: message)
        } catch {
            guard (try? await readBack()) == target else { throw error }
        }
        forget(key)
    }

    /// Whether the last attempt at this edit turns out to have reached Flickr.
    func arrived(_ key: String, live: String?) -> Bool {
        targets.withLock { targets in
            guard let live, targets[key] == live else { return false }
            targets[key] = nil
            return true
        }
    }

    private func forget(_ key: String) { targets.withLock { $0[key] = nil } }
}

/// What a bulk edit did, photo by photo.
struct BulkEditTally {
    var changed: [String] = []
    var unchanged = 0
    var failed: [String] = []
    /// Never attempted, because the edit was stopped first.
    var untried: [String] = []
    /// Why the first photo failed.
    var reason: String?
    /// A problem that would have hit every remaining photo too.
    var stoppedByError = false

    /// Changed, or already as asked.
    var doneCount: Int { changed.count + unchanged }
    var isComplete: Bool { failed.isEmpty && untried.isEmpty }
}

/// Results of a bulk edit that the grid doesn't show yet, because it is updated a few times a second.
@MainActor
protocol HeldUpdates: AnyObject {
    func holds(_ photoID: String) -> Bool
    func flush()
}

@MainActor
private final class HeldValues<Value>: HeldUpdates {
    var values: [String: Value] = [:]
    private let apply: @MainActor ([String: Value]) -> Void

    init(apply: @escaping @MainActor ([String: Value]) -> Void) {
        self.apply = apply
    }

    func holds(_ photoID: String) -> Bool { values[photoID] != nil }

    func flush() {
        guard !values.isEmpty else { return }
        // Emptied first, because applying a change flushes whatever is held.
        let ready = values
        values = [:]
        apply(ready)
    }
}

extension AppModel {
    /// Shows held results before something newer changes the same photos, so they can't undo it on screen.
    func flushHeldUpdates() {
        for held in heldUpdates.values { held.flush() }
    }

    private enum EditOutcome<Value: Sendable>: Sendable {
        case changed(Value)
        case unchanged
        case failed(reason: String, stopsRun: Bool)
        case untried
    }

    static func counted(_ count: Int, _ noun: String = "photo") -> String {
        "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
    }

    /// Whether every other photo would fail the same way: signed out, wrong permission, or offline.
    nonisolated static func affectsEveryPhoto(_ error: Error) -> Bool {
        switch error {
        case let FlickrError.api(code, _):
            return (96...100).contains(code)
        case FlickrError.notConfigured, FlickrError.notAuthenticated, FlickrError.permissionRequired:
            return true
        case let FlickrError.http(status, _):
            return status == 401 || status == 403 || status == 429
        case let error as URLError:
            return [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed].contains(error.code)
        default:
            return false
        }
    }

    /// How long a paced job takes, in hours and minutes.
    static func pacedTime(_ duration: Duration) -> String {
        duration.formatted(.units(
            allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 2,
            zeroValueUnits: .hide, fractionalPart: .hide(rounded: .up)
        ))
    }

    /// Explains a noticeable wait under a job's label.
    static func label(_ label: String, forCalls count: Int, client: FlickrClient?) async -> String {
        guard let duration = await client?.pacedDuration(forCalls: count), duration > .seconds(10) else { return label }
        return "\(label)\nTakes about \(pacedTime(duration)), because of Flickr\u{2019}s hourly limit."
    }

    // MARK: - Bulk Edits

    /// Applies one edit to many photos: a few at a time, serialized per photo, stoppable, and
    /// reported honestly. `edit` returns `nil` when a photo needed no change.
    ///
    /// Photos that weren't changed stay selected afterward. Repeating a relative edit (a date shift,
    /// appended text) then covers only those, instead of applying twice to the rest. For the same
    /// reason, an `exclusive` edit is refused while another one is changing any of its photos.
    ///
    /// `callsEach` is how many calls `edit` usually makes for a photo, to say how long the job takes.
    @discardableResult
    func runBulkEdit<Item: Sendable, Value: Sendable>(
        _ items: [Item],
        id: @escaping @Sendable (Item) -> String,
        label: String,
        maxConcurrent: Int = 3,
        exclusive: Bool = true,
        callsEach: Int = 1,
        remainder: String = "changed",
        edit: @escaping @Sendable (Item, FlickrClient) async throws -> Value?,
        apply: @escaping @MainActor ([String: Value]) -> Void = { _ in },
        onFinish: @escaping @MainActor (BulkEditTally) async -> Void = { _ in },
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async -> BulkEditTally? {
        guard let client, !items.isEmpty else { return nil }
        let ids = Set(items.map(id))
        if exclusive {
            guard photosBeingEdited.isDisjoint(with: ids) else {
                report("Some of these photos are still being changed. Try again when that finishes.", kind: .info)
                return nil
            }
            photosBeingEdited.formUnion(ids)
        }
        defer { if exclusive { photosBeingEdited.subtract(ids) } }

        let coordinator = mutationCoordinator
        let stop = StopSignal()
        // Something done to a single photo doesn't wait behind a large job.
        let waits = items.count > 1
        var finished: BulkEditTally?

        // A single edit doesn't wait, so there is nothing to explain.
        let explained = waits ? await Self.label(label, forCalls: items.count * callsEach, client: client) : label
        await run(explained, stop: stop) {
            var tally = BulkEditTally()
            let held = HeldValues(apply: apply)
            self.heldUpdates[ObjectIdentifier(held)] = held
            defer { self.heldUpdates[ObjectIdentifier(held)] = nil }
            var lastFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(items, maxConcurrent: maxConcurrent) { item -> (String, EditOutcome<Value>) in
                let photoID = id(item)
                guard !stop.isStopped else { return (photoID, .untried) }
                do {
                    let value = try await client.inTurn(waits: waits, isStopped: { stop.isStopped }) { client in
                        try await coordinator.serialized(for: photoID) {
                            try await edit(item, client)
                        }
                    }
                    return (photoID, value.map(EditOutcome.changed) ?? .unchanged)
                } catch is CancellationError {
                    return (photoID, .untried)
                } catch {
                    let stopsRun = Self.affectsEveryPhoto(error)
                    if stopsRun { stop.stop() }
                    return (photoID, .failed(reason: Self.message(for: error), stopsRun: stopsRun))
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                switch outcome.1 {
                case let .changed(value):
                    tally.changed.append(outcome.0)
                    for other in self.heldUpdates.values where other !== held && other.holds(outcome.0) { other.flush() }
                    held.values[outcome.0] = value
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastFlush >= Self.uiBatchFlushInterval {
                        held.flush()
                        lastFlush = now
                    }
                case .unchanged:
                    tally.unchanged += 1
                case let .failed(reason, stopsRun):
                    tally.failed.append(outcome.0)
                    if tally.reason == nil || (stopsRun && !tally.stoppedByError) { tally.reason = reason }
                    tally.stoppedByError = tally.stoppedByError || stopsRun
                case .untried:
                    tally.untried.append(outcome.0)
                }
            }

            // Only signing out cancels the task itself, and then there is nothing left to update.
            guard !Task.isCancelled else { return }
            held.flush()
            await onFinish(tally)
            guard !Task.isCancelled else { return }

            let left = Set(tally.failed + tally.untried)
            let keepsSelection = tally.doneCount > 0 && !left.isEmpty && self.selection.isSuperset(of: ids)
            if keepsSelection {
                self.leftoverSelection = left
                self.selection = left
            } else if tally.isComplete {
                self.leftoverSelection = []
            }
            self.report(
                Self.report(for: tally, summary: summary(tally), remainder: remainder, leftSelected: keepsSelection),
                kind: tally.failed.isEmpty ? (tally.untried.isEmpty ? .success : .info) : .failure
            )
            finished = tally
        }
        return finished
    }

    static func report(
        for tally: BulkEditTally,
        summary: String,
        remainder: String = "changed",
        leftSelected: Bool = false
    ) -> String {
        guard !tally.isComplete else { return "\(summary)." }
        let left = tally.failed.count + tally.untried.count
        let leftOver = "\(counted(left)) \(left == 1 ? "wasn" : "weren")\u{2019}t \(remainder)"
        let suffix = leftSelected ? " and \(left == 1 ? "is" : "are") still selected" : ""
        let reason = tally.reason ?? ""

        if tally.doneCount == 0 {
            return tally.failed.isEmpty ? "Stopped. Nothing was \(remainder)." : "Nothing was \(remainder). \(reason)"
        }
        if tally.stoppedByError {
            return "\(summary), then stopped. \(leftOver)\(suffix). \(reason)"
        }
        if tally.failed.isEmpty {
            return "Stopped. \(summary). \(leftOver)\(suffix)."
        }
        return "\(summary). \(leftOver)\(suffix). \(reason)"
    }

    private static func unchangedNote(_ tally: BulkEditTally, _ what: String = "unchanged") -> String {
        tally.unchanged > 0 ? " (\(tally.unchanged.formatted()) \(what))" : ""
    }

    // MARK: Visibility, License & Safety

    // These always send the request. The local copy can be older than what's on flickr.com, and
    // skipping "already private" photos would leave one that was made public there exposed.

    func setVisibility(photoID: String, visibility: PhotoVisibility) async {
        await setVisibility(visibility, for: [photoID]) { _ in "Visibility set to \(visibility.label)" }
    }

    func bulkSetVisibility(_ visibility: PhotoVisibility, for targets: [Photo]) async {
        await setVisibility(visibility, for: targets.map(\.id)) {
            "Set \(Self.counted($0.doneCount)) to \(visibility.label)"
        }
    }

    private func setVisibility(
        _ visibility: PhotoVisibility,
        for photoIDs: [String],
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async {
        guard canWrite else { return }
        let index = libraryIndex
        await runBulkEdit(
            photoIDs,
            id: { $0 },
            label: "Setting visibility on \(Self.counted(photoIDs.count))…",
            edit: { photoID, client -> Bool? in
                try await client.setPerms(
                    photoID: photoID,
                    isPublic: visibility.isPublic,
                    isFriend: visibility.isFriend,
                    isFamily: visibility.isFamily
                )
                try? await index.updatePhotoVisibility(
                    photoID: photoID,
                    isPublic: visibility.isPublic,
                    isFriend: visibility.isFriend,
                    isFamily: visibility.isFamily
                )
                return true
            },
            apply: { updates in
                self.applyInMemoryBatch(updates) { photo, _ in
                    photo.isPublic = visibility.isPublic
                    photo.isFriend = visibility.isFriend
                    photo.isFamily = visibility.isFamily
                }
            },
            summary: summary
        )
    }

    func bulkSetLicense(_ license: FlickrLicense, for targets: [Photo]) async {
        guard canWrite else { return }
        let index = libraryIndex
        await runBulkEdit(
            targets,
            id: { $0.id },
            label: "Setting license on \(Self.counted(targets.count))…",
            edit: { photo, client -> String? in
                try await client.setLicense(photoID: photo.id, license: license)
                try? await index.updatePhotoLicense(photoID: photo.id, license: license.rawValue)
                return license.rawValue
            },
            apply: { self.applyInMemoryBatch($0) { $0.license = $1 } },
            summary: { "Set license to \(license.shortLabel) on \(Self.counted($0.doneCount))" }
        )
    }

    func bulkSetContentType(_ contentType: FlickrContentType, for targets: [Photo]) async {
        guard canWrite else { return }
        await runBulkEdit(
            targets,
            id: { $0.id },
            label: "Setting content type on \(Self.counted(targets.count))…",
            edit: { photo, client -> Bool? in
                try await client.setContentType(photoID: photo.id, contentType: contentType)
                return true
            },
            summary: { "Set content type to \(contentType.label) on \(Self.counted($0.doneCount))" }
        )
    }

    func bulkSetSafetyLevel(_ safetyLevel: FlickrSafetyLevel, hidden: Bool?, for targets: [Photo]) async {
        guard canWrite else { return }
        await runBulkEdit(
            targets,
            id: { $0.id },
            label: "Setting safety level on \(Self.counted(targets.count))…",
            edit: { photo, client -> Bool? in
                try await client.setSafetyLevel(photoID: photo.id, safetyLevel: safetyLevel, hidden: hidden)
                return true
            },
            summary: {
                let search = hidden.map { $0 ? ", hidden from search," : ", shown in search," } ?? ""
                return "Set safety level to \(safetyLevel.label)\(search) on \(Self.counted($0.doneCount))"
            }
        )
    }

    // MARK: Tags

    /// Runs a tag change as a delta on Flickr, and mirrors it in the index and in memory.
    /// `newTags` returns `nil` when a photo needs no change.
    @discardableResult
    private func runTagEdit(
        on targets: [Photo],
        label: String,
        callsEach: Int = 1,
        newTags: @escaping @Sendable (Photo) -> [String]?,
        send: @escaping @Sendable (Photo, FlickrClient) async throws -> Void,
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async -> Bool {
        guard canWrite else { return false }
        let index = libraryIndex
        let tally = await runBulkEdit(
            targets,
            id: { $0.id },
            label: label,
            callsEach: callsEach,
            edit: { photo, client -> [String]? in
                let current = await self.resolveAuthoritativePhotoOffMain(for: photo.id, client: client, fallback: photo)
                guard let next = newTags(current) else { return nil }
                try await send(photo, client)
                try? await index.updatePhotoTags(photoID: photo.id, tags: next)
                return next
            },
            apply: { self.applyInMemoryBatch($0) { $0.tags = $1 } },
            onFinish: { tally in
                if !tally.changed.isEmpty { await self.refreshLocalTagCounts() }
            },
            summary: summary
        )
        return tally?.isComplete == true
    }

    /// - Returns: whether every photo is done, so the caller can clear what was typed.
    @discardableResult
    func bulkEditTags(adding: [String], removing: [String], for targets: [Photo]) async -> Bool {
        await runTagEdit(
            on: targets,
            label: "Updating tags on \(Self.counted(targets.count))…",
            callsEach: removing.isEmpty ? 1 : 2,
            newTags: { BulkMetadata.updatedTags(existing: $0.tags, adding: adding, removing: removing) },
            send: { photo, client in
                try await client.updateTags(photoID: photo.id, adding: adding, removing: removing)
            },
            summary: { tally in
                tally.changed.isEmpty
                    ? "No tag changes needed for the selected photos"
                    : "Updated tags on \(Self.counted(tally.changed.count))\(Self.unchangedNote(tally))"
            }
        )
    }

    func mergeVisionTags(from results: [VisionResult]) async {
        let suggestions = Dictionary(
            results.compactMap { result -> (String, [String])? in
                guard let suggested = result.analysis?.suggestedTags, !suggested.isEmpty else { return nil }
                return (result.photo.id, suggested)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let targets = results.map(\.photo).filter { suggestions[$0.id] != nil }
        await runTagEdit(
            on: targets,
            label: "Merging tags for \(Self.counted(targets.count))…",
            newTags: {
                BulkMetadata.updatedTags(existing: $0.tags, adding: suggestions[$0.id] ?? [], removing: [])
            },
            send: { photo, client in
                try await client.addTags(photoID: photo.id, tags: suggestions[photo.id] ?? [])
            },
            summary: { tally in
                tally.changed.isEmpty
                    ? "All suggested tags are already present"
                    : "Merged tags for \(Self.counted(tally.changed.count))\(Self.unchangedNote(tally))"
            }
        )
    }

    /// Photos to change library-wide, or `nil` after reporting why the index can't name all of them.
    private func everyPhoto(withAnyTag tags: [String]) async -> [Photo]? {
        // What is shown may be older than the index: another task could have found it damaged.
        await refreshIndexStats()
        guard isLocalIndexComplete else {
            report("Tags can be changed library-wide once indexing finishes.", kind: .info)
            return nil
        }
        do {
            return try await libraryIndex.photos(withAnyTag: tags)
        } catch {
            report(error)
            return nil
        }
    }

    /// Renames a single tag or merges multiple variant tags into one canonical tag across
    /// every affected photo in Flickr and the local SQLite index.
    func globalMergeTags(sources: [String], into canonical: String) async {
        guard canWrite else { return }
        let target = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !sources.isEmpty, let photos = await everyPhoto(withAnyTag: sources) else { return }
        let affected = await Task.detached(priority: .userInitiated) {
            TagTaxonomy.planMerge(sourceTags: sources, into: target, photos: photos).map(\.photo)
        }.value
        guard !affected.isEmpty else {
            report("No photos needed tag updates.")
            return
        }

        let isRename = sources.count == 1
        let what = isRename ? "\u{201C}\(sources[0])\u{201D}" : "\(sources.count) tags"
        await runTagEdit(
            on: affected,
            label: "\(isRename ? "Renaming" : "Merging") \(what) \(isRename ? "to" : "into") \u{201C}\(target)\u{201D} on \(Self.counted(affected.count))…",
            callsEach: 2,
            newTags: {
                TagTaxonomy.planMerge(sourceTags: sources, into: target, photos: [$0]).first?.newTags
            },
            send: { photo, client in
                try await client.updateTags(photoID: photo.id, adding: [target], removing: sources)
            },
            summary: {
                "\(isRename ? "Renamed" : "Merged") \(what) \(isRename ? "to" : "into") \u{201C}\(target)\u{201D} on \(Self.counted($0.changed.count))"
            }
        )
    }

    /// Deletes one or more tags globally across every photo carrying them.
    func globalDeleteTags(_ tags: [String]) async {
        guard canWrite, !tags.isEmpty, let photos = await everyPhoto(withAnyTag: tags) else { return }
        let affected = await Task.detached(priority: .userInitiated) {
            TagTaxonomy.planDelete(tags: tags, photos: photos).map(\.photo)
        }.value
        guard !affected.isEmpty else {
            report("No photos carry the selected tag\(tags.count == 1 ? "" : "s").")
            return
        }

        let what = tags.count == 1 ? "\u{201C}\(tags[0])\u{201D}" : "\(tags.count) tags"
        await runTagEdit(
            on: affected,
            label: "Deleting \(what) from \(Self.counted(affected.count))…",
            callsEach: 2,
            newTags: { TagTaxonomy.planDelete(tags: tags, photos: [$0]).first?.newTags },
            send: { photo, client in
                try await client.updateTags(photoID: photo.id, adding: [], removing: tags)
            },
            summary: { "Deleted \(what) from \(Self.counted($0.changed.count))" }
        )
    }

    // MARK: Titles & Descriptions

    /// Replaces title and description together, as `flickr.photos.setMeta` requires. `newMeta` gets
    /// the values that are on Flickr right now, and returns `nil` when a photo needs no change.
    /// `appending` names the text of an edit that must not be applied twice.
    @discardableResult
    private func runMetaEdit(
        on targets: [Photo],
        label: String,
        appending: String? = nil,
        newMeta: @escaping @Sendable (Photo) -> (title: String, description: String)?,
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async -> Bool {
        guard canWrite else { return false }
        let index = libraryIndex
        let unconfirmed = unconfirmedEdits
        let tally = await runBulkEdit(
            targets,
            id: { $0.id },
            label: label,
            callsEach: 2,
            edit: { photo, client -> (title: String, description: String)? in
                let live = try await self.resolvePhotoForMetaWrite(for: photo.id, client: client, fallback: photo)
                let key = appending.map { "append|\(photo.id)|\($0)" }
                if let key, unconfirmed.arrived(key, live: live.description) {
                    try? await index.updatePhotoMeta(photoID: photo.id, title: live.title, description: live.description)
                    return (live.title, live.description)
                }
                guard let next = newMeta(live) else { return nil }
                if next.title == live.title, next.description == live.description {
                    // Already there, though the local copy may not know it.
                    try? await index.updatePhotoMeta(photoID: photo.id, title: next.title, description: next.description)
                    return next
                }
                if let key {
                    try await unconfirmed.send(key, target: next.description) {
                        try await client.setMeta(photoID: photo.id, title: next.title, description: next.description)
                    } readBack: {
                        try await client.photo(for: photo.id).description
                    }
                } else {
                    try await client.setMeta(photoID: photo.id, title: next.title, description: next.description)
                }
                try? await index.updatePhotoMeta(photoID: photo.id, title: next.title, description: next.description)
                return next
            },
            apply: { updates in
                self.applyInMemoryBatch(updates) { photo, meta in
                    photo.title = meta.title
                    photo.description = meta.description
                }
            },
            summary: summary
        )
        return tally?.isComplete == true
    }

    /// - Returns: whether every photo is done, so the caller can clear what was typed.
    @discardableResult
    func bulkEditDescription(
        mode: BulkMetadata.DescriptionMode,
        text: String,
        for targets: [Photo]
    ) async -> Bool {
        let needed = targets.filter {
            BulkMetadata.updatedDescription(existing: $0.description, mode: mode, text: text) != nil
        }
        guard !needed.isEmpty else {
            report("No description changes needed for the selected photos.")
            return false
        }
        let skipped = targets.count - needed.count
        return await runMetaEdit(
            on: needed,
            label: "Updating descriptions on \(Self.counted(needed.count))…",
            appending: mode == .append ? text : nil,
            newMeta: { live in
                BulkMetadata.updatedDescription(existing: live.description, mode: mode, text: text)
                    .map { (live.title, $0) }
            },
            summary: {
                let unchanged = skipped + $0.unchanged
                let note = unchanged > 0 ? " (\(unchanged.formatted()) unchanged)" : ""
                return "Updated descriptions on \(Self.counted($0.changed.count))\(note)"
            }
        )
    }

    /// Saves an AI description for a photo that seems to have none. One written on flickr.com since the
    /// last sync is kept, and shown.
    func fillDescription(_ summary: String, for photo: Photo) async {
        await runMetaEdit(
            on: [photo],
            label: "Saving the description…",
            newMeta: { live in
                let isBlank = live.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return (live.title, isBlank ? summary : live.description)
            },
            summary: { tally in
                tally.changed.allSatisfy { self.inMemoryPhoto(for: $0)?.description ?? summary == summary }
                    ? "Description saved"
                    : "Kept the description that was added on Flickr since the last sync"
            }
        )
    }

    // MARK: Capture Dates

    /// Sets one photo's capture date to exactly what the user picked.
    func setCaptureDate(_ date: Date, for photo: Photo) async {
        guard canWrite else { return }
        let index = libraryIndex
        await runBulkEdit(
            [photo],
            id: { $0.id },
            label: "Setting the capture date…",
            edit: { photo, client -> Date? in
                try await client.setDates(photoID: photo.id, dateTaken: date, dateTakenGranularity: 0)
                try? await index.updatePhotoDates(photoID: photo.id, dateTaken: date, dateTakenGranularity: 0)
                return date
            },
            apply: {
                self.applyInMemoryBatch($0) {
                    $0.dateTaken = $1
                    $0.dateTakenGranularity = 0
                    $0.isDateTakenUnknown = false
                }
            },
            summary: { _ in "Capture date saved" }
        )
    }

    /// Shifts the capture date that is on Flickr now, not the local copy, which may be out of date.
    /// - Returns: whether every photo is done, so the caller can clear the offset.
    @discardableResult
    func bulkShiftCaptureDate(_ shift: BulkMetadata.DateShift, for targets: [Photo]) async -> Bool {
        guard canWrite else { return false }
        guard !shift.isZero else {
            report("Enter a non-zero offset to shift capture dates.")
            return false
        }
        let index = libraryIndex
        let unconfirmed = unconfirmedEdits
        let tally = await runBulkEdit(
            targets,
            id: { $0.id },
            label: "Shifting capture dates (\(shift.summary)) on \(Self.counted(targets.count))…",
            callsEach: 2,
            edit: { photo, client -> Date? in
                @Sendable func text(_ date: Date?) -> String? { date.map { String(Int($0.timeIntervalSince1970.rounded())) } }
                let live = try await client.photo(for: photo.id)
                let key = "shift|\(photo.id)|\(shift.summary)"
                if let date = live.dateTaken, unconfirmed.arrived(key, live: text(date)) {
                    try? await index.updatePhotoDates(
                        photoID: photo.id, dateTaken: date, dateTakenGranularity: live.dateTakenGranularity
                    )
                    return date
                }
                guard let newDate = BulkMetadata.dateShiftPlan(for: [live], shift: shift).first?.newDate,
                      let target = text(newDate) else {
                    return nil
                }
                // An approximate date ("May 1998") stays approximate.
                let granularity = live.dateTakenGranularity
                try await unconfirmed.send(key, target: target) {
                    try await client.setDates(photoID: photo.id, dateTaken: newDate, dateTakenGranularity: granularity)
                } readBack: {
                    text(try await client.photo(for: photo.id).dateTaken)
                }
                try? await index.updatePhotoDates(photoID: photo.id, dateTaken: newDate, dateTakenGranularity: granularity)
                return newDate
            },
            apply: {
                self.applyInMemoryBatch($0) {
                    $0.dateTaken = $1
                    $0.isDateTakenUnknown = false
                }
            },
            summary: { tally in
                tally.changed.isEmpty
                    ? "None of the selected photos have a capture date to shift"
                    : "Shifted \(Self.counted(tally.changed.count)) by \(shift.summary)\(Self.unchangedNote(tally, "without a capture date"))"
            }
        )
        return tally?.isComplete == true
    }

    // MARK: Locations

    /// Assigns a single GPS coordinate (and optional resolved `PlaceInfo`) to one or more photos
    /// via `flickr.photos.geo.setLocation`, updating memory and SQLite immediately.
    func bulkSetLocation(
        latitude: Double,
        longitude: Double,
        place: PlaceInfo? = nil,
        for targets: [Photo]
    ) async {
        guard NumericGuards.isValidCoordinate(latitude: latitude, longitude: longitude) else {
            report("Invalid GPS coordinates.", kind: .failure)
            return
        }
        let suffix = place.map(\.displayLabel).flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
        await runLocationEdit(
            targets.map { ($0, (latitude, longitude)) },
            label: "Setting location on \(Self.counted(targets.count))…",
            onFinish: { tally in
                guard !tally.changed.isEmpty else { return }
                let resolved: PlaceInfo?
                if let place, !place.isEmpty {
                    resolved = place
                    await self.placeGeocoder.seedCache(latitude: latitude, longitude: longitude, info: place)
                } else {
                    resolved = await self.placeGeocoder.reverseGeocode(latitude: latitude, longitude: longitude)
                }
                guard let resolved, !resolved.isEmpty else { return }
                let updates = Dictionary(uniqueKeysWithValues: tally.changed.map { ($0, resolved) })
                let target = GeoCoordinate(latitude: latitude, longitude: longitude)
                try? await self.libraryIndex.updatePlaces(updates, lookedUpAt: updates.mapValues { _ in target })
                if let selected = self.singleSelectedPhoto?.id, updates[selected] != nil {
                    self.selectedPhotoPlace = resolved
                }
            },
            summary: { "Set location on \(Self.counted($0.changed.count))\(suffix)" }
        )
    }

    /// Removes GPS coordinates from `targets` via `flickr.photos.geo.removeLocation`.
    func bulkRemoveLocation(for targets: [Photo]) async {
        await runLocationEdit(
            targets.map { ($0, nil) },
            label: "Removing location from \(Self.counted(targets.count))…",
            onFinish: { tally in
                if let selected = self.singleSelectedPhoto?.id, tally.changed.contains(selected) {
                    self.selectedPhotoPlace = nil
                }
            },
            summary: { tally in
                tally.changed.isEmpty
                    ? "None of these photos have a location"
                    : "Removed location from \(Self.counted(tally.changed.count))\(Self.unchangedNote(tally, "had none"))"
            }
        )
    }

    /// Applies per-photo GPX-interpolated coordinates via `flickr.photos.geo.setLocation`.
    func applyGPXMatches(_ matches: [GPXPhotoMatch]) async {
        await runLocationEdit(
            matches.map { ($0.photo, ($0.coordinate.latitude, $0.coordinate.longitude)) },
            label: "Applying GPX coordinates to \(Self.counted(matches.count))…",
            summary: { "Geotagged \(Self.counted($0.changed.count)) from the GPX track" }
        )
    }

    private func runLocationEdit(
        _ targets: [(photo: Photo, coordinate: (latitude: Double, longitude: Double)?)],
        label: String,
        onFinish: @escaping @MainActor (BulkEditTally) async -> Void = { _ in },
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async {
        guard canWrite else { return }
        let index = libraryIndex
        await runBulkEdit(
            targets,
            id: { $0.photo.id },
            label: label,
            edit: { target, client -> Photo? in
                var updated = target.photo
                if let coordinate = target.coordinate {
                    try await client.setLocation(
                        photoID: updated.id,
                        latitude: coordinate.latitude,
                        longitude: coordinate.longitude
                    )
                } else {
                    do {
                        try await client.removeLocation(photoID: updated.id)
                    } catch let FlickrError.api(code, _) where code == 2 && !updated.hasLocation {
                        return nil // Flickr agrees that it has none.
                    } catch let FlickrError.api(code, _) where code == 2 {
                        // Already removed on flickr.com, so only the local copy is behind.
                    }
                }
                updated.latitude = target.coordinate?.latitude
                updated.longitude = target.coordinate?.longitude
                try? await index.updatePhotoLocation(
                    photoID: updated.id,
                    latitude: updated.latitude,
                    longitude: updated.longitude
                )
                return updated
            },
            apply: { self.applyLocationsInMemoryBatch(Array($0.values)) },
            onFinish: { tally in
                await onFinish(tally)
                guard !tally.changed.isEmpty else { return }
                await self.refreshIndexStats()
                await self.refreshPlaceCounts()
            },
            summary: summary
        )
    }

    // MARK: Deleting

    /// Permanently deletes an explicit immutable snapshot of photos captured before confirmation,
    /// purging all deleted IDs from every in-memory collection, SQLite, and the AI Vision queue.
    func delete(photos targets: [Photo]) async {
        await runDelete(targets, label: "Deleting \(Self.counted(targets.count))…") {
            "Deleted \(Self.counted($0.changed.count))"
        }
    }

    @discardableResult
    private func runDelete(
        _ targets: [Photo],
        label: String,
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async -> BulkEditTally? {
        guard canDelete else { return nil }
        let index = libraryIndex
        return await runBulkEdit(
            targets,
            id: { $0.id },
            label: label,
            maxConcurrent: 1,
            remainder: "deleted",
            edit: { photo, client -> Bool? in
                do {
                    try await client.delete(photoID: photo.id)
                } catch let FlickrError.api(code, _) where code == 1 {
                    // Not on Flickr anymore, for example because an earlier reply got lost.
                }
                try? await index.deletePhotos([photo.id])
                return true
            },
            onFinish: { tally in
                guard !tally.changed.isEmpty else { return }
                self.purgeDeletedPhotosFromMemory(Set(tally.changed))
                await self.refreshIndexStats()
                await self.refreshLocalTagCounts()
            },
            summary: summary
        )
    }

    // MARK: Duplicates

    /// Resolves a duplicate group: optionally copies tags and albums onto the keeper, then deletes
    /// or flags the others. Nothing is deleted unless everything that was asked for got copied.
    func resolveDuplicateGroup(
        _ group: DuplicateGroup,
        keeper: Photo,
        others: [Photo],
        mergeTags: Bool,
        mergeAlbums: Bool,
        deleteOthers: Bool,
        flagTag: String? = nil
    ) async {
        guard let client, !others.isEmpty, deleteOthers ? canDelete : canWrite else { return }
        let copies = Self.counted(others.count, "duplicate")
        var isReady = false

        await run(deleteOthers ? "Preparing to delete \(copies)…" : "Consolidating \(copies)…") {
            do {
                if mergeTags { try await self.copyTags(from: others, to: keeper, client: client) }
                if mergeAlbums { try await self.copyAlbums(from: others, to: keeper, client: client) }
                if deleteOthers {
                    // The keeper may have been deleted on flickr.com since the last sync. Deleting the
                    // others would then destroy the last copy.
                    _ = try await client.info(for: keeper.id)
                }
                try Task.checkCancellation()
                isReady = true
            } catch is CancellationError {
                return
            } catch {
                let lead = deleteOthers
                    ? "Nothing was deleted, because the photo you\u{2019}re keeping couldn\u{2019}t be checked and updated first."
                    : "The duplicates weren\u{2019}t flagged."
                self.report("\(lead) \(Self.message(for: error))", kind: .failure)
            }
        }
        guard isReady else { return }

        let name = keeper.title.isEmpty ? "Untitled" : keeper.title
        if deleteOthers {
            let tally = await runDelete(others, label: "Deleting \(copies)…") {
                "Kept \u{201C}\(name)\u{201D} and deleted \(Self.counted($0.changed.count, "duplicate"))"
            }
            if tally?.isComplete == true { duplicateGroups.removeAll { $0.id == group.id } }
        } else if let flagTag, !flagTag.isEmpty {
            await runTagEdit(
                on: others,
                label: "Flagging \(copies)…",
                newTags: { BulkMetadata.updatedTags(existing: $0.tags, adding: [flagTag], removing: []) },
                send: { photo, client in try await client.addTags(photoID: photo.id, tags: [flagTag]) },
                summary: { "Flagged \(Self.counted($0.doneCount, "duplicate")) with \u{201C}\(flagTag)\u{201D}" }
            )
        } else {
            report("Updated \u{201C}\(name)\u{201D} with what its duplicates had.", kind: .success)
        }
    }

    private func copyTags(from others: [Photo], to keeper: Photo, client: FlickrClient) async throws {
        var tags: [String] = []
        for other in others {
            // Read tags live: the copy may be deleted next, and only Flickr has their raw spelling.
            do {
                tags += try await client.photo(for: other.id).tags
            } catch let FlickrError.api(code, _) where code == 1 {
                continue // Already deleted on Flickr, so it has no tags left to keep.
            }
        }
        let extraTags = tags
        guard !extraTags.isEmpty else { return }
        let index = libraryIndex
        let merged = try await mutationCoordinator.serialized(for: keeper.id) {
            let current = await self.resolveAuthoritativePhotoOffMain(for: keeper.id, client: client, fallback: keeper)
            try await client.addTags(photoID: keeper.id, tags: extraTags)
            guard let merged = BulkMetadata.updatedTags(existing: current.tags, adding: extraTags, removing: []) else {
                return [String]?.none
            }
            try? await index.updatePhotoTags(photoID: keeper.id, tags: merged)
            return merged
        }
        if let merged { applyInMemoryBatch([keeper.id: merged]) { $0.tags = $1 } }
    }

    /// Adds the keeper to every album its copies are in, as Flickr lists them now. The local index
    /// can't answer this: it learns memberships last, and misses changes that keep an album's size.
    private func copyAlbums(from others: [Photo], to keeper: Photo, client: FlickrClient) async throws {
        var joined = Set(try await client.albumIDs(containing: keeper.id))
        var added = false
        for other in others {
            let albumIDs: [String]
            do {
                albumIDs = try await client.albumIDs(containing: other.id)
            } catch let FlickrError.api(code, _) where code == 1 {
                continue // Already deleted on Flickr, so it's in no album.
            }
            for albumID in albumIDs where joined.insert(albumID).inserted {
                try Task.checkCancellation()
                do {
                    try await client.addPhoto(keeper.id, toAlbum: albumID)
                } catch let FlickrError.api(code, _) where code == 3 {
                    // Already there.
                }
                try? await libraryIndex.addPhoto(keeper.id, toAlbum: albumID)
                added = true
            }
        }
        if added { await loadAlbums() }
    }

    // MARK: Adding to Albums

    func createAlbum(title: String, description: String, from photoIDs: [String]) async {
        guard let client, canWrite, let cover = photoIDs.first else { return }
        var created: Album?
        await run("Creating album \u{201C}\(title)\u{201D}…") {
            created = try await client.createAlbum(title: title, description: description, primaryPhotoID: cover)
        }
        guard var album = created else { return }
        album.title = title
        // The index needs the album before it can record what's in it.
        await loadAlbums()
        await fileInAlbum(photoIDs, album: album) {
            "Created \u{201C}\(title)\u{201D} with \(Self.counted($0.doneCount))"
        }
    }

    func addSelectedToAlbum(_ album: Album) async {
        await addPhotoIDs(selectedPhotos.map(\.id), toAlbum: album)
    }

    func addPhotoIDs(_ photoIDs: [String], toAlbum album: Album) async {
        await fileInAlbum(photoIDs, album: album) { tally in
            "Added \(Self.counted(tally.changed.count)) to \(album.title)\(Self.unchangedNote(tally, "already there"))"
        }
    }

    private func fileInAlbum(
        _ photoIDs: [String],
        album: Album,
        summary: @escaping @MainActor (BulkEditTally) -> String
    ) async {
        guard canWrite else { return }
        let index = libraryIndex
        // One at a time: Flickr keeps the order in which photos are added. Not exclusive: adding twice
        // changes nothing, and a refusal here would leave a new album with only its cover.
        await runBulkEdit(
            photoIDs,
            id: { $0 },
            label: "Adding \(Self.counted(photoIDs.count)) to \(album.title)…",
            maxConcurrent: 1,
            exclusive: false,
            remainder: "added",
            edit: { photoID, client -> Bool? in
                var isNew = true
                do {
                    try await client.addPhoto(photoID, toAlbum: album.id)
                } catch let FlickrError.api(code, _) where code == 3 {
                    isNew = false
                }
                try? await index.addPhoto(photoID, toAlbum: album.id)
                return isNew ? true : nil
            },
            onFinish: { tally in
                await self.loadAlbums()
                guard self.source == .notInAlbum else { return }
                let left = Set(tally.failed + tally.untried)
                let filed = Set(photoIDs).subtracting(left)
                let before = self.photos.count
                self.photos.removeAll { filed.contains($0.id) }
                self.totalPhotos = max(0, self.totalPhotos - (before - self.photos.count))
                self.selection.subtract(filed)
            },
            summary: summary
        )
    }
}
