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
    @State private var pendingBulkApply: PendingBulkApply?
    @State private var pendingRun: RunRequest?
    @State private var pendingDescription: VisionQueueItem?
    @State private var confirmsReplacingTitles = false

    /// A run to confirm because it costs money, sends photos to a service for the first time, sends private
    /// photos out, or replaces stored results.
    struct RunRequest: Equatable {
        enum Kind { case start, retryFailed, upgrade, redoAll, addToRun }
        let kind: Kind
        let photoIDs: Set<String>
        let settings: VisionSettings
        let message: String
        var engine: String { settings.activeSummaryLabel }
    }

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

    /// The photos are fixed when the dialog opens, so what it says is what happens.
    struct PendingBulkApply: Equatable {
        let action: BulkApplyAction
        let photoIDs: Set<String>
    }

    enum BulkApplyAction: Equatable {
        case applyAll, titlesOnly, fillEmptyDescriptions, replaceAllDescriptions, mergeTags

        func dialogTitle(count: Int) -> String {
            let photos = "\(count.formatted()) photo\(count == 1 ? "" : "s")"
            return switch self {
            case .applyAll: "Apply AI titles, empty descriptions, and tags to \(photos)?"
            case .titlesOnly: "Overwrite titles on up to \(photos)?"
            case .fillEmptyDescriptions: "Fill empty descriptions on up to \(photos)?"
            case .replaceAllDescriptions: "Replace existing descriptions on up to \(photos)?"
            case .mergeTags: "Merge AI tags into up to \(photos)?"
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

    private var staleCount: Int {
        queue.staleModelCount(
            currentModelID: model.visionSettings.activeModelID,
            existingResults: model.visionResults
        )
    }

    /// Starts the run, or asks first when there's something to know about it.
    private func request(_ kind: RunRequest.Kind) {
        // Photos added to a run get the provider that it started with.
        let settings = kind == .addToRun ? queue.runSettings ?? model.visionSettings : model.visionSettings
        let photos: [VisionQueueItem]
        switch kind {
        case .start:
            photos = queue.items.filter { $0.status.isPending }
        case .retryFailed:
            photos = queue.items.filter {
                if case .failed = $0.status { return true }
                return false
            }
        case .upgrade:
            photos = queue.itemsFromOtherModels(
                currentModelID: settings.activeModelID,
                existingResults: model.visionResults
            )
        case .redoAll:
            photos = queue.items.filter { $0.status == .ready }
        case .addToRun:
            photos = queue.items.filter { queue.heldPhotoIDs.contains($0.id) }
        }
        let replacesResults = kind == .upgrade || kind == .redoAll

        var points: [String] = []
        if replacesResults {
            points.append("The analyses stored for these photos will be replaced.")
        }
        if settings.needsPhotoConsent {
            points.append(settings.photoConsentMessage)
        }
        if settings.sendsPhotosOffDevice {
            let privateCount = photos.count { !$0.photo.isPublic }
            if privateCount > 0 {
                points.append("\(privateCount.formatted()) of them \(privateCount == 1 ? "isn't" : "aren't") public on Flickr, and will be sent to \(settings.destinationLabel).")
            }
        }
        let cost = VisionPricing.preflightCost(count: photos.count, settings: settings)
        if cost >= 1 || (replacesResults && cost > 0) {
            points.append("Estimated cost: \(VisionPricing.preflightEstimate(count: photos.count, settings: settings)).")
        }

        if kind == .addToRun {
            let writes = photos.map { $0.autoApplyOverride ?? queue.autoApply }
            var fields: [String] = []
            if writes.contains(where: \.applyTitle) { fields.append("replace their titles") }
            if writes.contains(where: \.fillEmptyDescription) { fields.append("fill empty descriptions") }
            if writes.contains(where: \.mergeTags) { fields.append("add tags") }
            if !fields.isEmpty, model.canWrite {
                points.append("On Flickr, this will \(fields.formatted(.list(type: .and))) as each photo finishes.")
            }
        }

        let run = RunRequest(
            kind: kind,
            photoIDs: Set(photos.map(\.id)),
            settings: settings,
            message: points.joined(separator: "\n\n")
        )
        if points.isEmpty {
            begin(run)
        } else {
            pendingRun = run
        }
    }

    private func begin(_ run: RunRequest) {
        if run.kind == .addToRun {
            queue.addToRun(run.photoIDs)
            return
        }
        guard run.settings.usesSameModel(as: model.visionSettings) else {
            queue.setActionStatus("Your AI settings changed while the question was open. Start again to use them.", isError: false)
            return
        }
        if run.kind == .retryFailed { queue.requeueFailed() }
        if run.kind == .upgrade {
            queue.requeueDifferentModel(
                currentModelID: model.visionSettings.activeModelID,
                existingResults: model.visionResults
            )
        }
        queue.start(using: model, only: run.photoIDs)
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
            pendingBulkApply.map { $0.action.dialogTitle(count: $0.photoIDs.count) } ?? "Apply AI results?",
            isPresented: Binding(
                get: { pendingBulkApply != nil },
                set: { if !$0 { pendingBulkApply = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pending = pendingBulkApply {
                Button(pending.action.confirmButtonLabel, role: pending.action.isDestructive ? .destructive : nil) {
                    pendingBulkApply = nil
                    executeBulkApply(pending)
                }
            }
            Button("Cancel", role: .cancel) { pendingBulkApply = nil }
        } message: {
            if let pending = pendingBulkApply {
                Text(pending.action.dialogMessage)
            }
        }
        .confirmationDialog(
            pendingRun.map {
                "Analyze \($0.photoIDs.count.formatted()) photo\($0.photoIDs.count == 1 ? "" : "s") with \($0.engine)?"
            } ?? "",
            isPresented: Binding(get: { pendingRun != nil }, set: { if !$0 { pendingRun = nil } }),
            titleVisibility: .visible,
            presenting: pendingRun
        ) { run in
            Button(run.settings.needsPhotoConsent ? "Allow and Analyze" : "Analyze") {
                if run.settings.needsPhotoConsent { model.visionSettings.allowPhotos(to: run.settings.provider) }
                begin(run)
            }
            Button("Cancel", role: .cancel) {}
        } message: { run in
            Text(run.message)
        }
        .confirmationDialog(
            "Replace this photo\u{2019}s description?",
            isPresented: Binding(get: { pendingDescription != nil }, set: { if !$0 { pendingDescription = nil } }),
            titleVisibility: .visible,
            presenting: pendingDescription
        ) { item in
            Button("Replace Description", role: .destructive) {
                applyDescription(to: item.id, overwrite: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("The current one will be lost:\n\n\(String(item.photo.description.prefix(300)))")
        }
        .confirmationDialog(
            "Replace titles automatically?",
            isPresented: $confirmsReplacingTitles,
            titleVisibility: .visible
        ) {
            Button("Replace Titles", role: .destructive) { queue.autoApply.applyTitle = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("As each photo finishes, its title on Flickr is replaced with the AI suggestion, including titles you wrote.")
        }
    }

    private func applyDescription(to photoID: String, overwrite: Bool) {
        Task {
            await queue.applySingle(
                photoID: photoID,
                applyDescription: true,
                overwriteDescription: overwrite,
                model: model
            )
        }
    }

    private func askToApply(_ action: BulkApplyAction) {
        pendingBulkApply = PendingBulkApply(action: action, photoIDs: queue.applicablePhotoIDs)
    }

    private func executeBulkApply(_ pending: PendingBulkApply) {
        let photoIDs = pending.photoIDs
        Task {
            switch pending.action {
            case .applyAll:
                await queue.applyBulkToReady(
                    photoIDs,
                    applyTitle: true,
                    applyDescription: true,
                    overwriteDescription: false,
                    mergeTags: true,
                    model: model
                )
            case .titlesOnly:
                await queue.applyBulkToReady(photoIDs, applyTitle: true, model: model)
            case .fillEmptyDescriptions:
                await queue.applyBulkToReady(photoIDs, applyDescription: true, overwriteDescription: false, model: model)
            case .replaceAllDescriptions:
                await queue.applyBulkToReady(photoIDs, applyDescription: true, overwriteDescription: true, model: model)
            case .mergeTags:
                await queue.applyBulkToReady(photoIDs, mergeTags: true, model: model)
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

                if let runSettings = queue.runSettings {
                    // What this run uses, even if Settings has changed since it started.
                    Text(runSettings.activeSummaryLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("Changes in Settings apply to the next run")
                } else {
                    Picker("Engine", selection: $model.visionSettings.provider) {
                        ForEach(model.visionProviderChoices) { provider in
                            Text(provider.shortLabel).tag(provider)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 170)
                }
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

                    if !queue.heldPhotoIDs.isEmpty {
                        Button("Add \(queue.heldPhotoIDs.count.formatted()) to This Run") { request(.addToRun) }
                            .help("These photos weren\u{2019}t part of what you started, so they wait for your OK")
                    }
                } else {
                    Button(
                        queue.queuedCount > 0 ? "Start Queue (\(queue.queuedCount.formatted()))" : "Start Queue",
                        systemImage: "play.fill"
                    ) {
                        request(queue.queuedCount > 0 ? .start : .redoAll)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled((queue.queuedCount == 0 && queue.skipAlreadyAnalyzed) || queue.items.isEmpty || !model.canRunVision || queue.isBulkApplying || isEnqueueing)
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
                        request(.retryFailed)
                    }
                    .controlSize(.small)
                    .disabled(!model.canRunVision)
                }

                if queue.saveFailedCount > 0 && !queue.isBulkApplying {
                    Button("Retry Saves (\(queue.saveFailedCount))") {
                        Task { await queue.retryFailedSaves(model: model) }
                    }
                    .controlSize(.small)
                    .disabled(!model.canWrite)
                    .help("Write the AI results that didn't reach Flickr, without analyzing again")
                }

                if !queue.isRunning && !queue.isBulkApplying {
                    let staleCount = staleCount
                    if staleCount > 0 {
                        Button("Redo \(staleCount.formatted()) with \(model.visionSettings.activeModelID)…") {
                            request(.upgrade)
                        }
                        .controlSize(.small)
                        .disabled(!model.canRunVision)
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

                Toggle("Replace titles", isOn: Binding(
                    get: { queue.autoApply.applyTitle },
                    set: { isOn in
                        if isOn {
                            confirmsReplacingTitles = true
                        } else {
                            queue.autoApply.applyTitle = false
                        }
                    }
                ))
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

                if queue.applicableCount > 0 {
                    Menu("Apply to All Ready (\(queue.applicableCount.formatted()))") {
                        Button("Apply All (Titles + Empty Descriptions + Merge Tags)…") {
                            askToApply(.applyAll)
                        }
                        Divider()
                        Button("Apply Titles Only…") {
                            askToApply(.titlesOnly)
                        }
                        Button("Fill Empty Descriptions Only…") {
                            askToApply(.fillEmptyDescriptions)
                        }
                        Button("Replace All Descriptions…") {
                            askToApply(.replaceAllDescriptions)
                        }
                        Button("Merge Suggested Tags…") {
                            askToApply(.mergeTags)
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
                    if queue.failedCount + queue.saveFailedCount > 0 {
                        Text("Failed (\(queue.failedCount + queue.saveFailedCount))").tag(QueueFilter.failed)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 460)

                Spacer()

                if queue.totalSpentCost > 0 {
                    Text(String(format: "~$%.4f spent", queue.totalSpentCost))
                        .help("Estimated from the requests made since the queue was last cleared")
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
                    Task { await enqueueMatching("is:untagged") }
                }
                .buttonStyle(.borderedProminent)

                Button("Queue All Unanalyzed") {
                    Task { await enqueueMatching("-is:analyzed") }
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
                        if item.photo.description.isEmpty {
                            applyDescription(to: item.id, overwrite: false)
                        } else {
                            pendingDescription = item
                        }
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

    private func enqueueMatching(_ token: String) async {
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
                    .accessibilityLabel("Remove from queue")
                }

                if let err = item.status.failureMessage {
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
        case .saveFailed:
            Label("Not saved", systemImage: "exclamationmark.triangle.fill")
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
                Button(item.photo.description.isEmpty ? "Desc" : "Replace Desc…", action: onApplyDescription)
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
