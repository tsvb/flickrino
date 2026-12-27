import FlickrKit
import SwiftUI

/// Per-photo AI analysis, shown inside the inspector.
struct VisionPanel: View {
    @Environment(AppModel.self) private var model
    let photo: Photo

    @State private var analyzeTasks: [String: Task<Void, Never>] = [:]
    /// Stopped, but still waiting for the answer to a request that was already sent.
    @State private var stoppingIDs: Set<String> = []
    @State private var excludedTags: Set<String> = []
    @State private var isApplying = false

    private var isRunning: Bool { analyzeTasks[photo.id] != nil }

    private struct ResultFingerprint: Equatable {
        let model: String
        let error: String?
        let summary: String?
        let suggestedTitle: String?
        let suggestedTags: [String]?
        let quality: String?
        let notes: String?
        let inputTokens: Int
        let outputTokens: Int

        init?(result: VisionResult?) {
            guard let result else { return nil }
            self.model = result.model
            self.error = result.error
            self.summary = result.analysis?.summary
            self.suggestedTitle = result.analysis?.suggestedTitle
            self.suggestedTags = result.analysis?.suggestedTags
            self.quality = result.analysis?.quality
            self.notes = result.analysis?.notes
            self.inputTokens = result.inputTokens
            self.outputTokens = result.outputTokens
        }
    }

    private struct PendingDescription {
        let photo: Photo
        let summary: String
    }

    @State private var pendingDescription: PendingDescription?

    private struct PendingConsent {
        let photo: Photo
        let settings: VisionSettings
    }

    @State private var pendingConsent: PendingConsent?

