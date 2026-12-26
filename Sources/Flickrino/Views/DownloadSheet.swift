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

    @State private var run = BackupRun()
    @State private var downloadTask: Task<Void, Never>?
    @State private var showOverwriteConfirmation = false
    @State private var pendingRetryFailuresOnly = false
    /// Where the last backup went, if that folder can't be found now.
    @State private var missingFolder: String?

    private var isBusy: Bool { run.isBusy }
    private var lastSummary: BackupSummary? { run.lastSummary }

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
                if let missingFolder, destination == nil {
                    HStack {
                        Label(
                            "Your last backup folder, \(missingFolder), isn\u{2019}t available. Connect its drive, or choose a folder.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        Spacer()
                        Button("Check Again") { restoreDestination() }
                            .controlSize(.small)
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

            if run.isPreparingPlan {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.isSyncingIndex ? "Checking Flickr for new photos first…" : "Building backup plan…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let progress = run.progress {
                progressPanel(progress)
            }

            HStack {
                if lastSummary != nil, let destination {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                    }
                }
                if !isBusy, let summary = lastSummary, !summary.failures.isEmpty, !run.failedPlanItems.isEmpty {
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
                        .keyboardShortcut(.cancelAction)
                }
                Button(primaryActionLabel) {
                    requestStart(retryFailuresOnly: false)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart)
            }
        }
        .padding(20)
        .frame(width: 580)
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result {
                destination = url
                missingFolder = nil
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
        .confirmationDialog(
            (run.staleLibrary?.unreadAlbums ?? 0) > 0
                ? "Some albums couldn\u{2019}t be read from Flickr"
                : "Flickr couldn\u{2019}t be checked for new photos",
            isPresented: Binding(get: { run.staleLibrary != nil }, set: { if !$0 { run.staleLibrary = nil } }),
            titleVisibility: .visible,
            presenting: run.staleLibrary
        ) { _ in
            Button("Back Up Anyway") {
                launchExport(retryFailuresOnly: false, acceptStaleLibrary: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { stale in
            let date = stale.lastSync?.formatted(date: .long, time: .shortened) ?? "an earlier check"
            let count = stale.unreadAlbums
            if count > 0 {
                Text("\(count.formatted()) album\(count == 1 ? "" : "s") changed on Flickr, but the changes couldn\u{2019}t be read. Photos added to \(count == 1 ? "it" : "them") recently would be missing from the album\u{2019}s folder. Trying again in a few minutes may help.")
            } else {
                Text("You can back up your library as it was on \(date). Anything added or changed since then would be missing from the backup.")
            }
        }
        .onAppear {
            configureDefaults()
        }
        .interactiveDismissDisabled(isBusy)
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

            if run.isRunning, !p.currentFile.isEmpty {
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

            if let summary = lastSummary {
                if let reason = summary.stopReason {
                    Label("Stopped early. \(reason.localizedDescription)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if summary.savedReduced > 0 {
                    Text("\(summary.savedReduced.formatted()) saved at reduced size, because Flickr didn\u{2019}t offer the original. The next backup tries again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let recordError = summary.recordError {
                    Label(recordError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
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

    private func restoreDestination() {
        let (folder, isStale) = BackupDestination.restore(
            bookmark: UserDefaults.standard.data(forKey: Self.backupBookmarkKey),
            path: lastBackupPath,
            fallback: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        )
        switch folder {
        case let .available(url):
            destination = url
            missingFolder = nil
            if isStale { persistDestinationBookmark(url) }
        case let .missing(path):
            destination = nil
            missingFolder = path
        case nil:
            destination = nil
        }
    }

    private func configureDefaults() {
        restoreDestination()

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

    private func launchExport(retryFailuresOnly: Bool, acceptStaleLibrary: Bool = false) {
        guard let destination else { return }
        let runScope: BackupRun.Scope = switch scope {
        case .selected: .selected
        case .album: .album(selectedAlbum)
        case .fullLibrary: .fullLibrary
        }
        downloadTask?.cancel()
        downloadTask = Task {
            await run.start(
                scope: runScope,
                into: destination,
                size: size,
                skipExisting: skipExisting,
                writeSidecars: writeSidecars,
                organizeByAlbum: organizeByAlbum,
                retryFailuresOnly: retryFailuresOnly,
                acceptStaleLibrary: acceptStaleLibrary,
                model: model
            )
        }
    }
}
