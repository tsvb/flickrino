import FlickrKit
import SwiftUI

/// Main-window streaming AI Vision queue and live review workspace.
///
/// Lives directly inside `NavigationSplitView` (no modal sheet), so progress, per-photo
/// write status, confirmations, Inspector tag cherry-picking, and Lightbox preview all
/// stay visible and interactive while photos stream continuously through the model.
struct AIQueueView: View {
    @Environment(AppModel.self) private var model

    @State private var scopeChoice = EnqueueScope.library
    @State private var filterMode = QueueFilter.all
    @State private var isEnqueueing = false
    @State private var pendingBulkApply: BulkApplyAction?

    enum EnqueueScope: String, CaseIterable, Identifiable {
        case library = "Entire Library"
        case currentView = "Last View"
        var id: String { rawValue }
    }

    enum QueueFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case active = "Pending"
        case ready = "Ready"
        case applied = "Applied"
        case failed = "Failed"
        var id: String { rawValue }
    }

    enum BulkApplyAction: Equatable {
        case applyAll(count: Int)
        case titlesOnly(count: Int)
        case fillEmptyDescriptions(count: Int)
        case replaceAllDescriptions(count: Int)
        case mergeTags(count: Int)

        var dialogTitle: String {
            switch self {
            case let .applyAll(count):
                return "Apply AI titles, empty descriptions, and tags to \(count.formatted()) photo\(count == 1 ? "" : "s")?"
            case let .titlesOnly(count):
                return "Overwrite titles on up to \(count.formatted()) photo\(count == 1 ? "" : "s")?"
            case let .fillEmptyDescriptions(count):
                return "Fill empty descriptions on up to \(count.formatted()) photo\(count == 1 ? "" : "s")?"
            case let .replaceAllDescriptions(count):
                return "Replace existing descriptions on up to \(count.formatted()) photo\(count == 1 ? "" : "s")?"
            case let .mergeTags(count):
                return "Merge AI tags into up to \(count.formatted()) photo\(count == 1 ? "" : "s")?"
            }
        }

        var confirmButtonLabel: String {
            switch self {
            case .applyAll: return "Apply All"
            case .titlesOnly: return "Apply Titles"
            case .fillEmptyDescriptions: return "Fill Empty Descriptions"
            case .replaceAllDescriptions: return "Replace Descriptions"
            case .mergeTags: return "Merge Tags"
            }
        }

        var isDestructive: Bool {
            switch self {
            case .applyAll, .titlesOnly, .replaceAllDescriptions:
                return true
            case .fillEmptyDescriptions, .mergeTags:
                return false
            }
        }

        var dialogMessage: String {
            switch self {
            case .applyAll:
                return "This writes AI-suggested titles (replacing existing titles), fills empty descriptions, and merges tags on Flickr for every ready/completed photo in the queue. You can click Stop Applying at any time."
            case .titlesOnly:
                return "Existing Flickr titles on ready/completed queue photos will be replaced with AI suggestions. You can click Stop Applying at any time."
            case .fillEmptyDescriptions:
                return "Only photos without a description will be updated on Flickr. Existing descriptions are preserved."
            case .replaceAllDescriptions:
                return "Existing hand-written descriptions on ready/completed queue photos will be overwritten on Flickr with AI summaries. You can click Stop Applying at any time."
            case .mergeTags:
                return "AI-suggested tags will be added alongside existing tags on Flickr without removing current tags."
            }
        }
    }

    private var queue: VisionQueue { model.visionQueue }

    private var activeSourceForEnqueue: PhotoSource {
        scopeChoice == .library ? .photostream : model.lastLibrarySource
    }

    private var filteredItems: [VisionQueueItem] {
        switch filterMode {
        case .all:
            return queue.items
        case .active:
            return queue.items.filter {
                switch $0.status {
                case .queued, .analyzing, .applying: return true
                default: return false
                }
            }
        case .ready:
            return queue.items.filter { $0.status == .ready }
        case .applied:
            return queue.items.filter {
                if case .applied = $0.status { return true }
                return false
            }
        case .failed:
            return queue.items.filter { $0.status.isFailed }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            controlHeader
            Divider()
            if queue.items.isEmpty {
                emptyState
            } else {
                queueList
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .confirmationDialog(
            pendingBulkApply?.dialogTitle ?? "Apply AI results?",
            isPresented: Binding(
                get: { pendingBulkApply != nil },
                set: { if !$0 { pendingBulkApply = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = pendingBulkApply {
                Button(action.confirmButtonLabel, role: action.isDestructive ? .destructive : nil) {
                    pendingBulkApply = nil
                    executeBulkApply(action)
                }
            }
            Button("Cancel", role: .cancel) { pendingBulkApply = nil }
        } message: {
            if let action = pendingBulkApply {
                Text(action.dialogMessage)
            }
        }
    }

    private func executeBulkApply(_ action: BulkApplyAction) {
        Task {
            switch action {
            case .applyAll:
                await queue.applyBulkToReady(
                    applyTitle: true,
                    applyDescription: true,
                    overwriteDescription: false,
                    mergeTags: true,
                    model: model
                )
            case .titlesOnly:
                await queue.applyBulkToReady(applyTitle: true, model: model)
            case .fillEmptyDescriptions:
                await queue.applyBulkToReady(applyDescription: true, overwriteDescription: false, model: model)
            case .replaceAllDescriptions:
                await queue.applyBulkToReady(applyDescription: true, overwriteDescription: true, model: model)
            case .mergeTags:
                await queue.applyBulkToReady(mergeTags: true, model: model)
            }
        }
    }

    // MARK: - Control Header

    private var controlHeader: some View {
        @Bindable var model = model
        @Bindable var queue = model.visionQueue
        let selectionCount = model.selection.count

        return VStack(alignment: .leading, spacing: 10) {
            // Row 1: Quick-enqueue bar (stream entire sets without chunk caps)
            HStack(spacing: 8) {
                Text("Add to queue:")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)

                if model.lastLibrarySource != .photostream {
                    Picker("", selection: $scopeChoice) {
                        Text("Entire Library").tag(EnqueueScope.library)
                        Text(model.title(for: model.lastLibrarySource)).tag(EnqueueScope.currentView)
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 150)
                }

                Button("All Untagged") {
                    Task { await enqueueMatching("is:untagged") }
                }
                .controlSize(.small)
                .disabled(isEnqueueing)

                Button("Missing Description") {
                    Task { await enqueueMatching("is:no-description") }
                }
                .controlSize(.small)
                .disabled(isEnqueueing)

                Button("All Unanalyzed") {
                    Task { await enqueueMatching("-is:analyzed") }
                }
                .controlSize(.small)
                .disabled(isEnqueueing)

                if selectionCount > 0 {
                    Button("Selected (\(selectionCount))") {
                        queue.enqueue(model.selectedPhotos, existingResults: model.visionResults)
                    }
                    .controlSize(.small)
                }

                Spacer()

                Picker("Engine", selection: $model.visionSettings.provider) {
                    ForEach(VisionProvider.allCases) { provider in
                        Text(provider.shortLabel).tag(provider)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 170)
                .disabled(queue.isRunning)
            }

            if let unavailable = model.visionUnavailableReason {
                Label(unavailable, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            // Row 2: Streaming playback controls + live progress
            HStack(spacing: 10) {
                if queue.isRunning {
                    Button(queue.isPaused ? "Resume" : "Pause", systemImage: queue.isPaused ? "play.fill" : "pause.fill") {
                        queue.togglePause()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Stop", systemImage: "stop.fill", role: .destructive) {
                        queue.stop()
                    }
                } else {
                    Button(
                        queue.queuedCount > 0 ? "Start Queue (\(queue.queuedCount.formatted()))" : "Start Queue",
                        systemImage: "play.fill"
                    ) {
                        queue.start(using: model)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled((queue.queuedCount == 0 && queue.skipAlreadyAnalyzed) || queue.items.isEmpty || !model.canRunVision || queue.isBulkApplying)
                }

                if queue.isBulkApplying {
                    Button("Stop Applying", systemImage: "stop.circle.fill", role: .destructive) {
                        queue.stopBulkApply()
                    }
                    .controlSize(.small)
                }

                if queue.isRunning || queue.isBulkApplying || queue.bulkApplyProgress != nil {
                    VStack(alignment: .leading, spacing: 2) {
                        ProgressView(value: queue.bulkApplyProgress ?? queue.progressFraction)
                            .frame(width: 190)
                        HStack(spacing: 6) {
                            if let bulkLabel = queue.bulkApplyLabel {
                                Text(bulkLabel)
                            } else {
                                Text("\(queue.completedCount.formatted())/\(queue.totalCount.formatted())")
                                if let eta = queue.estimatedRemainingLabel {
                                    Text("· \(eta)")
                                }
                                if let current = queue.currentPhotoTitle {
                                    Text("· \(current)").lineLimit(1)
                                }
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else if queue.queuedCount > 0 {
                    Text(VisionPricing.preflightEstimate(count: queue.queuedCount, settings: model.visionSettings))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if queue.failedCount > 0 && !queue.isRunning && !queue.isBulkApplying {
                    Button("Retry Failed (\(queue.failedCount))") {
                        queue.requeueFailed()
                        queue.start(using: model)
                    }
                    .controlSize(.small)
                }

                if !queue.isRunning && !queue.isBulkApplying {
                    let staleCount = queue.staleModelCount(
                        currentModelID: model.visionSettings.activeModelID,
                        existingResults: model.visionResults
                    )
                    if staleCount > 0 {
                        Button("Upgrade \(staleCount) to \(model.visionSettings.activeModelID)") {
                            queue.requeueDifferentModel(
                                currentModelID: model.visionSettings.activeModelID,
                                existingResults: model.visionResults
                            )
                            queue.start(using: model)
                        }
                        .controlSize(.small)
                        .help("Re-analyze photos whose cached result came from a different AI model")
                    }
                }

                if queue.completedCount > 0 && !queue.isRunning && !queue.isBulkApplying {
                    Button("Clear Finished") { queue.clearCompleted() }
                        .controlSize(.small)
                }

                if !queue.items.isEmpty {
                    Button("Clear Queue") { queue.clearAll() }
                        .controlSize(.small)
                        .disabled(queue.isRunning || queue.isBulkApplying)
                }
            }

            // Row 3: Auto-apply pipeline toggles + manual batch apply buttons
            HStack(spacing: 12) {
                Text("Auto-apply as each finishes:")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Titles", isOn: $queue.autoApply.applyTitle)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(!model.canWrite)

                Toggle("Empty descriptions", isOn: $queue.autoApply.fillEmptyDescription)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(!model.canWrite)

                Toggle("Merge tags", isOn: $queue.autoApply.mergeTags)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(!model.canWrite)

                Toggle("Skip cached", isOn: $queue.skipAlreadyAnalyzed)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                Spacer()

                if queue.completedCount > 0 {
                    let count = queue.completedCount
                    Menu("Apply to All Ready (\(count))") {
                        Button("Apply All (Titles + Empty Descriptions + Merge Tags)…") {
                            pendingBulkApply = .applyAll(count: count)
                        }
                        Divider()
                        Button("Apply Titles Only…") {
                            pendingBulkApply = .titlesOnly(count: count)
                        }
                        Button("Fill Empty Descriptions Only…") {
                            pendingBulkApply = .fillEmptyDescriptions(count: count)
                        }
                        Button("Replace All Descriptions…") {
                            pendingBulkApply = .replaceAllDescriptions(count: count)
                        }
                        Button("Merge Suggested Tags…") {
                            pendingBulkApply = .mergeTags(count: count)
                        }
                    }
                    .fixedSize()
                    .disabled(!model.canWrite || queue.isRunning || queue.isBulkApplying)
                }
            }

            // Row 4: Inline filter tabs (O(1) incremental counters) + live status confirmation
            HStack(spacing: 10) {
                Picker("", selection: $filterMode) {
                    Text("All (\(queue.totalCount))").tag(QueueFilter.all)
                    Text("Pending (\(queue.queuedCount + queue.activeCount))").tag(QueueFilter.active)
                    Text("Ready (\(queue.readyCount))").tag(QueueFilter.ready)
                    Text("Applied (\(queue.appliedCount))").tag(QueueFilter.applied)
                    if queue.failedCount > 0 {
                        Text("Failed (\(queue.failedCount))").tag(QueueFilter.failed)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 460)

                Spacer()

                if queue.totalSpentCost > 0 {
                    Text(String(format: "~$%.4f spent", queue.totalSpentCost))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let msg = queue.lastActionMessage {
                    HStack(spacing: 5) {
                        Image(systemName: queue.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(queue.lastActionIsError ? .orange : .green)
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - Empty & List States

    private var emptyState: some View {
        let selectionCount = model.selection.count
        return ContentUnavailableView {
            Label("Streaming AI Vision Queue", systemImage: "sparkles")
        } description: {
            Text("Queue untagged, undescribed, or unanalyzed photos from your library and stream through them continuously with \(model.visionSettings.activeSummaryLabel) — no 25-photo chunks. You can pause anytime or turn on auto-apply to write straight to Flickr as each photo finishes.")
        } actions: {
            HStack(spacing: 10) {
                Button("Queue All Untagged") {
                    Task { await enqueueMatching("is:untagged", autoStart: false) }
                }
                .buttonStyle(.borderedProminent)

                Button("Queue All Unanalyzed") {
                    Task { await enqueueMatching("-is:analyzed", autoStart: false) }
                }

                if selectionCount > 0 {
                    Button("Queue \(selectionCount) Selected") {
                        queue.enqueue(model.selectedPhotos, existingResults: model.visionResults)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var queueList: some View {
        let visibleItems = filteredItems
        return List {
            ForEach(visibleItems) { item in
                AIQueueRow(
                    item: item,
                    result: model.visionResults[item.id],
                    isSelected: model.selection.contains(item.id),
                    canWrite: model.canWrite && !queue.isBulkApplying,
                    onSelect: {
                        model.selection = [item.id]
                    },
                    onOpenLightbox: {
                        model.openLightbox(for: item.id, in: visibleItems.map(\.photo))
                    },
                    onApplyTitle: {
                        Task { await queue.applySingle(photoID: item.id, applyTitle: true, model: model) }
                    },
                    onApplyDescription: {
                        Task { await queue.applySingle(photoID: item.id, applyDescription: true, overwriteDescription: true, model: model) }
                    },
                    onMergeTags: {
                        Task { await queue.applySingle(photoID: item.id, mergeTags: true, model: model) }
                    },
                    onApplyAll: {
                        Task {
                            await queue.applySingle(
                                photoID: item.id,
                                applyTitle: true,
                                applyDescription: true,
                                overwriteDescription: false,
                                mergeTags: true,
                                model: model
                            )
                        }
                    },
                    onRemove: {
                        queue.removeItem(id: item.id)
                    }
                )
            }
        }
        .listStyle(.inset)
    }

    private func enqueueMatching(_ token: String, autoStart: Bool = false) async {
        isEnqueueing = true
        defer { isEnqueueing = false }

        let matching = await model.photosInScope(activeSourceForEnqueue, extraToken: token)
        if matching.isEmpty {
            queue.setActionStatus("No photos matched in \(scopeChoice == .library ? "your library" : model.title(for: model.lastLibrarySource)).", isError: false)
            return
        }
        let added = queue.enqueue(matching, existingResults: model.visionResults)
        if added == 0 {
            queue.setActionStatus("All \(matching.count.formatted()) matching photos are already in the queue.", isError: false)
        }
        if autoStart {
            queue.start(using: model)
        }
    }
}

// MARK: - Queue Row

private struct AIQueueRow: View {
    let item: VisionQueueItem
    let result: VisionResult?
    let isSelected: Bool
    let canWrite: Bool
    let onSelect: () -> Void
    let onOpenLightbox: () -> Void
    let onApplyTitle: () -> Void
    let onApplyDescription: () -> Void
    let onMergeTags: () -> Void
    let onApplyAll: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RemoteImage(url: item.photo.url(size: .thumbnail), maxPixelSize: 320)
                .frame(width: 68, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isSelected ? Color.accentColor : Color.black.opacity(0.08), lineWidth: isSelected ? 2 : 1)
                }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.photo.title.isEmpty ? "Untitled" : item.photo.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)

                    statusBadge

                    Spacer()

                    if let analysis = result?.analysis {
                        quickApplyButtons(analysis)
                    }

                    Button(action: onRemove) {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove from queue")
                }

                if case let .failed(err) = item.status {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let analysis = result?.analysis {
                    if !analysis.summary.isEmpty {
                        Text(analysis.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if !analysis.suggestedTitle.isEmpty {
                        Text("Suggested title: \(analysis.suggestedTitle)")
                            .font(.caption)
                    }
                    if !analysis.suggestedTags.isEmpty {
                        TagCloud(tags: analysis.suggestedTags, existing: Set(item.photo.tags))
                    }
                    if !analysis.notes.isEmpty {
                        Label(analysis.notes, systemImage: "exclamationmark.circle")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else if case .analyzing = item.status {
                    Text("Analyzing photograph…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Waiting in queue")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .simultaneousGesture(TapGesture(count: 2).onEnded { onOpenLightbox() })
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch item.status {
        case .queued:
            Label("Queued", systemImage: "clock")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .analyzing:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Analyzing")
            }
            .font(.caption2)
            .foregroundStyle(Color.accentColor)
        case .ready:
            Label("Ready", systemImage: "sparkles")
                .font(.caption2)
                .foregroundStyle(Color.accentColor)
        case let .applying(msg):
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(msg)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        case let .applied(summary):
            Label(summary.isEmpty ? "Applied" : "Applied: \(summary)", systemImage: "checkmark.circle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.green)
        case .failed:
            Label("Failed", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func quickApplyButtons(_ analysis: VisionAnalysis) -> some View {
        let isBusy: Bool = {
            if case .applying = item.status { return true }
            if case .analyzing = item.status { return true }
            return false
        }()

        HStack(spacing: 4) {
            if !analysis.suggestedTitle.isEmpty && !item.appliedTitle {
                Button("Title", action: onApplyTitle)
                    .controlSize(.mini)
                    .disabled(!canWrite || isBusy)
            }
            if !analysis.summary.isEmpty && !item.appliedDescription {
                Button("Desc", action: onApplyDescription)
                    .controlSize(.mini)
                    .disabled(!canWrite || isBusy)
            }
            if !analysis.suggestedTags.isEmpty && !item.appliedTags {
                Button("Tags", action: onMergeTags)
                    .controlSize(.mini)
                    .disabled(!canWrite || isBusy)
            }
            if (!item.appliedTitle || !item.appliedDescription || !item.appliedTags) {
                Button("Apply All", action: onApplyAll)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(!canWrite || isBusy)
            }
        }
    }
}
