import FlickrKit
import SwiftUI

struct DownloadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private static let backupBookmarkKey = "flickrino.lastBackupBookmark.v1"

    var initialAlbum: Album? = nil

    enum BackupScope: String, CaseIterable, Identifiable {
        case selected = "Selected Photos"
        case album = "Album"
        case fullLibrary = "Entire Library"

        var id: String { rawValue }
    }

    @AppStorage("flickrino.lastBackupPath") private var lastBackupPath = ""
    @State private var scope: BackupScope = .selected
    @State private var selectedAlbumID: Album.ID?
    @State private var size: PhotoSize = .original
    @State private var skipExisting = true
    @State private var writeSidecars = true
    @State private var organizeByAlbum = true
    @State private var destination: URL?
    @State private var showPicker = false

    @State private var isPreparingPlan = false
    @State private var isRunning = false
    @State private var progress: BackupProgress?
    @State private var failedPlanItems: [BackupPlanItem] = []
    @State private var lastSummary: BackupSummary?
    @State private var downloadTask: Task<Void, Never>?
    @State private var showOverwriteConfirmation = false
    @State private var pendingRetryFailuresOnly = false

    private var isBusy: Bool { isRunning || isPreparingPlan }

    private var selectedAlbum: Album? {
        guard let selectedAlbumID else { return nil }
        return model.albums.first { $0.id == selectedAlbumID }
    }

    private var canStart: Bool {
        guard destination != nil, !isBusy else { return false }
        switch scope {
        case .selected: return !model.selection.isEmpty
        case .album: return selectedAlbum != nil
        case .fullLibrary: return model.isConnected
        }
    }

    private var sheetTitle: String {
        switch scope {
        case .selected:
            let n = model.selection.count
            return "Export \(n) Photo\(n == 1 ? "" : "s")"
        case .album:
            return "Back Up Album"
        case .fullLibrary:
            return "Back Up Entire Library"
        }
    }

    private var primaryActionLabel: String {
        scope == .selected ? "Download" : "Start Backup"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(sheetTitle)
                    .font(.title2.bold())
                Text("Incremental local archive with optional JSON metadata sidecars and APFS multi-album cloning.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Form {
                Picker("Scope", selection: $scope) {
                    Text("Selected Photos (\(model.selection.count))")
                        .tag(BackupScope.selected)
                    if !model.albums.isEmpty {
                        Text("Single Album")
                            .tag(BackupScope.album)
                    }
                    let libCount = model.isLocalIndexReady ? model.indexStats.photoCount : model.totalPhotos
                    Text(libCount > 0
                        ? "Entire Library (\(libCount.formatted()) photos · \(model.albums.count) albums)"
                        : "Entire Library")
                        .tag(BackupScope.fullLibrary)
                }
                .disabled(isBusy)

                if scope == .album, !model.albums.isEmpty {
                    Picker("Album", selection: $selectedAlbumID) {
                        ForEach(model.albums) { album in
                            Text("\(album.title) (\(album.totalCount))")
                                .tag(Optional(album.id))
                        }
                    }
                    .disabled(isBusy)
                }

                Picker("Size", selection: $size) {
                    ForEach(PhotoSize.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
                .disabled(isBusy)

                LabeledContent("Folder") {
                    HStack {
                        Text(destination?.path(percentEncoded: false) ?? "Not chosen")
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(destination == nil ? .secondary : .primary)
                        Button("Choose…") { showPicker = true }
                            .disabled(isBusy)
                    }
                }

                Section("Backup Options") {
                    Toggle("Skip files already downloaded (incremental backup)", isOn: $skipExisting)
                    Toggle("Write JSON metadata sidecars (tags, albums, EXIF, AI Vision)", isOn: $writeSidecars)
                    if scope != .selected {
                        Toggle("Organize into album folders", isOn: $organizeByAlbum)
                    }
                }
                .disabled(isBusy)
            }
            .formStyle(.grouped)

            VStack(alignment: .leading, spacing: 4) {
                if size == .original {
                    Text("Originals keep full EXIF. Flickr falls back to the largest available size when an original isn't offered.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if scope == .fullLibrary && organizeByAlbum {
                    Text("Photos in multiple albums are downloaded once and cloned (copy-on-write) into each album folder; unfiled photos go into \"Not in an Album\".")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            if isPreparingPlan {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Building backup plan…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let progress {
                progressPanel(progress)
            }

            HStack {
                if lastSummary != nil, let destination {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                    }
                }
                if !isBusy, let summary = lastSummary, !summary.failures.isEmpty, !failedPlanItems.isEmpty {
                    Button("Retry Failed (\(summary.failures.count))") {
                        requestStart(retryFailuresOnly: true)
                    }
                }
                Spacer()
                if isBusy {
                    Button("Stop", role: .cancel) {
                        downloadTask?.cancel()
                    }
                } else {
                    Button(lastSummary != nil ? "Done" : "Cancel") { dismiss() }
                }
                Button(primaryActionLabel) {
                    requestStart(retryFailuresOnly: false)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStart)
            }
        }
        .padding(20)
        .frame(width: 580)
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result {
                destination = url
                persistDestinationBookmark(url)
            }
        }
        .confirmationDialog(
            "Overwrite existing files in \(destination?.lastPathComponent ?? "destination")?",
            isPresented: $showOverwriteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Overwrite & Start", role: .destructive) {
                let retryFlag = pendingRetryFailuresOnly
                launchExport(retryFailuresOnly: retryFlag)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Incremental skip is turned off and the chosen folder already contains files. Matching photo files and metadata sidecars will be replaced.")
        }
        .onAppear {
            configureDefaults()
        }
        .onDisappear {
            downloadTask?.cancel()
        }
    }

    @ViewBuilder
    private func progressPanel(_ p: BackupProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(p.completed), total: Double(max(p.total, 1)))

            HStack(spacing: 10) {
                Text("\(p.completed.formatted()) of \(p.total.formatted())")
                    .font(.callout.monospacedDigit().weight(.medium))

                if p.downloaded > 0 {
                    let bytes = ByteCountFormatter.string(fromByteCount: p.bytesDownloaded, countStyle: .file)
                    Text("\(p.downloaded.formatted()) downloaded (\(bytes))")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if p.skipped > 0 {
                    Text("\(p.skipped.formatted()) skipped")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if p.failed > 0 {
                    Text("\(p.failed.formatted()) failed")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.orange)
                }
                Spacer()
            }

            if isRunning, !p.currentFile.isEmpty {
                Text(p.currentFile)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if let manifest = lastSummary?.manifestURL {
                Label("Wrote \(manifest.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if let failures = lastSummary?.failures, !failures.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(failures.prefix(4)) { failure in
                        let name = failure.photo.title.isEmpty ? failure.photo.id : failure.photo.title
                        Text("• \(name): \(failure.error)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                    if failures.count > 4 {
                        Text("…and \(failures.count - 4) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func persistDestinationBookmark(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(bookmark, forKey: Self.backupBookmarkKey)
            lastBackupPath = ""
        } else {
            lastBackupPath = url.path(percentEncoded: false)
        }
    }

    private func restoreDestinationFromBookmark() -> URL? {
        if let data = UserDefaults.standard.data(forKey: Self.backupBookmarkKey) {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    persistDestinationBookmark(resolved)
                }
                if FileManager.default.fileExists(atPath: resolved.path) {
                    return resolved
                }
            }
        }
        if !lastBackupPath.isEmpty, FileManager.default.fileExists(atPath: lastBackupPath) {
            return URL(fileURLWithPath: lastBackupPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    private func configureDefaults() {
        destination = restoreDestinationFromBookmark()

        let currentAlbum = initialAlbum ?? model.albumForCurrentSource ?? albumFromLastLibrarySource
        selectedAlbumID = currentAlbum?.id ?? model.albums.first?.id

        if initialAlbum != nil {
            scope = .album
        } else if !model.selection.isEmpty {
            scope = .selected
        } else if currentAlbum != nil {
            scope = .album
        } else {
            scope = .fullLibrary
        }
    }

    private var albumFromLastLibrarySource: Album? {
        if case let .album(id) = model.lastLibrarySource {
            return model.albums.first { $0.id == id }
        }
        return nil
    }

    private func destinationHasExistingContents(_ folder: URL) -> Bool {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return false }
        return !entries.isEmpty
    }

    private func requestStart(retryFailuresOnly: Bool) {
        guard let destination, !isBusy else { return }
        if !skipExisting && destinationHasExistingContents(destination) {
            pendingRetryFailuresOnly = retryFailuresOnly
            showOverwriteConfirmation = true
            return
        }
        launchExport(retryFailuresOnly: retryFailuresOnly)
    }

    private func launchExport(retryFailuresOnly: Bool) {
        downloadTask?.cancel()
        downloadTask = Task { await start(retryFailuresOnly: retryFailuresOnly) }
    }

    private func start(retryFailuresOnly: Bool) async {
        guard let client = model.client, let destination else { return }

        let plan: [BackupPlanItem]
        if retryFailuresOnly, !failedPlanItems.isEmpty {
            plan = failedPlanItems
        } else {
            isPreparingPlan = true
            let built: [BackupPlanItem]
            do {
                switch scope {
                case .selected:
                    built = try await model.buildBackupPlan(
                        album: nil,
                        fullLibrary: false,
                        organizeIntoAlbumFolders: false
                    )
                case .album:
                    built = try await model.buildBackupPlan(
                        album: selectedAlbum,
                        fullLibrary: false,
                        organizeIntoAlbumFolders: organizeByAlbum
                    )
                case .fullLibrary:
                    built = try await model.buildBackupPlan(
                        album: nil,
                        fullLibrary: true,
                        organizeIntoAlbumFolders: organizeByAlbum
                    )
                }
            } catch {
                isPreparingPlan = false
                downloadTask = nil
                if !(error is CancellationError), !Task.isCancelled {
                    let reason = HardenedSession.redactSensitiveText(error.localizedDescription)
                    model.report("Backup not started: couldn\u{2019}t list every photo. \(reason)", kind: .failure)
                }
                return
            }
            isPreparingPlan = false
            guard !Task.isCancelled else {
                downloadTask = nil
                return
            }
            plan = built
        }

        guard !plan.isEmpty else {
            model.report("No photos matched the selected export scope.", kind: .info)
            downloadTask = nil
            return
        }

        lastSummary = nil
        failedPlanItems = []
        isRunning = true
        progress = BackupProgress(
            completed: 0,
            total: plan.count,
            downloaded: 0,
            skipped: 0,
            failed: 0,
            bytesDownloaded: 0,
            currentFile: ""
        )

        let scoped = destination.startAccessingSecurityScopedResource()
        defer {
            if scoped { destination.stopAccessingSecurityScopedResource() }
            isRunning = false
            downloadTask = nil
        }

        let options = BackupOptions(
            size: size,
            skipExisting: skipExisting,
            writeJSONSidecars: writeSidecars,
            writeManifest: scope != .selected || writeSidecars,
            organizeIntoAlbumFolders: scope != .selected && organizeByAlbum
        )

        let planIDs = Set(plan.map(\.photo.id))
        let exifSnapshot: [String: [ExifEntry]]
        let visionSnapshot: [String: VisionResult]
        if writeSidecars {
            exifSnapshot = await model.exifCache.allEntries(for: planIDs)
            var filteredVision: [String: VisionResult] = [:]
            filteredVision.reserveCapacity(min(planIDs.count, model.visionResults.count))
            for id in planIDs {
                if let res = model.visionResults[id] {
                    filteredVision[id] = res
                }
            }
            visionSnapshot = filteredVision
        } else {
            exifSnapshot = [:]
            visionSnapshot = [:]
        }

        guard !Task.isCancelled else { return }

        let gate = BackupProgressGate()
        let exporter = BackupExporter(client: client)
        let summary = await exporter.export(
            plan: plan,
            into: destination,
            options: options,
            exifByPhotoID: exifSnapshot,
            visionByPhotoID: visionSnapshot
        ) { update in
            guard gate.shouldEmit(completed: update.completed, total: update.total) else { return }
            Task { @MainActor in
                guard !gate.isFinished else { return }
                progress = update
            }
        }

        gate.markFinished()

        if !summary.failures.isEmpty {
            let failedIDs = Set(summary.failures.map(\.photo.id))
            failedPlanItems = plan.filter { failedIDs.contains($0.photo.id) }
        } else {
            failedPlanItems = []
        }

        lastSummary = summary
        progress = BackupProgress(
            completed: summary.total,
            total: summary.total,
            downloaded: summary.downloaded,
            skipped: summary.skipped,
            failed: summary.failures.count,
            bytesDownloaded: summary.bytesDownloaded,
            currentFile: ""
        )

        var parts: [String] = []
        if summary.downloaded > 0 { parts.append("\(summary.downloaded) downloaded") }
        if summary.skipped > 0 { parts.append("\(summary.skipped) skipped") }
        if !summary.failures.isEmpty { parts.append("\(summary.failures.count) failed") }
        let detail = parts.isEmpty ? "Nothing to export." : parts.joined(separator: ", ") + "."
        model.report(
            "Backup finished: \(detail)",
            kind: summary.failures.isEmpty ? .success : .failure
        )
    }
}

private final class BackupProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: CFAbsoluteTime = 0
    private var finished = false

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    func shouldEmit(completed: Int, total: Int) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        if completed >= total || now - lastEmit >= 0.1 {
            lastEmit = now
            return true
        }
        return false
    }
}
