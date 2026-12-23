import FlickrKit
import SwiftUI

/// Per-photo AI analysis, shown inside the inspector.
struct VisionPanel: View {
    @Environment(AppModel.self) private var model
    let photo: Photo

    @State private var runningPhotoIDs: Set<String> = []
    @State private var excludedTags: Set<String> = []

    private var isRunning: Bool { runningPhotoIDs.contains(photo.id) }
    private var result: VisionResult? { model.visionResults[photo.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("AI Analysis").font(.headline)
                Spacer()
                Button {
                    Task { await run() }
                } label: {
                    if isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(result == nil ? "Analyze" : "Redo")
                    }
                }
                .disabled(isRunning || !model.canRunVision)
            }

            if let unavailable = model.visionUnavailableReason {
                Text(unavailable)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let error = result?.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let analysis = result?.analysis {
                content(analysis)
            } else if !isRunning {
                Text("Not analyzed yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: photo.id) {
            excludedTags = []
        }
    }

    @ViewBuilder
    private func content(_ analysis: VisionAnalysis) -> some View {
        let existingLower = Set(photo.tags.map { $0.lowercased() })
        let selectedNewTags = analysis.suggestedTags.filter { tag in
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
                            Task {
                                await model.saveMeta(
                                    photoID: photo.id,
                                    title: photo.title,
                                    description: analysis.summary
                                )
                            }
                        }
                        .controlSize(.small)
                        .disabled(!model.canWrite || photo.description == analysis.summary)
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
                        Task {
                            await model.saveMeta(
                                photoID: photo.id,
                                title: analysis.suggestedTitle,
                                description: photo.description
                            )
                        }
                    }
                    .controlSize(.small)
                    .disabled(!model.canWrite || photo.title == analysis.suggestedTitle)
                }
            }

            if !analysis.suggestedTags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Suggested tags (click to toggle)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Merge \(selectedNewTags.count)") {
                            let merged = BulkMetadata.updatedTags(
                                existing: photo.tags,
                                adding: selectedNewTags,
                                removing: []
                            ) ?? photo.tags
                            Task { await model.saveTags(photoID: photo.id, tags: merged) }
                        }
                        .controlSize(.small)
                        .disabled(!model.canWrite || selectedNewTags.isEmpty)
                    }

                    FlowLayout(spacing: 4) {
                        ForEach(analysis.suggestedTags, id: \.self) { tag in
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
                let usedModel = result.model.isEmpty ? model.visionSettings.activeModelID : result.model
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

    private func run() async {
        let targetPhoto = photo
        runningPhotoIDs.insert(targetPhoto.id)
        defer { runningPhotoIDs.remove(targetPhoto.id) }
        let outcome = await VisionRunner.analyze(photo: targetPhoto, model: model)
        model.recordVisionResult(outcome)
        if photo.id == targetPhoto.id {
            excludedTags = []
        }
    }
}
