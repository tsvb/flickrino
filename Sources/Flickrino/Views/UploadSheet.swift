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
    }

    func cached(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func thumbnail(for url: URL, isVideo: Bool, maxPixelSize: Int = 128) async -> NSImage? {
        if let hit = cached(for: url) { return hit }
        let cgImage: CGImage? = await Task.detached(priority: .utility) {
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
        cache.setObject(image, forKey: url as NSURL)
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

    @State private var items: [UploadItem] = []
    @State private var options = UploadOptions()
    @State private var tagText = ""
    @State private var targetAlbumID: String?
    @State private var isUploading = false
    @State private var isScanning = false
    @State private var isCheckingDuplicates = false
    @State private var showFileImporter = false
    @State private var showFolderImporter = false
    @State private var isTargeted = false
    @State private var scanNote: String?
    @State private var uploadTask: Task<Void, Never>?
    @State private var scanTask: Task<Void, Never>?
    @State private var duplicateCheckTask: Task<Void, Never>?
    @State private var activeSecurityScopedURLs: [URL] = []

    @AppStorage("flickrino.upload.sendToAIQueue") private var sendToAIQueue = false
    @AppStorage("flickrino.upload.autoApplyAI") private var autoApplyAI = true

    private var completedCount: Int {
        items.filter { if case .done = $0.state { return true } else { return false } }.count
    }

    private var pendingCount: Int {
        items.filter {
            switch $0.state {
            case .waiting, .failed: return true
            default: return false
            }
        }.count
    }

    private var totalQueueBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    private var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalQueueBytes, countStyle: .file)
    }

    private var batchTags: [String] {
        FlickrTags.parse(tagText)
    }

    private var flaggedDuplicateCount: Int {
        items.filter { item in
            guard item.hasPotentialDuplicate else { return false }
            switch item.state {
            case .waiting, .failed: return true
            case .uploading, .done: return false
            }
        }.count
    }

    var body: some View {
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
                    Text("\(items.count) file\(items.count == 1 ? "" : "s") · \(formattedTotalSize)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !isUploading {
                        Button("Clear") {
                            items.removeAll()
                            scanNote = nil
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
            } else if flaggedDuplicateCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("\(flaggedDuplicateCount) staged file\(flaggedDuplicateCount == 1 ? "" : "s") may already exist in your Flickr library.")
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
                queueList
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
                                Text("Auto-apply AI tags and descriptions to Flickr")
                                Text("Merges suggested tags and fills empty descriptions as each upload finishes.")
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
                    ProgressView(value: Double(completedCount), total: Double(max(items.count, 1)))
                        .frame(width: 130)
                    Text("\(completedCount)/\(items.count)")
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
                Button("Upload \(pendingCount) File\(pendingCount == 1 ? "" : "s")") {
                    uploadTask = Task { await upload() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(pendingCount == 0 || isUploading || isScanning || !model.canWrite)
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
            scanTask?.cancel()
            duplicateCheckTask?.cancel()
            for url in activeSecurityScopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
            activeSecurityScopedURLs.removeAll()
        }
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
            .foregroundStyle(isTargeted ? Color.accentColor : Color.secondary.opacity(0.45))
            .background(
                (isTargeted ? Color.accentColor.opacity(0.08) : Color.clear),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .frame(height: items.isEmpty ? 92 : 64)
            .overlay {
                VStack(spacing: 4) {
                    Image(systemName: isTargeted ? "folder.fill.badge.plus" : "arrow.down.doc")
                        .font(items.isEmpty ? .title2 : .headline)
                    Text("Drop photos, videos, or entire folders here")
                        .font(.callout)
                    if items.isEmpty {
                        Text("Folders are scanned recursively for supported images and videos.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(isTargeted ? Color.accentColor : .secondary)
            }
            .dropDestination(for: URL.self) { urls, _ in
                enqueueScanned(urls)
                return true
            } isTargeted: { isTargeted = $0 }
    }

    private var queueList: some View {
        List {
            ForEach($items) { $item in
                UploadQueueRow(
                    item: $item,
                    batchPrefix: options.title,
                    batchTags: batchTags,
                    isUploading: isUploading,
                    onRemove: {
                        items.removeAll { $0.id == item.id }
                    }
                )
            }
            .onDelete { offsets in
                guard !isUploading else { return }
                items.remove(atOffsets: offsets)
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

    private func enqueueScanned(_ incomingURLs: [URL]) {
        guard !incomingURLs.isEmpty else { return }
        // Retain security-scoped access for dropped/picked roots until the sheet closes.
        for url in incomingURLs {
            if url.startAccessingSecurityScopedResource() {
                activeSecurityScopedURLs.append(url)
            }
        }

        let existing = Set(items.map(\.url))
        isScanning = true
        scanNote = nil

        scanTask = Task {
            let discovered = await Task.detached(priority: .userInitiated) {
                UploadScanner.scan(urls: incomingURLs, excluding: existing)
            }.value
            guard !Task.isCancelled else { return }

            for file in discovered {
                items.append(UploadItem(
                    url: file.url,
                    fileSize: file.fileSize,
                    isVideo: file.isVideo,
                    relativeFolder: file.relativeFolder
                ))
            }
            isScanning = false

            let folderCount = Set(discovered.compactMap(\.relativeFolder)).count
            if discovered.isEmpty {
                scanNote = "No new supported photos or videos found."
            } else if folderCount > 0 {
                scanNote = "Added \(discovered.count) file\(discovered.count == 1 ? "" : "s") from \(folderCount) folder\(folderCount == 1 ? "" : "s")."
            } else {
                scanNote = nil
            }

            if !discovered.isEmpty && model.isLocalIndexReady {
                let newURLs = discovered.map(\.url)
                duplicateCheckTask?.cancel()
                isCheckingDuplicates = true
                duplicateCheckTask = Task {
                    let matchesByURL = await model.checkUploadDuplicates(for: newURLs)
                    guard !Task.isCancelled else { return }
                    for idx in items.indices {
                        if let matches = matchesByURL[items[idx].url] {
                            items[idx].duplicateMatches = matches
                        }
                    }
                    isCheckingDuplicates = false
                }
            }
        }
    }

    /// Uploads serially. Flickr throttles parallel uploads from one account, and
    /// serial keeps the per-file status honest. Retries previously failed items on re-run.
    private func upload() async {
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
            let needsScope = fileURL.startAccessingSecurityScopedResource()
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
                items[index].state = .failed(error.localizedDescription)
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
