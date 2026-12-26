import AppKit
import FlickrKit
import SwiftUI

/// Global Tag Manager & Taxonomy Cleanup workspace backed by SQLite `tagCounts`.
///
/// Supports searching/sorting every tag, automatically surfacing formatting/plural/typo variants,
/// live affected-photo previews, and one-click global Rename, Merge, and Delete.
struct TagManagerView: View {
    @Environment(AppModel.self) private var model

    enum ViewMode: String, CaseIterable, Identifiable {
        case all = "All Tags"
        case variants = "Near-Duplicates"
        case singleUse = "Single-Use"
        var id: String { rawValue }
    }

    enum TagSort: String, CaseIterable, Identifiable {
        case mostUsed = "Most used"
        case leastUsed = "Least used"
        case alphaAsc = "Name (A–Z)"
        case alphaDesc = "Name (Z–A)"
        var id: String { rawValue }
    }

    private struct PendingMutation: Identifiable {
        enum Action {
            case merge(sources: [String], canonical: String)
            case delete(tags: [String])
        }
        let id = UUID()
        let action: Action
        let affectedCount: Int
    }

    private static let maxDisplayedPreviewPhotos = 80
    private static let maxDisplayedTagChips = 30

    @State private var mode: ViewMode = .all
    @State private var sort: TagSort = .mostUsed
    @State private var searchQuery = ""
    @State private var selectedTags: Set<String> = []
    @State private var canonicalInput = ""
    @State private var previewPhotos: [Photo] = []
    /// Every photo carrying a selected tag; `previewPhotos` is only the part drawn on screen.
    @State private var affectedPhotos: [Photo] = []
    @State private var previewAffectedCount = 0
    @State private var previewCountIsExact = true
    @State private var isLoadingPreview = false
    @State private var pendingMutation: PendingMutation?
    @State private var isPreparingConfirmation = false

    // Cached derived indices (eliminating O(R*V) body rebuilds & per-keystroke planning)
    @State private var variantGroups: [TagVariantGroup] = []
    @State private var activeVariantGroups: [TagVariantGroup] = []
    @State private var filteredVariantGroups: [TagVariantGroup] = []
    @State private var variantLookup: [String: TagVariantGroup] = [:]
    @State private var singleUseCount = 0
    @State private var tagCountsByName: [String: TagCount] = [:]
    @State private var tagCountsByNormalizedName: [String: TagCount] = [:]
    @State private var displayedTags: [TagCount] = []

    // Debounced merge plan preview state
    @State private var mergePreviewCount = 0
    @State private var isComputingMergePreview = false

    // Tracked cancellable tasks
    @State private var filterTask: Task<Void, Never>?
    @State private var previewLoadTask: Task<Void, Never>?
    @State private var previewToken = UUID()
    @State private var mergePlanTask: Task<Void, Never>?
    @State private var mergePlanToken = UUID()
    @State private var confirmationTask: Task<Void, Never>?

    private var orderedSelectedTagCounts: [TagCount] {
        selectedTags
            .compactMap { tagCountsByName[$0] }
            .sorted { $0.count == $1.count ? $0.tag < $1.tag : $0.count > $1.count }
    }

    private var isMutationBusy: Bool {
        isLoadingPreview || isPreparingConfirmation || model.activity.busyMessage != nil
    }