    var body: some View {
        let currentResult = model.visionResults[photo.id]
        let currentFingerprint = ResultFingerprint(result: currentResult)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("AI Analysis").font(.headline)
                Spacer()
                if isRunning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Button("Stop") {
                            cancelAnalysis(for: photo.id)
                        }
                        .controlSize(.small)
                        .disabled(stoppingIDs.contains(photo.id))
                    }
                } else {
                    Button(currentResult == nil ? "Analyze" : "Redo") {
                        requestAnalysis(for: photo)
                    }
                    .disabled(!model.canRunVision)
                }
            }

            if let unavailable = model.visionUnavailableReason {
                Text(unavailable)
                    .font(currentResult?.analysis == nil ? .callout : .caption)
                    .foregroundStyle(.secondary)
            }

            if let error = currentResult?.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let analysis = currentResult?.analysis {
                VisionPanelAnalysisContent(
                    photo: photo,
                    analysis: analysis,
                    result: currentResult,
                    activeModelID: model.visionSettings.activeModelID,
                    canWrite: model.canWrite,
                    isApplying: isApplying,
                    excludedTags: $excludedTags,
                    onApplyDescription: { summary in
                        if hasDescription {
                            pendingDescription = PendingDescription(photo: photo, summary: summary)
                        } else {
                            Task { await fillDescription(summary) }
                        }
                    },
                    onApplyTitle: { title in
                        Task { await applyTitle(title) }
                    },
                    onMergeTags: { tags in
                        Task { await mergeTags(tags) }
                    }
                )
            } else if !isRunning, model.visionUnavailableReason == nil {
                Text("Not analyzed yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .confirmationDialog(
            "Replace this photo\u{2019}s description?",
            isPresented: Binding(get: { pendingDescription != nil }, set: { if !$0 { pendingDescription = nil } }),
            titleVisibility: .visible,
            presenting: pendingDescription
        ) { pending in
            Button("Replace Description", role: .destructive) {
                Task { await applyDescription(pending.summary, to: pending.photo.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("The current one will be lost:\n\n\(String(pending.photo.description.prefix(300)))")
        }
        .confirmationDialog(
            "Send photos to \(pendingConsent?.settings.destinationLabel ?? "")?",
            isPresented: Binding(get: { pendingConsent != nil }, set: { if !$0 { pendingConsent = nil } }),
            titleVisibility: .visible,
            presenting: pendingConsent
        ) { pending in
            Button("Allow and Analyze") {
                model.visionSettings.allowPhotos(to: pending.settings.provider)
                // Asks again if Settings changed to another service while the question was open.
                requestAnalysis(for: pending.photo)
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.settings.photoConsentMessage)
        }
        .onChange(of: photo.id) {
            excludedTags = []
        }
        .onChange(of: currentFingerprint) {
            excludedTags = []
        }
        .onDisappear {
            for task in analyzeTasks.values {
                task.cancel()
            }
        }
    }

    /// Starts, or asks first if this service has never been allowed to get photos.
    private func requestAnalysis(for targetPhoto: Photo) {
        if model.visionSettings.needsPhotoConsent {
            pendingConsent = PendingConsent(photo: targetPhoto, settings: model.visionSettings)
        } else {
            startAnalysis(for: targetPhoto)
        }
    }

    private func startAnalysis(for targetPhoto: Photo) {
        guard analyzeTasks[targetPhoto.id] == nil else { return }
        let account = model.accountGeneration
        analyzeTasks[targetPhoto.id] = Task {
            defer {
                analyzeTasks.removeValue(forKey: targetPhoto.id)
                stoppingIDs.remove(targetPhoto.id)
            }
            // An answer that arrives after stopping is kept, because it has been paid for.
            let outcome = await VisionRunner.analyze(photo: targetPhoto, model: model)
            guard account == model.accountGeneration, !VisionRunner.isCancellationResult(outcome) else { return }
            if let error = outcome.error, model.visionResults[targetPhoto.id]?.analysis != nil {
                // The earlier analysis stays on screen, so the failure needs its own message.
                model.report("AI analysis failed: \(error)", kind: .failure)
            }
            model.recordVisionResult(outcome)
        }
    }

    private func cancelAnalysis(for photoID: String) {
        stoppingIDs.insert(photoID)
        analyzeTasks[photoID]?.cancel()
    }

    private var hasDescription: Bool {
        !photo.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func fillDescription(_ summary: String) async {
        guard !isApplying, model.canWrite else { return }
        isApplying = true
        defer { isApplying = false }
        await model.fillDescription(summary, for: photo)
    }

    private func applyDescription(_ summary: String, to photoID: String) async {
        guard !isApplying, model.canWrite else { return }
        isApplying = true
        defer { isApplying = false }
        await model.saveMetadataAndTags(photoID: photoID, title: nil, description: summary, tags: nil)
    }

    private func applyTitle(_ suggestedTitle: String) async {
        guard !isApplying, model.canWrite else { return }
        isApplying = true
        defer { isApplying = false }
        await model.saveMetadataAndTags(photoID: photo.id, title: suggestedTitle, description: nil, tags: nil)
    }

    private func mergeTags(_ newTags: [String]) async {
        guard !isApplying, model.canWrite, !newTags.isEmpty else { return }
        isApplying = true
        defer { isApplying = false }
        await model.bulkEditTags(adding: newTags, removing: [], for: [photo])
    }
}

private struct VisionPanelAnalysisContent: View {
    let photo: Photo
    let analysis: VisionAnalysis
    let result: VisionResult?
    let activeModelID: String
    let canWrite: Bool
    let isApplying: Bool
    @Binding var excludedTags: Set<String>
    let onApplyDescription: (String) -> Void
    let onApplyTitle: (String) -> Void
    let onMergeTags: ([String]) -> Void

    private var uniqueSuggestedTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(analysis.suggestedTags.count)
        for tag in analysis.suggestedTags {
            let key = tag.lowercased()
            if seen.insert(key).inserted {
                result.append(tag)
            }
        }
        return result
    }

    var body: some View {
        let existingLower = Set(photo.tags.map { $0.lowercased() })
        let dedupedTags = uniqueSuggestedTags
        let selectedNewTags = dedupedTags.filter { tag in
            let lower = tag.lowercased()
            return !existingLower.contains(lower) && !excludedTags.contains(lower)
        }

        VStack(alignment: .leading, spacing: 10) {
            if !analysis.summary.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Description").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Apply") {
                            onApplyDescription(analysis.summary)
                        }
                        .controlSize(.small)
                        .disabled(!canWrite || isApplying || photo.description == analysis.summary)
                    }
                    Text(analysis.summary)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !analysis.suggestedTitle.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Suggested title").font(.caption).foregroundStyle(.secondary)
                        Text(analysis.suggestedTitle).font(.callout).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Apply") {
                        onApplyTitle(analysis.suggestedTitle)
                    }
                    .controlSize(.small)
                    .disabled(!canWrite || isApplying || photo.title == analysis.suggestedTitle)
                }
            }

            if !dedupedTags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Suggested tags (click to toggle)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Merge \(selectedNewTags.count)") {
                            onMergeTags(selectedNewTags)
                        }
                        .controlSize(.small)
                        .disabled(!canWrite || isApplying || selectedNewTags.isEmpty)
                    }

                    FlowLayout(spacing: 4) {
                        ForEach(dedupedTags, id: \.self) { tag in
                            let lower = tag.lowercased()
                            let isExisting = existingLower.contains(lower)
                            let isExcluded = excludedTags.contains(lower)

                            Button {
                                guard !isExisting else { return }
                                if isExcluded {
                                    excludedTags.remove(lower)
                                } else {
                                    excludedTags.insert(lower)
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    if isExisting {
                                        Image(systemName: "checkmark").font(.system(size: 8))
                                    } else if !isExcluded {
                                        Image(systemName: "plus").font(.system(size: 8))
                                    }
                                    Text(tag)
                                        .strikethrough(isExcluded)
                                }
                                .font(.caption)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    isExisting
                                        ? Color.secondary.opacity(0.16)
                                        : isExcluded
                                            ? Color.secondary.opacity(0.08)
                                            : Color.accentColor.opacity(0.18),
                                    in: Capsule()
                                )
                                .foregroundStyle(
                                    isExisting || isExcluded ? .secondary : .primary
                                )
                            }
                            .buttonStyle(.plain)
                            .help(
                                isExisting
                                    ? "Already on this photo"
                                    : isExcluded ? "Click to include when merging" : "Click to exclude from merge"
                            )
                        }
                    }
                }
            }

            if !analysis.subjects.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Subjects").font(.caption).foregroundStyle(.secondary)
                    Text(analysis.subjects.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !analysis.quality.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Technical read").font(.caption).foregroundStyle(.secondary)
                    Text(analysis.quality).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !analysis.notes.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Notes").font(.caption).foregroundStyle(.secondary)
                    Text(analysis.notes)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let result {
                let usedModel = result.model.isEmpty ? activeModelID : result.model
                let est = VisionPricing.estimate(model: usedModel, input: result.inputTokens, output: result.outputTokens)
                if result.inputTokens > 0 {
                    let suffix = est == usedModel ? "" : " · \(est)"
                    Text("\(usedModel) · \(result.inputTokens.formatted()) in / \(result.outputTokens.formatted()) out\(suffix)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(est)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}
