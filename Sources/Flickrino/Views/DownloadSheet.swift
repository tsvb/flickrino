import FlickrKit
import SwiftUI

struct DownloadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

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
    @State private var lastPlan: [BackupPlanItem] = []
    @State private var lastSummary: BackupSummary?
    @State private var downloadTask: Task<Void, Never>?

    private var selectedAlbum: Album? {
        guard let selectedAlbumID else { return nil }
        return model.albums.first { $0.id == selectedAlbumID }
    }

    private var estimatedCount: Int {
        switch scope {
        case .selected:
            return model.selection.count
        case .album:
            return selectedAlbum?.totalCount ?? 0
        case .fullLibrary:
            return model.isLocalIndexReady ? model.indexStats.photoCount : model.totalPhotos
        }
    }

    private var canStart: Bool {
        guard destination != nil, !isRunning, !isPreparingPlan else { return false }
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
                .disabled(isRunning)

                if scope == .album, !model.albums.isEmpty {
                    Picker("Album", selection: $selectedAlbumID) {
                        ForEach(model.albums) { album in
                            Text("\(album.title) (\(album.totalCount))")
                                .tag(Optional(album.id))
                        }
                    }
                    .disabled(isRunning)
                }

                Picker("Size", selection: $size) {
                    ForEach(PhotoSize.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
                .disabled(isRunning)

                LabeledContent("Folder") {
                    HStack {
                        Text(destination?.path(percentEncoded: false) ?? "Not chosen")
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(destination == nil ? .secondary : .primary)
                        Button("Choose…") { showPicker = true }
                            .disabled(isRunning)
                    }
                }

                Section("Backup Options") {
                    Toggle("Skip files already downloaded (incremental backup)", isOn: $skipExisting)
                    Toggle("Write JSON metadata sidecars (tags, albums, EXIF, AI Vision)", isOn: $writeSidecars)
                    if scope != .selected {
                        Toggle("Organize into album folders", isOn: $organizeByAlbum)
                    }
                }
                .disabled(isRunning)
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
                if !isRunning, let summary = lastSummary, !summary.failures.isEmpty {
                    Button("Retry Failed (\(summary.failures.count))") {
                        downloadTask = Task { await start(retryFailuresOnly: true) }
                    }
                }
                Spacer()
                if isRunning {
                    Button("Stop", role: .cancel) {
                        downloadTask?.cancel()
                    }
                } else {
                    Button(lastSummary != nil ? "Done" : "Cancel") { dismiss() }
                }
                Button(primaryActionLabel) {
                    downloadTask = Task { await start(retryFailuresOnly: false) }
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
                lastBackupPath = url.path(percentEncoded: false)
            }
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

    private func configureDefaults() {
        if !lastBackupPath.isEmpty, FileManager.default.fileExists(atPath: lastBackupPath) {
            destination = URL(fileURLWithPath: lastBackupPath, isDirectory: true)
        } else {
            destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        }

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

    private func start(retryFailuresOnly: Bool) async {
        guard let client = model.client, let destination else { return }

        let plan: [BackupPlanItem]
        if retryFailuresOnly, let failed = lastSummary?.failures, !failed.isEmpty {
            let failedIDs = Set(failed.map(\.photo.id))
            plan = lastPlan.filter { failedIDs.contains($0.photo.id) }
        } else {
            isPreparingPlan = true
            switch scope {
            case .selected:
                plan = await model.buildBackupPlan(
                    album: nil,
                    fullLibrary: false,
                    organizeIntoAlbumFolders: false
                )
            case .album:
                plan = await model.buildBackupPlan(
                    album: selectedAlbum,
                    fullLibrary: false,
                    organizeIntoAlbumFolders: organizeByAlbum
                )
            case .fullLibrary:
                plan = await model.buildBackupPlan(
                    album: nil,
                    fullLibrary: true,
                    organizeIntoAlbumFolders: organizeByAlbum
                )
            }
            isPreparingPlan = false
        }

        guard !plan.isEmpty else {
            model.report("No photos matched the selected export scope.", kind: .info)
            return
        }

        lastPlan = plan
        lastSummary = nil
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

        let exifSnapshot = writeSidecars ? await model.exifCache.allEntries() : [:]
        let visionSnapshot = writeSidecars ? model.visionResults : [:]

        let exporter = BackupExporter(client: client)
        let summary = await exporter.export(
            plan: plan,
            into: destination,
            options: options,
            exifByPhotoID: exifSnapshot,
            visionByPhotoID: visionSnapshot
        ) { update in
            Task { @MainActor in
                progress = update
            }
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