    private var affectedCountBadgeText: String {
        if previewCountIsExact {
            return "\(previewAffectedCount.formatted())"
        }
        return "\(previewAffectedCount.formatted())+"
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()

            if model.tagCounts.isEmpty {
                emptyLibraryState
            } else if mode == .variants {
                variantsWorkspace
            } else {
                tagListSplitWorkspace
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            rebuildTagCountCaches()
            rebuildVariantCaches()
            scheduleDisplayRefresh(debounce: false)
        }
        .task(id: model.tagCounts) {
            rebuildTagCountCaches()
            scheduleDisplayRefresh(debounce: false)
            await recomputeVariantGroups()
            guard !Task.isCancelled else { return }
            // Remove any selected tags that no longer exist after a merge/delete
            let valid = Set(model.tagCounts.map(\.tag))
            let pruned = selectedTags.intersection(valid)
            if pruned != selectedTags {
                selectedTags = pruned
            } else {
                startPreviewLoad()
            }
        }
        .onChange(of: model.dismissedTagVariantGroupIDs) {
            rebuildVariantCaches()
            scheduleDisplayRefresh(debounce: false)
        }
        .onChange(of: mode) {
            scheduleDisplayRefresh(debounce: false)
        }
        .onChange(of: sort) {
            scheduleDisplayRefresh(debounce: false)
        }
        .onChange(of: searchQuery) {
            scheduleDisplayRefresh(debounce: true)
        }
        .onChange(of: selectedTags) {
            confirmationTask?.cancel()
            confirmationTask = nil
            isPreparingConfirmation = false
            pendingMutation = nil
            mergePlanTask?.cancel()
            mergePlanTask = nil
            mergePreviewCount = 0
            previewPhotos = []
            affectedPhotos = []
            previewAffectedCount = 0
            previewCountIsExact = true
            syncDefaultCanonical()
            startPreviewLoad()
        }
        .onChange(of: canonicalInput) {
            scheduleMergePlanPreview(debounce: true)
        }
        .onDisappear {
            filterTask?.cancel()
            filterTask = nil
            previewLoadTask?.cancel()
            previewLoadTask = nil
            mergePlanTask?.cancel()
            mergePlanTask = nil
            confirmationTask?.cancel()
            confirmationTask = nil
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(
                get: { pendingMutation != nil },
                set: { if !$0 { pendingMutation = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let mutation = pendingMutation {
                switch mutation.action {
                case let .merge(sources, canonical):
                    Button(sources.count == 1 ? "Rename Tag" : "Merge \(sources.count) Tags") {
                        pendingMutation = nil
                        Task {
                            await model.globalMergeTags(sources: sources, into: canonical)
                            selectedTags = [canonical]
                        }
                    }
                case let .delete(tags):
                    Button("Delete Tag\(tags.count == 1 ? "" : "s") Globally", role: .destructive) {
                        pendingMutation = nil
                        Task {
                            await model.globalDeleteTags(tags)
                            selectedTags.subtract(tags)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingMutation = nil }
        } message: {
            Text(confirmationMessage)
        }
    }

    private var confirmationTitle: String {
        guard let mutation = pendingMutation else { return "Confirm tag change?" }
        switch mutation.action {
        case let .merge(sources, canonical):
            if sources.count == 1 {
                return "Rename \u{201C}\(sources[0])\u{201D} to \u{201C}\(canonical)\u{201D}?"
            }
            return "Merge \(sources.count) tags into \u{201C}\(canonical)\u{201D}?"
        case let .delete(tags):
            return tags.count == 1
                ? "Delete tag \u{201C}\(tags[0])\u{201D} globally?"
                : "Delete \(tags.count) tags globally?"
        }
    }

    private var confirmationMessage: String {
        guard let mutation = pendingMutation else { return "" }
        let n = mutation.affectedCount
        switch mutation.action {
        case let .merge(sources, canonical):
            let existing = tagCountsByName[canonical] ?? tagCountsByNormalizedName[BulkMetadata.normalizedTag(canonical)]
            let joins = sources.count == 1 && existing.map {
                BulkMetadata.normalizedTag($0.tag) != BulkMetadata.normalizedTag(sources[0])
            } == true
            let warning = joins ? " \u{201C}\(canonical)\u{201D} is in use already, so the two become one tag and can\u{2019}t be told apart later." : ""
            return "Updates \(n.formatted()) photo\(n == 1 ? "" : "s") on Flickr and in your local SQLite index (replacing \(sources.joined(separator: ", ")) with \u{201C}\(canonical)\u{201D} without creating duplicate tags).\(warning)"
        case .delete:
            return "Removes the selected tag(s) from \(n.formatted()) photo\(n == 1 ? "" : "s") on Flickr and in your local SQLite index. Photos themselves are not deleted."
        }
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                modePill(.all, count: model.tagCounts.count, tint: .accentColor)
                modePill(.variants, count: activeVariantGroups.count, tint: .orange)
                modePill(.singleUse, count: singleUseCount, tint: .secondary)
            }

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Filter tags…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill").accessibilityLabel("Clear tag filter")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
            .frame(maxWidth: 240)

            Spacer()

            if mode != .variants {
                Picker("Sort", selection: $sort) {
                    ForEach(TagSort.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 130)
            } else if !model.dismissedTagVariantGroupIDs.isEmpty {
                Button("Reset Dismissed (\(model.dismissedTagVariantGroupIDs.count))") {
                    model.dismissedTagVariantGroupIDs.removeAll()
                }
                .buttonStyle(.link)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func modePill(_ target: ViewMode, count: Int, tint: Color) -> some View {
        let active = mode == target
        return Button {
            mode = target
        } label: {
            HStack(spacing: 4) {
                Text(target.rawValue)
                Text("\(count.formatted())")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(active ? tint : .secondary)
            }
            .font(.callout)
            .foregroundStyle(active ? tint : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(
                active ? tint.opacity(0.15) : Color.secondary.opacity(0.10),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Near-Duplicate Variants Workspace

    private var variantsWorkspace: some View {
        Group {
            if filteredVariantGroups.isEmpty {
                ContentUnavailableView(
                    activeVariantGroups.isEmpty ? "No Tag Variants Found" : "No Matching Variant Groups",
                    systemImage: "checkmark.seal",
                    description: Text(activeVariantGroups.isEmpty
                        ? "No spacing, hyphen, singular/plural, or near-spelling duplicate tags were detected."
                        : "Try clearing the search filter above.")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        Text("Detected \(filteredVariantGroups.count) group\(filteredVariantGroups.count == 1 ? "" : "s") of near-duplicate tags. Pick a canonical tag and merge in one click.")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        ForEach(filteredVariantGroups) { group in
                            TagVariantCard(
                                group: group,
                                canWrite: model.canWrite && !isMutationBusy,
                                onMerge: { canonical in
                                    let sources = group.tags.map(\.tag)
                                    requestMerge(sources: sources, canonical: canonical)
                                },
                                onInspectTag: { tag in
                                    mode = .all
                                    selectedTags = [tag]
                                },
                                onDismiss: {
                                    model.dismissedTagVariantGroupIDs.insert(group.id)
                                }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    // MARK: - All Tags / Single-Use Split Workspace

    private var tagListSplitWorkspace: some View {
        HSplitView {
            // Left: multi-selectable tag table
            List(displayedTags, id: \.tag, selection: $selectedTags) { item in
                HStack(spacing: 8) {
                    Text(item.tag)
                        .lineLimit(1)
                    if let variant = variantLookup[item.tag.lowercased()] {
                        Text(variant.kind.label)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("\(item.count.formatted())")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .tag(item.tag)
                .contextMenu {
                    Button("View Photos in Grid") {
                        model.openTagInGrid(item.tag)
                    }
                    Button("Select for Rename / Merge") {
                        selectedTags = [item.tag]
                    }
                    if let variant = variantLookup[item.tag.lowercased()] {
                        Button("Select All \(variant.tags.count) Variants") {
                            selectedTags = Set(variant.tags.map(\.tag))
                        }
                    }
                    Divider()
                    Button("Delete Tag Globally…", role: .destructive) {
                        requestDelete(tags: [item.tag])
                    }
                    .disabled(!model.canWrite || isMutationBusy)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .frame(minWidth: 260, idealWidth: 320, maxWidth: 440)

            // Right: Live action & preview panel
            tagActionDetailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var tagActionDetailPane: some View {
        let selectedItems = orderedSelectedTagCounts
        if selectedItems.isEmpty {
            ContentUnavailableView(
                "Select One or More Tags",
                systemImage: "tag",
                description: Text("Pick a tag to rename or delete it globally, or ⌘-click multiple tags to merge them into one canonical tag.")
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Header
                    HStack(alignment: .firstTextBaseline) {
                        if selectedItems.count == 1, let only = selectedItems.first {
                            Text(only.tag)
                                .font(.title2.bold())
                            Text("\(only.count.formatted()) photo\(only.count == 1 ? "" : "s")")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                model.openTagInGrid(only.tag)
                            } label: {
                                Label("View in Grid", systemImage: "square.grid.2x2")
                            }
                            .controlSize(.small)
                        } else {
                            Text("\(selectedItems.count) Tags Selected")
                                .font(.title2.bold())
                            Text("\(affectedCountBadgeText) affected photo\(previewAffectedCount == 1 && previewCountIsExact ? "" : "s")")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear Selection") {
                                selectedTags = []
                            }
                            .controlSize(.small)
                        }
                    }

                    // Selected tag chips (multi-select, capped for smooth FlowLayout)
                    if selectedItems.count > 1 {
                        let visibleChips = Array(selectedItems.prefix(Self.maxDisplayedTagChips))
                        let overflowCount = max(0, selectedItems.count - visibleChips.count)
                        FlowLayout(spacing: 6) {
                            ForEach(visibleChips) { item in
                                HStack(spacing: 4) {
                                    Text(item.tag)
                                    Text("\(item.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Button {
                                        selectedTags.remove(item.tag)
                                    } label: {
                                        Image(systemName: "xmark").accessibilityLabel("Deselect \(item.tag)")
                                            .font(.system(size: 8, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Deselect \(item.tag)")
                                }
                                .font(.callout)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                            }
                            if overflowCount > 0 {
                                Text("+\(overflowCount.formatted()) more")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.secondary.opacity(0.12), in: Capsule())
                            }
                        }
                    }

                    // Related variants alert (when 1 tag is selected and belongs to a variant group)
                    if selectedItems.count == 1,
                       let only = selectedItems.first,
                       let variant = variantLookup[only.tag.lowercased()] {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("Near-Duplicate Variants Detected", systemImage: "exclamationmark.triangle.fill")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button("Select All \(variant.tags.count) to Merge") {
                                    selectedTags = Set(variant.tags.map(\.tag))
                                    canonicalInput = variant.suggestedCanonical
                                }
                                .controlSize(.small)
                            }
                            Text(variant.reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            FlowLayout(spacing: 6) {
                                ForEach(variant.tags) { item in
                                    Button {
                                        selectedTags.insert(item.tag)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(item.tag)
                                            Text("\(item.count)")
                                                .foregroundStyle(.secondary)
                                        }
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.3)))
                    }

                    // Rename / Merge Form
                    renameOrMergeCard(selectedItems: selectedItems)

                    // Live Affected Photos Preview
                    affectedPhotosPreviewSection

                    // Global Delete Section
                    deleteCard(selectedItems: selectedItems)
                }
                .padding(20)
            }
        }
    }

    private func renameOrMergeCard(selectedItems: [TagCount]) -> some View {
        let sources = selectedItems.map(\.tag)
        let trimmedTarget = canonicalInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSingle = sources.count == 1
        let existingTarget = tagCountsByName[trimmedTarget]
            ?? tagCountsByNormalizedName[BulkMetadata.normalizedTag(trimmedTarget)]
        let isNoOpSingle = isSingle && !trimmedTarget.isEmpty && sources[0] == trimmedTarget
        let visibleCanonicalChoices = Array(selectedItems.prefix(Self.maxDisplayedTagChips))
        let canonicalOverflow = max(0, selectedItems.count - visibleCanonicalChoices.count)

        return VStack(alignment: .leading, spacing: 10) {
            Text(isSingle ? "Rename or Merge Tag" : "Merge \(sources.count) Tags into One")
                .font(.headline)

            if selectedItems.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pick canonical tag (or type a new one):")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    FlowLayout(spacing: 6) {
                        ForEach(visibleCanonicalChoices) { item in
                            let chosen = canonicalInput == item.tag
                            Button {
                                canonicalInput = item.tag
                            } label: {
                                HStack(spacing: 4) {
                                    Text(item.tag)
                                    Text("\(item.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    chosen ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(chosen ? Color.accentColor : Color.clear, lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        if canonicalOverflow > 0 {
                            Text("+\(canonicalOverflow.formatted()) more")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Canonical tag name", text: $canonicalInput)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!model.canWrite || isMutationBusy)

                Button(isSingle ? "Rename…" : "Merge…") {
                    requestMerge(sources: sources, canonical: trimmedTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    !model.canWrite
                        || isMutationBusy
                        || trimmedTarget.isEmpty
                        || isNoOpSingle
                        || (!isComputingMergePreview && mergePreviewCount == 0 && previewAffectedCount > 0)
                )
            }

            if !model.canWrite {
                Text("Reconnect with write access in Settings to rename or merge tags on Flickr.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !trimmedTarget.isEmpty {
                if isComputingMergePreview || isLoadingPreview {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Calculating affected photos…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if isNoOpSingle || mergePreviewCount == 0 {
                    Text("No changes needed — enter a different target tag name.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let mergeNote: String = {
                        if isSingle, let existingTarget, BulkMetadata.normalizedTag(existingTarget.tag) != BulkMetadata.normalizedTag(sources[0]) {
                            return " (will merge into existing tag \u{201C}\(existingTarget.tag)\u{201D} with \(existingTarget.count) photos)"
                        }
                        return ""
                    }()
                    Text("Preview: \(mergePreviewCount.formatted()) photo\(mergePreviewCount == 1 ? "" : "s") will be updated\(mergeNote).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }

    private var affectedPhotosPreviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Affected Photos (\(affectedCountBadgeText))")
                    .font(.headline)
                if isLoadingPreview {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                if !previewPhotos.isEmpty {
                    let showingNote = previewAffectedCount > previewPhotos.count
                        ? "Showing first \(previewPhotos.count) · "
                        : ""
                    Text("\(showingNote)Click any photo to inspect · double-click for Lightbox")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if previewPhotos.isEmpty && !isLoadingPreview {
                Text("No indexed photos carry the selected tag(s).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 8) {
                        ForEach(previewPhotos) { photo in
                            VStack(spacing: 4) {
                                RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 160)
                                    .frame(width: 80, height: 80)
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(
                                                model.selection.contains(photo.id) ? Color.accentColor : Color.primary.opacity(0.08),
                                                lineWidth: model.selection.contains(photo.id) ? 2.5 : 1
                                            )
                                    )
                                Text(photo.title.isEmpty ? "Untitled" : photo.title)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .frame(width: 80)
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.selection = [photo.id]
                            }
                            .simultaneousGesture(
                                TapGesture(count: 2).onEnded {
                                    model.openLightbox(for: photo.id, in: previewPhotos)
                                }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 106)
            }
        }
    }

    private func deleteCard(selectedItems: [TagCount]) -> some View {
        let tags = selectedItems.map(\.tag)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Remove Globally")
                    .font(.callout.weight(.semibold))
                Text("Strips \(tags.count == 1 ? "\u{201C}\(tags[0])\u{201D}" : "these \(tags.count) tags") from \(affectedCountBadgeText) photo\(previewAffectedCount == 1 && previewCountIsExact ? "" : "s") without deleting any photos.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(role: .destructive) {
                requestDelete(tags: tags)
            } label: {
                Label(tags.count == 1 ? "Delete Tag…" : "Delete \(tags.count) Tags…", systemImage: "trash")
            }
            .disabled(!model.canWrite || isMutationBusy || previewAffectedCount == 0)
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }

    private var emptyLibraryState: some View {
        ContentUnavailableView(
            "No Tags Indexed Yet",
            systemImage: "tag",
            description: Text("Sync your local library index to browse, merge, rename, and clean up tags across your account.")
        )
    }

    // MARK: - Helpers

    private func rebuildTagCountCaches() {
        var singles = 0
        var byName: [String: TagCount] = [:]
        byName.reserveCapacity(model.tagCounts.count)
        var byNormalizedName: [String: TagCount] = [:]
        byNormalizedName.reserveCapacity(model.tagCounts.count)
        for item in model.tagCounts {
            if item.count == 1 { singles += 1 }
            byName[item.tag] = item
            byNormalizedName[BulkMetadata.normalizedTag(item.tag)] = item
        }
        singleUseCount = singles
        tagCountsByName = byName
        tagCountsByNormalizedName = byNormalizedName
    }

    private func rebuildVariantCaches() {
        let dismissed = model.dismissedTagVariantGroupIDs
        let active = variantGroups.filter { !dismissed.contains($0.id) }
        var lookup: [String: TagVariantGroup] = [:]
        lookup.reserveCapacity(active.count * 2)
        for group in active {
            for item in group.tags {
                lookup[item.tag.lowercased()] = group
            }
        }
        activeVariantGroups = active
        variantLookup = lookup
    }

    private func scheduleDisplayRefresh(debounce: Bool) {
        filterTask?.cancel()
        let allCounts = model.tagCounts
        let activeGroups = activeVariantGroups
        let currentMode = mode
        let currentSort = sort
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        filterTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }

            let computed = await Task.detached(priority: .userInitiated) { () -> ([TagCount], [TagVariantGroup]) in
                let filteredGroups: [TagVariantGroup]
                if query.isEmpty {
                    filteredGroups = activeGroups
                } else {
                    filteredGroups = activeGroups.filter { group in
                        group.tags.contains { $0.tag.lowercased().contains(query) }
                            || group.suggestedCanonical.lowercased().contains(query)
                    }
                }

                var list: [TagCount]
                if currentMode == .singleUse {
                    list = allCounts.filter { $0.count == 1 }
                } else {
                    list = allCounts
                }
                if !query.isEmpty {
                    list = list.filter { $0.tag.lowercased().contains(query) }
                }

                switch currentSort {
                case .mostUsed:
                    list.sort { $0.count == $1.count ? $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending : $0.count > $1.count }
                case .leastUsed:
                    list.sort { $0.count == $1.count ? $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending : $0.count < $1.count }
                case .alphaAsc:
                    list.sort { $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending }
                case .alphaDesc:
                    list.sort { $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedDescending }
                }
                return (list, filteredGroups)
            }.value

            guard !Task.isCancelled else { return }
            displayedTags = computed.0
            filteredVariantGroups = computed.1
        }
    }

    private func recomputeVariantGroups() async {
        let counts = model.tagCounts
        let computed = await Task.detached(priority: .userInitiated) {
            TagTaxonomy.findVariantGroups(in: counts)
        }.value
        guard !Task.isCancelled else { return }
        variantGroups = computed
        rebuildVariantCaches()
        scheduleDisplayRefresh(debounce: false)
    }

    private func syncDefaultCanonical() {
        let items = orderedSelectedTagCounts
        if let first = items.first {
            canonicalInput = first.tag
        } else {
            canonicalInput = ""
        }
    }

    private func startPreviewLoad() {
        previewLoadTask?.cancel()
        let token = UUID()
        previewToken = token
        let tags = Array(selectedTags)
        guard !tags.isEmpty else {
            previewPhotos = []
            affectedPhotos = []
            previewAffectedCount = 0
            previewCountIsExact = true
            isLoadingPreview = false
            mergePreviewCount = 0
            return
        }

        isLoadingPreview = true
        previewLoadTask = Task {
            let matched = await model.photosWithAnyTag(tags)
            guard !Task.isCancelled, previewToken == token else { return }
            previewAffectedCount = matched.count
            previewCountIsExact = true
            affectedPhotos = matched
            previewPhotos = Array(matched.prefix(Self.maxDisplayedPreviewPhotos))
            isLoadingPreview = false
            scheduleMergePlanPreview(debounce: false)
        }
    }

    private func scheduleMergePlanPreview(debounce: Bool) {
        mergePlanTask?.cancel()
        let token = UUID()
        mergePlanToken = token
        let sources = orderedSelectedTagCounts.map(\.tag)
        let target = canonicalInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let photos = affectedPhotos

        guard !sources.isEmpty, !target.isEmpty, !photos.isEmpty else {
            isComputingMergePreview = false
            mergePreviewCount = 0
            return
        }

        isComputingMergePreview = true
        mergePlanTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled, mergePlanToken == token else { return }
            }
            let count = await Task.detached(priority: .userInitiated) {
                TagTaxonomy.planMerge(sourceTags: sources, into: target, photos: photos).count
            }.value
            guard !Task.isCancelled, mergePlanToken == token else { return }
            mergePreviewCount = count
            isComputingMergePreview = false
        }
    }

    private func requestMerge(sources: [String], canonical: String) {
        let trimmed = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sources.isEmpty, !trimmed.isEmpty, !isMutationBusy else { return }

        confirmationTask?.cancel()
        isPreparingConfirmation = true
        confirmationTask = Task {
            defer { isPreparingConfirmation = false }
            let affected = await model.photosWithAnyTag(sources)
            guard !Task.isCancelled else { return }
            let exactCount = await Task.detached(priority: .userInitiated) {
                TagTaxonomy.planMerge(sourceTags: sources, into: trimmed, photos: affected).count
            }.value
            guard !Task.isCancelled, exactCount > 0 else { return }
            pendingMutation = PendingMutation(
                action: .merge(sources: sources, canonical: trimmed),
                affectedCount: exactCount
            )
        }
    }

    private func requestDelete(tags: [String]) {
        guard !tags.isEmpty, !isMutationBusy else { return }
        confirmationTask?.cancel()
        isPreparingConfirmation = true
        confirmationTask = Task {
            defer { isPreparingConfirmation = false }
            let affected = await model.photosWithAnyTag(tags)
            guard !Task.isCancelled, !affected.isEmpty else { return }
            pendingMutation = PendingMutation(
                action: .delete(tags: tags),
                affectedCount: affected.count
            )
        }
    }
}

// MARK: - Variant Card

private struct TagVariantCard: View {
    let group: TagVariantGroup
    let canWrite: Bool
    let onMerge: (String) -> Void
    let onInspectTag: (String) -> Void
    let onDismiss: () -> Void

    @State private var chosenCanonical = ""

    private var trimmedCanonical: String {
        chosenCanonical.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var nonCanonicalTags: [TagCount] {
        group.tags.filter { $0.tag != trimmedCanonical }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(group.kind.label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15), in: Capsule())

                Text(group.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Dismiss") { onDismiss() }
                    .buttonStyle(.link)
                    .controlSize(.small)
            }

            FlowLayout(spacing: 6) {
                ForEach(group.tags) { item in
                    let isCanonical = item.tag == trimmedCanonical
                    Button {
                        chosenCanonical = item.tag
                    } label: {
                        HStack(spacing: 4) {
                            if isCanonical {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                            Text(item.tag)
                                .fontWeight(isCanonical ? .semibold : .regular)
                            Text("\(item.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            isCanonical ? Color.green.opacity(0.16) : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(isCanonical ? Color.green.opacity(0.7) : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Inspect Tag") { onInspectTag(item.tag) }
                    }
                }
            }

            HStack(spacing: 8) {
                Text("Merge into:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Canonical tag", text: $chosenCanonical)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: 240)
                    .disabled(!canWrite)

                if !nonCanonicalTags.isEmpty {
                    let countSum = nonCanonicalTags.reduce(0) { $0 + $1.count }
                    Text("\(nonCanonicalTags.count) variant\(nonCanonicalTags.count == 1 ? "" : "s") · ~\(countSum) assignment\(countSum == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Merge Variants…") {
                    onMerge(trimmedCanonical)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canWrite || trimmedCanonical.isEmpty)
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .onAppear {
            if chosenCanonical.isEmpty {
                chosenCanonical = group.suggestedCanonical
            }
        }
    }
}
