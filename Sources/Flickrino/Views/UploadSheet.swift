import AppKit
import AVFoundation
import FlickrKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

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
        var likelyDuplicateCount = 0
        var similarCount = 0
        var unconfirmedCount = 0
        var missedAlbumCount = 0

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        }
    }

    @State private var queue = UploadQueue()
    @State private var options = UploadOptions()
    @State private var tagText = ""
    @State private var targetAlbumID: String?
    @State private var showFileImporter = false
    @State private var showFolderImporter = false
    @State private var isTargeted = false
    @State private var uploadTask: Task<Void, Never>?
    /// Set while asking whether the AI service may get photos; holds the tags of the upload that waits.
    @State private var pendingConsent: (settings: VisionSettings, batchTags: [String])?

    @AppStorage("flickrino.upload.sendToAIQueue") private var sendToAIQueue = false
    @AppStorage("flickrino.upload.autoApplyAI.v2") private var autoApplyAI = false

    private var items: [UploadItem] { queue.items }
    private var isUploading: Bool { queue.isUploading }

    private func computeSummary() -> QueueSummary {
        var summary = QueueSummary()
        for item in items {
            summary.totalBytes += item.fileSize
            switch item.state {
            case .done:
                summary.completedCount += 1
                if item.missedAlbum != nil { summary.missedAlbumCount += 1 }
            case .waiting, .failed, .unconfirmed:
                summary.pendingCount += 1
                if case .unconfirmed = item.state { summary.unconfirmedCount += 1 }
                if item.isLikelyDuplicate {
                    summary.likelyDuplicateCount += 1
                } else if item.hasPotentialDuplicate {
                    summary.similarCount += 1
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
                if queue.isScanning {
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
                        Button("Clear") { queue.removeAll() }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }
            }

            dropZone

            if let scanNote = queue.scanNote {
                HStack(spacing: 6) {
                    Image(systemName: "folder.badge.plus")
                        .foregroundStyle(.secondary)
                    Text(scanNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            if queue.isCheckingDuplicates {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Checking library for existing duplicates…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else if summary.likelyDuplicateCount + summary.similarCount > 0 {
                notice(duplicateNotice(summary)) {
                    if summary.likelyDuplicateCount > 0 {
                        Button("Skip Duplicates") { queue.removeDuplicates() }
                    }
                }
            }

            if let stopReason = queue.stopReason, !isUploading {
                notice("The upload stopped early. \(stopReason)") { EmptyView() }
            }

            if summary.unconfirmedCount > 0, !isUploading {
                notice("Flickr didn\u{2019}t confirm \(summary.unconfirmedCount) file\(summary.unconfirmedCount == 1 ? "" : "s"). Uploading again looks for \(summary.unconfirmedCount == 1 ? "it" : "them") there first, so nothing is sent twice.") {
                    EmptyView()
                }
            }

            if summary.missedAlbumCount > 0, !isUploading {
                notice("\(summary.missedAlbumCount) uploaded photo\(summary.missedAlbumCount == 1 ? " isn\u{2019}t" : "s aren\u{2019}t") in the album yet.") {
                    Button("Add to Album Again") {
                        uploadTask = Task { await queue.retryMissedAlbums(model: model) }
                    }
                    .disabled(!model.canWrite)
                }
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
                    // Escape closes the sheet only when that wouldn't throw away a list of files.
                    Button("Close") { dismiss() }
                        .keyboardShortcut(summary.pendingCount == 0 ? .cancelAction : nil)
                }
                Button("Upload \(summary.pendingCount) File\(summary.pendingCount == 1 ? "" : "s")") {
                    if sendToAIQueue, model.canRunVision, model.visionSettings.needsPhotoConsent {
                        pendingConsent = (model.visionSettings, parsedBatchTags)
                    } else {
                        startUpload(batchTags: parsedBatchTags)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(summary.pendingCount == 0 || isUploading || queue.isScanning || !model.canWrite)
            }
        }
        .padding(20)
        .frame(width: 680, height: items.isEmpty ? 540 : 720)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.image, .movie, .folder],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { queue.add(urls, model: model) }
        }
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { queue.add(urls, model: model) }
        }
        .confirmationDialog(
            "Send photos to \(pendingConsent?.settings.destinationLabel ?? "") after uploading?",
            isPresented: Binding(get: { pendingConsent != nil }, set: { if !$0 { pendingConsent = nil } }),
            titleVisibility: .visible,
            presenting: pendingConsent
        ) { pending in
            Button("Allow and Upload") {
                model.visionSettings.allowPhotos(to: pending.settings.provider)
                startUpload(batchTags: pending.batchTags)
            }
            Button("Upload Without AI") { startUpload(batchTags: pending.batchTags, usesAI: false) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.settings.photoConsentMessage)
        }
        .interactiveDismissDisabled(isUploading || summary.pendingCount > 0)
        .onDisappear {
            uploadTask?.cancel()
            queue.close()
            LocalThumbnailCache.shared.clear()
        }
    }

    private func duplicateNotice(_ summary: QueueSummary) -> String {
        var parts: [String] = []
        let likely = summary.likelyDuplicateCount, similar = summary.similarCount
        if likely > 0 {
            parts.append("\(likely) file\(likely == 1 ? " seems" : "s seem") to be in your Flickr library already.")
        }
        if similar > 0 {
            parts.append("\(similar) file\(similar == 1 ? " looks" : "s look") similar to a photo there. Click \u{201C}Similar\u{201D} to compare.")
        }
        return parts.joined(separator: " ")
    }

    private func notice(_ text: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption.weight(.medium))
            Spacer()
            if !isUploading {
                action().controlSize(.mini)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35), lineWidth: 1))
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
                queue.add(urls, model: model)
                return true
            } isTargeted: { targeted in
                isTargeted = !isUploading && targeted
            }
    }

    private func queueList(batchTags: [String]) -> some View {
        @Bindable var queue = queue
        return List {
            ForEach($queue.items) { $item in
                UploadQueueRow(
                    item: $item,
                    batchPrefix: options.title,
                    batchTags: batchTags,
                    isUploading: isUploading,
                    onRemove: { queue.remove(id: item.id) }
                )
            }
            .onDelete { queue.remove(atOffsets: $0) }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
        .frame(minHeight: 190, maxHeight: 240)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func startUpload(batchTags: [String], usesAI: Bool = true) {
        var applied = options
        applied.tags = batchTags
        uploadTask = Task {
            let canClose = await queue.upload(
                options: applied,
                albumID: targetAlbumID,
                sendToAIQueue: sendToAIQueue && usesAI,
                autoApplyAI: autoApplyAI,
                startAI: model.canRunVision,
                model: model
            )
            uploadTask = nil
            if canClose { dismiss() }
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

    private var problem: (label: String, detail: String)? {
        switch item.state {
        case let .failed(message):
            (message, message)
        case .unconfirmed:
            ("Not confirmed", "The connection ended before Flickr answered, so this file may or may not be there. Uploading again looks for it first.")
        case .done:
            item.missedAlbum.map { ("Not added to the album", $0.reason) }
        case .waiting, .uploading:
            nil
        }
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
                                Text(item.isLikelyDuplicate ? "Duplicate" : "Similar")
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
                    if let (label, detail) = problem {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .help(detail)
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
        case .unconfirmed:
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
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
