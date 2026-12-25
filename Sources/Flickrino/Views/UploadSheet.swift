import AppKit
import AVFoundation
import FlickrKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct UploadItem: Identifiable {
    enum State: Equatable {
        case waiting
        case uploading
        case done(photoID: String)
        case failed(String)
    }

    let id = UUID()
    var url: URL
    var fileSize: Int64
    var isVideo: Bool
    var relativeFolder: String?
    var customTitle: String = ""
    var customTagText: String = ""
    var duplicateMatches: [UploadDuplicateMatch] = []
    var state: State = .waiting

    var customTags: [String] {
        FlickrTags.parse(customTagText)
    }

    var hasPotentialDuplicate: Bool { !duplicateMatches.isEmpty }
}

/// Lightweight off-main thumbnail cache for local files staged in the upload queue.
@MainActor
private final class LocalThumbnailCache {
    static let shared = LocalThumbnailCache()
    private let cache = NSCache<NSURL, NSImage>()

    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 64 * 1024 * 1024 // 64 MB cap
    }

    func cached(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func clear() {
        cache.removeAllObjects()
    }

    func thumbnail(for url: URL, isVideo: Bool, maxPixelSize: Int = 128) async -> NSImage? {
        if let hit = cached(for: url) { return hit }
        let cgImage: CGImage? = await Task.detached(priority: .utility) {
            guard SecureFileIO.isRegularNonSymlinkFile(url) else { return nil }
            if isVideo {
                let asset = AVURLAsset(url: url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
                let time = CMTime(seconds: 0.5, preferredTimescale: 600)
                if let result = try? await generator.image(at: time) {
                    return result.image
                }
                if let fallback = try? await generator.image(at: .zero) {
                    return fallback.image
                }
                return nil
            } else {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }
        }.value

        guard let cgImage else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let cost = max(1, cgImage.bytesPerRow * cgImage.height)
        cache.setObject(image, forKey: url as NSURL, cost: cost)
        return image
    }
}

private struct LocalFileThumbnail: View {
    let url: URL
    let isVideo: Bool

    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let displayed = image ?? LocalThumbnailCache.shared.cached(for: url) {
                Image(nsImage: displayed)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: isVideo ? "video" : "photo")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .overlay(alignment: .bottomTrailing) {
            if isVideo {
                Image(systemName: "video.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
                    .padding(2)
            }
        }
        .task(id: url) {
            if let hit = LocalThumbnailCache.shared.cached(for: url) {
                image = hit
                return
            }
            let loaded = await LocalThumbnailCache.shared.thumbnail(for: url, isVideo: isVideo)
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}

struct UploadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private struct QueueSummary {
        var completedCount = 0
        var pendingCount = 0
        var totalBytes: Int64 = 0
        var flaggedDuplicateCount = 0

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        }
    }

    @State private var items: [UploadItem] = []
    @State private var options = UploadOptions()
    @State private var tagText = ""
    @State private var targetAlbumID: String?
    @State private var isUploading = false
    @State private var pendingScans = 0
    @State private var pendingDuplicateChecks = 0
    @State private var showFileImporter = false
    @State private var showFolderImporter = false
    @State private var isTargeted = false
    @State private var scanNote: String?
    @State private var uploadTask: Task<Void, Never>?
    @State private var scanTask: Task<Void, Never>?
    /// Changes when the queue is cleared or closed; scans started before that are discarded.
    @State private var scanGeneration: UInt64 = 0
    @State private var duplicateCheckTask: Task<Void, Never>?
    @State private var activeSecurityScopedURLs: Set<URL> = []

    @AppStorage("flickrino.upload.sendToAIQueue") private var sendToAIQueue = false
    @AppStorage("flickrino.upload.autoApplyAI.v2") private var autoApplyAI = false

    private var isScanning: Bool { pendingScans > 0 }
    private var isCheckingDuplicates: Bool { pendingDuplicateChecks > 0 }

    private func computeSummary() -> QueueSummary {
        var summary = QueueSummary()
        for item in items {
            summary.totalBytes += item.fileSize
            switch item.state {
            case .done:
                summary.completedCount += 1
            case .waiting, .failed:
                summary.pendingCount += 1
                if item.hasPotentialDuplicate {
                    summary.flaggedDuplicateCount += 1
                }
            case .uploading:
                break
            }
        }
        return summary
    }

    var body: some View {
        let summary = computeSummary()
        let parsedBatchTags = FlickrTags.parse(tagText)

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Upload Photos & Videos").font(.title2.bold())
                Spacer()
                if isScanning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Scanning folders…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if !items.isEmpty {
                    Text("\(items.count) file\(items.count == 1 ? "" : "s") · \(summary.formattedSize)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !isUploading {
                        Button("Clear") {
                            discardPendingScans()
                            items.removeAll()
                            scanNote = nil
                            releaseUnusedSecurityScopes()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }
            }

            dropZone

            if let scanNote {
                HStack(spacing: 6) {
                    Image(systemName: "folder.badge.plus")
                        .foregroundStyle(.secondary)
                    Text(scanNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            if isCheckingDuplicates {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Checking library for existing duplicates…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else if summary.flaggedDuplicateCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("\(summary.flaggedDuplicateCount) staged file\(summary.flaggedDuplicateCount == 1 ? "" : "s") may already exist in your Flickr library.")
                        .font(.caption.weight(.medium))
                    Spacer()
                    if !isUploading {
                        Button("Skip Duplicates") {
                            items.removeAll { item in
                                guard item.hasPotentialDuplicate else { return false }
                                switch item.state {
                                case .waiting, .failed: return true
                                case .uploading, .done: return false
                                }
                            }
                            releaseUnusedSecurityScopes()
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35), lineWidth: 1))
            }

            if !items.isEmpty {
                queueList(batchTags: parsedBatchTags)
            }

            Form {
                Section("Batch defaults (applied to every file)") {
                    TextField("Title prefix (blank uses filename)", text: $options.title)
                    TextField("Description", text: $options.description, axis: .vertical)
                        .lineLimit(2...3)
                    TextField("Batch tags, comma separated", text: $tagText)

                    HStack(spacing: 12) {
                        Picker("Visibility", selection: Binding(
                            get: {
                                PhotoVisibility(
                                    isPublic: options.isPublic,
                                    isFriend: options.isFriend,
                                    isFamily: options.isFamily
                                )
                            },
                            set: { vis in
                                options.isPublic = vis.isPublic
                                options.isFriend = vis.isFriend
                                options.isFamily = vis.isFamily
                            }
                        )) {
                            ForEach(PhotoVisibility.allCases, id: \.self) { level in
                                Text(level.label).tag(level)
                            }
                        }

                        Picker("Safety", selection: $options.safetyLevel) {
                            Text("Safe").tag(1)
                            Text("Moderate").tag(2)
                            Text("Restricted").tag(3)
                        }
                    }

                    Toggle("Hide from public search", isOn: $options.hidden)

                    Picker("Add to album", selection: $targetAlbumID) {
                        Text("None").tag(String?.none)
                        ForEach(model.albums) { album in
                            Text(album.title).tag(String?.some(album.id))
                        }
                    }
                }

                Section("After upload") {
                    Toggle(isOn: $sendToAIQueue) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Send to AI Queue after upload", systemImage: "sparkles")
                            Text("Automatically analyze new uploads with \(model.visionSettings.activeSummaryLabel).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if sendToAIQueue {
                        Toggle(isOn: $autoApplyAI) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto-apply AI tags and empty descriptions to these uploads")
                                Text("Applies only to files uploaded in this batch; leaves existing queue settings untouched.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 18)
                        .disabled(!model.canWrite)

                        if let reason = model.visionUnavailableReason {
                            Label(reason, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.leading, 18)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isUploading)

            HStack {
                Button("Add Files…") { showFileImporter = true }
                    .disabled(isUploading)
                Button("Add Folder…") { showFolderImporter = true }
                    .disabled(isUploading)
                if isUploading {
                    ProgressView(value: Double(summary.completedCount), total: Double(max(items.count, 1)))
                        .frame(width: 130)
                    Text("\(summary.completedCount)/\(items.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isUploading {
                    Button("Stop", role: .cancel) {
                        uploadTask?.cancel()
                    }
                } else {
                    Button("Close") { dismiss() }
                }
                Button("Upload \(summary.pendingCount) File\(summary.pendingCount == 1 ? "" : "s")") {
                    let tagsSnapshot = parsedBatchTags
                    uploadTask = Task { await upload(batchTags: tagsSnapshot) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(summary.pendingCount == 0 || isUploading || isScanning || !model.canWrite)
            }
        }
        .padding(20)
        .frame(width: 680, height: items.isEmpty ? 540 : 720)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.image, .movie, .folder],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { enqueueScanned(urls) }
        }
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { enqueueScanned(urls) }
        }
        .onDisappear {
            uploadTask?.cancel()
            discardPendingScans()
            for url in activeSecurityScopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
            activeSecurityScopedURLs.removeAll()
            LocalThumbnailCache.shared.clear()
        }
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
            .foregroundStyle(isTargeted && !isUploading ? Color.accentColor : Color.secondary.opacity(0.45))
            .background(
                (isTargeted && !isUploading ? Color.accentColor.opacity(0.08) : Color.clear),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .frame(height: items.isEmpty ? 92 : 64)
            .overlay {
                VStack(spacing: 4) {
                    Image(systemName: isTargeted && !isUploading ? "folder.fill.badge.plus" : "arrow.down.doc")
                        .font(items.isEmpty ? .title2 : .headline)
                    Text(isUploading ? "Upload in progress…" : "Drop photos, videos, or entire folders here")
                        .font(.callout)
                    if items.isEmpty {
                        Text("Folders are scanned recursively for supported images and videos.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(isTargeted && !isUploading ? Color.accentColor : .secondary)
            }
            .opacity(isUploading ? 0.55 : 1.0)
            .dropDestination(for: URL.self) { urls, _ in
                guard !isUploading else { return false }
                enqueueScanned(urls)
                return true
            } isTargeted: { targeted in
                isTargeted = !isUploading && targeted
            }
    }

    private func queueList(batchTags: [String]) -> some View {
        List {
            ForEach($items) { $item in
                UploadQueueRow(
                    item: $item,
                    batchPrefix: options.title,
                    batchTags: batchTags,
                    isUploading: isUploading,
                    onRemove: {
                        items.removeAll { $0.id == item.id }
                        releaseUnusedSecurityScopes()
                    }
                )
            }
            .onDelete { offsets in
                guard !isUploading else { return }
                items.remove(atOffsets: offsets)
                releaseUnusedSecurityScopes()
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
        .frame(minHeight: 190, maxHeight: 240)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func discardPendingScans() {
        scanTask?.cancel()
        duplicateCheckTask?.cancel()
        scanGeneration &+= 1
        pendingScans = 0
        pendingDuplicateChecks = 0
    }

    private func releaseUnusedSecurityScopes() {
        // A folder still waiting to be scanned has no items yet but needs its scope.
        guard pendingScans == 0, !activeSecurityScopedURLs.isEmpty else { return }
        if items.isEmpty {
            for url in activeSecurityScopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
            activeSecurityScopedURLs.removeAll()
            return
        }

        let livePaths = Set(items.map { $0.url.standardizedFileURL.path })
        var toRelease: [URL] = []
        for scopedURL in activeSecurityScopedURLs {
            let rootPath = scopedURL.standardizedFileURL.path
            // Files dropped one by one match exactly; only dropped folders need the full search.
            if livePaths.contains(rootPath) { continue }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            let stillUsed = livePaths.contains { $0.hasPrefix(prefix) }
            if !stillUsed {
                toRelease.append(scopedURL)
            }
        }
        for url in toRelease {
            url.stopAccessingSecurityScopedResource()
            activeSecurityScopedURLs.remove(url)
        }
    }

    private func enqueueScanned(_ incomingURLs: [URL]) {
        guard !incomingURLs.isEmpty, !isUploading else { return }
        for url in incomingURLs {
            if !activeSecurityScopedURLs.contains(url), url.startAccessingSecurityScopedResource() {
                activeSecurityScopedURLs.insert(url)
            }
        }

        // A second drop waits for the first scan instead of replacing it, so no files are lost.
        let previousScan = scanTask
        let gen = scanGeneration
        pendingScans += 1
        scanNote = nil

        scanTask = Task {
            await previousScan?.value
            guard scanGeneration == gen else { return }
            let existing = Set(items.map(\.url))
            let discovered = await Task.detached(priority: .userInitiated) {
                UploadScanner.scan(urls: incomingURLs, excluding: existing)
            }.value
            guard scanGeneration == gen else { return }

            let liveExisting = Set(items.map(\.url))
            let newItems: [UploadItem] = discovered.compactMap { file in
                guard !liveExisting.contains(file.url) else { return nil }
                return UploadItem(
                    url: file.url,
                    fileSize: file.fileSize,
                    isVideo: file.isVideo,
                    relativeFolder: file.relativeFolder
                )
            }
            if !newItems.isEmpty {
                items.append(contentsOf: newItems)
            }
            pendingScans -= 1
            releaseUnusedSecurityScopes()

            let folderCount = Set(newItems.compactMap(\.relativeFolder)).count
            if newItems.isEmpty {
                scanNote = "No new supported photos or videos found."
            } else if folderCount > 0 {
                scanNote = "Added \(newItems.count) file\(newItems.count == 1 ? "" : "s") from \(folderCount) folder\(folderCount == 1 ? "" : "s")."
            } else {
                scanNote = nil
            }

            if !newItems.isEmpty && model.isLocalIndexReady {
                let newURLs = newItems.map(\.url)
                pendingDuplicateChecks += 1
                duplicateCheckTask = Task {
                    let matchesByURL = await model.checkUploadDuplicates(for: newURLs)
                    guard scanGeneration == gen else { return }
                    pendingDuplicateChecks -= 1
                    for idx in items.indices {
                        if let matches = matchesByURL[items[idx].url] {
                            items[idx].duplicateMatches = matches
                        }
                    }
                }
            }
        }
    }

    /// Uploads serially. Flickr throttles parallel uploads from one account, and
    /// serial keeps the per-file status honest. Retries previously failed items on re-run.
    private func upload(batchTags: [String]) async {
        guard let client = model.client else { return }
        isUploading = true
        defer {
            isUploading = false
            uploadTask = nil
        }

        var applied = options
        applied.tags = batchTags

        var uploadedIDs: [String] = []

        for index in items.indices {
            if Task.isCancelled { break }
            switch items[index].state {
            case .waiting, .failed: break
            case .uploading, .done: continue
            }

            items[index].state = .uploading

            var perFile = applied
            let item = items[index]
            perFile.title = UploadMetadata.resolvedTitle(
                fileURL: item.url,
                customTitle: item.customTitle,
                batchPrefix: applied.title
            )
            perFile.tags = UploadMetadata.resolvedTags(
                batchTags: applied.tags,
                customTags: item.customTags
            )

            let fileURL = item.url
            let needsScope = !activeSecurityScopedURLs.contains(fileURL) && fileURL.startAccessingSecurityScopedResource()
            defer { if needsScope { fileURL.stopAccessingSecurityScopedResource() } }

            do {
                let photoID = try await client.upload(fileURL: fileURL, options: perFile)
                items[index].state = .done(photoID: photoID)
                uploadedIDs.append(photoID)

                if let albumID = targetAlbumID {
                    try? await client.addPhoto(photoID, toAlbum: albumID)
                }
            } catch is CancellationError {
                items[index].state = .waiting
                break
            } catch {
                items[index].state = .failed(HardenedSession.redactSensitiveText(error.localizedDescription))
            }
        }

        let failed = items.filter { if case .failed = $0.state { return true } else { return false } }.count
        if !uploadedIDs.isEmpty || failed > 0 {
            if failed == 0 {
                model.report("Uploaded \(uploadedIDs.count) file\(uploadedIDs.count == 1 ? "" : "s").", kind: .success)
            } else {
                model.report("Uploaded \(uploadedIDs.count), \(failed) failed.", kind: .failure)
            }
        }

        if !uploadedIDs.isEmpty {
            if sendToAIQueue {
                await model.enqueueUploadedPhotosInAIQueue(
                    photoIDs: uploadedIDs,
                    autoTagAndDescribe: autoApplyAI,
                    autoStart: model.canRunVision
                )
                if model.isLocalIndexReady {
                    model.startIndexSync(forceFull: false)
                }
                if failed == 0 {
                    dismiss()
                }
            } else if model.isLocalIndexReady {
                model.startIndexSync(forceFull: false)
            } else {
                async let albumsTask: Void = model.loadAlbums()
                async let photosTask: Void = model.loadPhotos(reset: true)
                _ = await (albumsTask, photosTask)
            }
        }
    }
}

private struct UploadQueueRow: View {
    @Binding var item: UploadItem
    let batchPrefix: String
    let batchTags: [String]
    let isUploading: Bool
    let onRemove: () -> Void

    @State private var showDuplicatePopover = false

    private var defaultTitlePlaceholder: String {
        UploadMetadata.resolvedTitle(fileURL: item.url, customTitle: "", batchPrefix: batchPrefix)
    }

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LocalFileThumbnail(url: item.url, isVideo: item.isVideo)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    stateIcon(item.state)
                    Text(item.url.lastPathComponent)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(formattedSize)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let folder = item.relativeFolder {
                        Text(folder)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .lineLimit(1)
                    }
                    if !item.duplicateMatches.isEmpty {
                        Button {
                            showDuplicatePopover.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(item.duplicateMatches.first?.isHighConfidence == true ? "Duplicate" : "Similar")
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Matches an existing photo in your Flickr library — click to compare")
                        .popover(isPresented: $showDuplicatePopover, arrowEdge: .trailing) {
                            UploadDuplicatePopover(
                                fileName: item.url.lastPathComponent,
                                matches: item.duplicateMatches,
                                canRemove: !isUploading,
                                onRemove: {
                                    showDuplicatePopover = false
                                    onRemove()
                                }
                            )
                        }
                    }
                    Spacer(minLength: 4)
                    if case let .failed(message) = item.state {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .help(message)
                    }
                    if !isUploading {
                        Button(action: onRemove) {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove from queue")
                    }
                }

                HStack(spacing: 8) {
                    TextField("Title: \(defaultTitlePlaceholder)", text: $item.customTitle)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .disabled(isUploading)

                    TextField(
                        batchTags.isEmpty ? "Tags (comma separated)" : "Extra tags (+\(batchTags.count) batch)",
                        text: $item.customTagText
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .disabled(isUploading)
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func stateIcon(_ state: UploadItem.State) -> some View {
        switch state {
        case .waiting:
            Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        case .uploading:
            ProgressView().controlSize(.mini)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        }
    }
}

private struct UploadDuplicatePopover: View {
    let fileName: String
    let matches: [UploadDuplicateMatch]
    let canRemove: Bool
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Already in Flickr Library?")
                    .font(.headline)
            }

            Text("\u{201C}\(fileName)\u{201D} matched \(matches.count) existing photo\(matches.count == 1 ? "" : "s") in your local index:")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(matches.prefix(3)) { match in
                HStack(spacing: 10) {
                    RemoteImage(url: match.photo.url(size: .thumbnail), maxPixelSize: 120)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(match.photo.title.isEmpty ? "Untitled" : match.photo.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(match.reason)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        HStack(spacing: 8) {
                            if let taken = match.photo.formattedDateTaken {
                                Text(taken)
                            }
                            if let w = match.photo.originalWidth, let h = match.photo.originalHeight {
                                Text("\(w) × \(h)")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            if canRemove {
                HStack {
                    Spacer()
                    Button("Remove from Upload Queue", role: .destructive, action: onRemove)
                        .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}
