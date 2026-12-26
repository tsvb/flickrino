import AppKit
import FlickrKit
import SwiftUI

/// Side-by-side review workspace for exact metadata duplicates, Apple Vision visual matches,
/// and near-identical burst sequences.
struct DuplicatesView: View {
    @Environment(AppModel.self) private var model

    enum ScopeChoice: String, CaseIterable, Identifiable {
        case library = "Entire Library"
        case lastView = "Last View"
        case selection = "Selected"
        var id: String { rawValue }
    }

    enum KindFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case exact = "Exact"
        case visual = "Visual"
        case possible = "Possible"
        case bursts = "Bursts"
        var id: String { rawValue }
    }

    private struct GroupCounts: Equatable {
        var all = 0
        var exact = 0
        var visual = 0
        var possible = 0
        var bursts = 0
    }

    @State private var scopeChoice: ScopeChoice = .library
    @State private var kindFilter: KindFilter = .all
    @State private var sensitivity: DuplicateSensitivity = .balanced
    @State private var includeBursts = true
    @State private var scopePhotos: [Photo] = []

    @State private var selectedGroupID: String?
    @State private var chosenKeeperByGroup: [String: String] = [:]
    @State private var mergeTagsIntoKeeper = true
    @State private var mergeAlbumsIntoKeeper = true
    @State private var confirmDeleteGroup: DuplicateGroup?
    @State private var confirmTagGroup: DuplicateGroup?
    @State private var resolvingGroupIDs: Set<String> = []
    @State private var kindCounts = GroupCounts()
    @State private var filteredGroups: [DuplicateGroup] = []

    private var activeGroup: DuplicateGroup? {
        if let id = selectedGroupID, let hit = filteredGroups.first(where: { $0.id == id }) {
            return hit
        }
        return filteredGroups.first
    }

    private var scanOptions: DuplicateFinder.Options {
        DuplicateFinder.Options(
            sensitivity: sensitivity,
            burstWindowSeconds: 5.0,
            includeBursts: includeBursts
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            DuplicateScanProgressBanner(
                activity: model.activity,
                uncomparedCount: model.duplicateScanUncomparedCount,
                areUnreadable: model.areUncomparedPhotosUnreadable
            )
            Divider()

            if filteredGroups.isEmpty {
                emptyState
            } else {
                HSplitView {
                    groupSidebar
                        .frame(minWidth: 230, idealWidth: 270, maxWidth: 340)

                    if let group = activeGroup {
                        comparisonStage(for: group)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(
                            "Pick a Group",
                            systemImage: "square.on.square",
                            description: Text("Select a duplicate or burst group on the left to compare side-by-side.")
                        )
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: scopeChoice) {
            await loadScopeAndQuickScan()
        }
        .onAppear {
            recomputeGroupSummaries()
        }
        .onChange(of: model.lastLibrarySource) { _, source in
            // The album or Smart View being checked was deleted.
            if source == .photostream, scopeChoice == .lastView { scopeChoice = .library }
        }
        .onChange(of: model.duplicateGroups) {
            recomputeGroupSummaries()
        }
        .onChange(of: kindFilter) {
            recomputeGroupSummaries()
        }
        .onChange(of: sensitivity) {
            reclusterWithCachedEmbeddings()
        }
        .onChange(of: includeBursts) {
            reclusterWithCachedEmbeddings()
        }
        .onDisappear {
            releaseInBackground(scopePhotos)
            scopePhotos = []
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(
                get: { confirmDeleteGroup != nil },
                set: { if !$0 { confirmDeleteGroup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let group = confirmDeleteGroup {
                let keeper = resolvedKeeper(in: group)
                let others = group.removable(keeping: keeper.id)
                Button(
                    "Delete \(others.count) \(noun(for: group, count: others.count).capitalized) Permanently",
                    role: .destructive
                ) {
                    confirmDeleteGroup = nil
                    Task {
                        await resolve(group: group, keeper: keeper, others: others, deleteOthers: true, flagTag: nil)
                    }
                }
            }
            Button("Cancel", role: .cancel) { confirmDeleteGroup = nil }
        } message: {
            if let group = confirmDeleteGroup {
                Text(deleteDialogMessage(for: group))
            }
        }
        .confirmationDialog(
            tagDialogTitle,
            isPresented: Binding(
                get: { confirmTagGroup != nil },
                set: { if !$0 { confirmTagGroup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let group = confirmTagGroup {
                let keeper = resolvedKeeper(in: group)
                let others = group.removable(keeping: keeper.id)
                Button("Tag \(others.count) as \(flagTag(for: group))") {
                    confirmTagGroup = nil
                    Task {
                        await resolve(
                            group: group,
                            keeper: keeper,
                            others: others,
                            deleteOthers: false,
                            flagTag: flagTag(for: group)
                        )
                    }
                }
            }
            Button("Cancel", role: .cancel) { confirmTagGroup = nil }
        } message: {
            if let group = confirmTagGroup {
                let othersCount = group.removable(keeping: resolvedKeeper(in: group).id).count
                Text("Adds the '\(flagTag(for: group))' tag to \(othersCount) photos on Flickr"
                     + (mergeTagsIntoKeeper || mergeAlbumsIntoKeeper ? " and copies their tags/albums to the keeper." : "."))
            }
        }
    }

    private var deleteDialogTitle: String {
        guard let group = confirmDeleteGroup else { return "Delete duplicates?" }
        let count = group.removable(keeping: resolvedKeeper(in: group).id).count
        if isPossible(group) {
            return "Keep one and delete \(count) possible duplicate\(count == 1 ? "" : "s") from Flickr?"
        }
        return isBurst(group)
            ? "Keep one photo and delete \(count) different frame\(count == 1 ? "" : "s")?"
            : "Keep best & delete \(count) duplicate\(count == 1 ? "" : "s") from Flickr?"
    }

    private var tagDialogTitle: String {
        guard let group = confirmTagGroup else { return "Tag duplicates?" }
        let count = group.removable(keeping: resolvedKeeper(in: group).id).count
        return "Tag \(count) \(noun(for: group, count: count)) on Flickr?"
    }

    private func deleteDialogMessage(for group: DuplicateGroup) -> String {
        let keeper = resolvedKeeper(in: group)
        let others = group.removable(keeping: keeper.id)
        let keeperName = keeper.title.isEmpty ? "Untitled (\(keeper.id))" : keeper.title
        var parts: [String] = []

        if isBurst(group) {
            parts.append("These are different photos taken moments apart, not copies of one photo.")
        } else if group.match(keeping: keeper.id)?.isVisuallyVerified != true {
            parts.append("These photos were matched by their details, not by how they look, and may be different pictures. Check that they show the same one, or run Visual AI Scan first.")
        }

        let lost = DuplicateFinder.uniqueDetails(in: others, missingFrom: keeper)
        func warn(_ count: Int, _ detail: String) {
            guard count > 0 else { return }
            parts.append("\(count) of the photos to delete \(count == 1 ? "has" : "have") a \(detail) that the kept photo doesn\u{2019}t. It will be lost.")
        }
        warn(lost.titles, "title")
        warn(lost.descriptions, "description")
        warn(lost.locations, "location")

        let merged = [mergeTagsIntoKeeper ? "tags" : nil, mergeAlbumsIntoKeeper ? "albums" : nil].compactMap { $0 }
        parts.append("\u{201C}\(keeperName)\u{201D} will be kept"
            + (merged.isEmpty ? "" : " and get the others\u{2019} \(merged.joined(separator: " and "))")
            + ". The rest will be permanently deleted from Flickr. This cannot be undone.")
        return parts.joined(separator: " ")
    }

    /// Judged for the photo being kept, since another choice can turn copies into mere burst frames.
    private func isBurst(_ group: DuplicateGroup) -> Bool {
        (group.match(keeping: resolvedKeeper(in: group).id)?.kind ?? group.kind) == .burst
    }

    /// Matched by details that different photos can share too.
    private func isPossible(_ group: DuplicateGroup) -> Bool {
        (group.match(keeping: resolvedKeeper(in: group).id)?.kind ?? group.kind) == .possible
    }

    private func noun(for group: DuplicateGroup, count: Int) -> String {
        (isBurst(group) ? "frame" : "duplicate") + (count == 1 ? "" : "s")
    }

    private func flagTag(for group: DuplicateGroup) -> String {
        isBurst(group) ? "burst" : "duplicate"
    }

    // MARK: - Top Control Bar

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("Scope", selection: $scopeChoice) {
                    Text("Entire Library").tag(ScopeChoice.library)
                    if model.lastLibrarySource != .photostream {
                        Text(model.title(for: model.lastLibrarySource)).tag(ScopeChoice.lastView)
                    }
                    if !model.selection.isEmpty {
                        Text("Selected (\(model.selection.count))").tag(ScopeChoice.selection)
                    }
                }
                .labelsHidden()
                .frame(width: 160)
                .controlSize(.small)

                Picker("Sensitivity", selection: $sensitivity) {
                    ForEach(DuplicateSensitivity.allCases) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .controlSize(.small)
                .help("Visual similarity threshold for Apple Vision feature prints")

                Toggle("Include bursts", isOn: $includeBursts)
                    .controlSize(.small)

                Spacer()

                if model.indexStats.embeddingIndexedCount > 0 {
                    Text("\(model.indexStats.embeddingIndexedCount.formatted())/\(model.indexStats.photoCount.formatted()) fingerprinted")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                DuplicateScanActionButton(
                    activity: model.activity,
                    canScan: scopePhotos.count >= 2,
                    onStart: {
                        model.startDuplicateScan(
                            in: scopePhotos,
                            runVisualExtraction: true,
                            options: scanOptions
                        )
                    },
                    onStop: {
                        model.stopDuplicateScan()
                    }
                )
            }

            HStack(spacing: 6) {
                filterPill(.all, count: kindCounts.all)
                filterPill(.exact, count: kindCounts.exact)
                filterPill(.visual, count: kindCounts.visual)
                filterPill(.possible, count: kindCounts.possible)
                filterPill(.bursts, count: kindCounts.bursts)
                Spacer()
                if !model.dismissedDuplicateGroupIDs.isEmpty {
                    Button("Reset Dismissed (\(model.dismissedDuplicateGroupIDs.count))") {
                        model.dismissedDuplicateGroupIDs.removeAll()
                        reclusterWithCachedEmbeddings()
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private func filterPill(_ kind: KindFilter, count: Int) -> some View {
        let active = kindFilter == kind
        return Button {
            kindFilter = kind
        } label: {
            HStack(spacing: 4) {
                Text(kind.rawValue)
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(active ? Color.accentColor : .secondary)
            }
            .font(.callout)
            .foregroundStyle(active ? Color.accentColor : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(
                active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.10),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Left Group List

    private var groupSidebar: some View {
        List(filteredGroups, selection: Binding(
            get: { activeGroup?.id },
            set: { newID in
                selectedGroupID = newID
                if let newID, let grp = filteredGroups.first(where: { $0.id == newID }), let first = grp.photos.first {
                    model.selection = [first.id]
                }
            }
        )) { group in
            HStack(spacing: 10) {
                stackedThumbnail(for: group)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        kindBadge(for: group)
                        Text("\(group.photos.count) photos")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(group.photos.first?.title.isEmpty == false ? group.photos[0].title : "Untitled")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(group.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 3)
            .tag(group.id)
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    private func stackedThumbnail(for group: DuplicateGroup) -> some View {
        ZStack {
            if group.photos.count > 1 {
                RemoteImage(url: group.photos[1].url(size: .thumbnail), maxPixelSize: 120)
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .offset(x: 6, y: -4)
                    .opacity(0.85)
            }
            if let first = group.photos.first {
                RemoteImage(url: first.url(size: .thumbnail), maxPixelSize: 120)
                    .frame(width: 42, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.background, lineWidth: 1.5))
                    .offset(x: -3, y: 2)
            }
        }
        .frame(width: 52, height: 48)
    }

    private func kindBadge(for group: DuplicateGroup, keeping keeperID: String? = nil) -> some View {
        let match = group.match(keeping: keeperID ?? group.recommendedKeeperID)
        let kind = match?.kind ?? group.kind
        let color: Color = {
            switch kind {
            case .exactMetadata: return .red
            case .visualDuplicate: return .orange
            case .possible: return .purple
            case .burst: return .blue
            }
        }()
        let text: String = {
            if let pct = match?.similarityPercent, kind != .exactMetadata {
                return "\(kind.shortLabel) \(pct)%"
            }
            return kind.shortLabel
        }()
        return Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: - Right Side-by-Side Comparison Stage

    private func comparisonStage(for group: DuplicateGroup) -> some View {
        let keeper = resolvedKeeper(in: group)
        let others = group.removable(keeping: keeper.id)
        let removableIDs = Set(others.map(\.id))
        let isBurst = isBurst(group)
        let maxPixels = group.photos.map {
            Int64($0.originalWidth ?? 0) * Int64($0.originalHeight ?? 0)
        }.max() ?? 0
        let maxViews = group.photos.map(\.views).max() ?? 0
        let maxFaves = group.photos.map(\.faves).max() ?? 0
        let isResolving = resolvingGroupIDs.contains(group.id)

        return VStack(spacing: 0) {
            // Stage header
            HStack(spacing: 10) {
                kindBadge(for: group, keeping: keeper.id)
                Text(group.match(keeping: keeper.id)?.reason ?? "Nothing here matches the photo you\u{2019}re keeping")
                    .font(.headline)
                Spacer()
                Button {
                    if let second = others.first {
                        model.openLightboxCompare(primaryID: keeper.id, secondaryID: second.id, in: group.photos)
                    } else {
                        model.openLightbox(for: keeper.id, in: group.photos)
                    }
                } label: {
                    Label("Compare 2-Up in Lightbox", systemImage: "rectangle.split.2x1")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            Divider()

            // Side-by-side candidate cards (lazy so large burst clusters do not decode 50+ previews at once)
            ScrollView([.horizontal, .vertical]) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(group.photos) { photo in
                        let isKeeper = photo.id == keeper.id
                        let isRecommended = photo.id == group.recommendedKeeperID
                        let albums = model.duplicateAlbumMemberships[photo.id] ?? []
                        let photoPixels = Int64(photo.originalWidth ?? 0) * Int64(photo.originalHeight ?? 0)

                        DuplicateCandidateCard(
                            photo: photo,
                            albums: albums,
                            role: isKeeper ? .keeper : (removableIDs.contains(photo.id) ? (isBurst ? .frame : .copy) : .unmatched),
                            isRecommended: isRecommended,
                            isBestResolution: maxPixels > 0 && photoPixels == maxPixels,
                            isBestViews: maxViews > 0 && photo.views == maxViews,
                            isBestFaves: maxFaves > 0 && photo.faves == maxFaves,
                            onChooseKeeper: {
                                chosenKeeperByGroup[group.id] = photo.id
                                model.selection = [photo.id]
                            },
                            onInspect: {
                                model.selection = [photo.id]
                            },
                            onOpenLightbox: {
                                model.openLightbox(for: photo.id, in: group.photos)
                            }
                        )
                    }
                }
                .padding(16)
            }

            Divider()

            // Resolution bar
            DuplicateResolutionBar(
                activity: model.activity,
                canWrite: model.canWrite,
                canDelete: model.canDelete,
                othersCount: others.count,
                isBurst: isBurst,
                isResolving: isResolving,
                mergeTagsIntoKeeper: $mergeTagsIntoKeeper,
                mergeAlbumsIntoKeeper: $mergeAlbumsIntoKeeper,
                onDismiss: {
                    model.dismissDuplicateGroup(group)
                },
                onTagDuplicates: {
                    if others.count > 1 {
                        confirmTagGroup = group
                    } else {
                        Task {
                            await resolve(
                                group: group,
                                keeper: keeper,
                                others: others,
                                deleteOthers: false,
                                flagTag: flagTag(for: group)
                            )
                        }
                    }
                },
                onRequestDelete: {
                    confirmDeleteGroup = group
                }
            )
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(
                model.duplicateGroups.isEmpty ? "No Duplicates Found Yet" : "No Matches for This Filter",
                systemImage: "checkmark.seal"
            )
        } description: {
            if !model.duplicateGroups.isEmpty {
                Text("Switch the filter above to see the other detected groups.")
            } else if model.duplicateScanUncomparedCount > 0 {
                Text("No copies were found by title, date, and size. Run Visual AI Scan to compare how the photos look, on your Mac.")
            } else {
                Text("Your scanned photos look clean! Try switching sensitivity to Broad if you want to surface looser burst shots.")
            }
        } actions: {
            if model.duplicateGroups.isEmpty && scopePhotos.count >= 2 && !model.activity.isScanningDuplicates {
                Button("Run Visual AI Scan") {
                    model.startDuplicateScan(
                        in: scopePhotos,
                        runVisualExtraction: true,
                        options: scanOptions
                    )
                }
                .buttonStyle(.borderedProminent)
            } else if !model.duplicateGroups.isEmpty {
                Button("Show All Groups") {
                    kindFilter = .all
                }
            }
        }
    }

    // MARK: - Helpers

    private func recomputeGroupSummaries() {
        // Deleting the recommended photo elsewhere leaves a group that has to be matched up again.
        let all = model.duplicateGroups.compactMap { group in
            group.photos.contains { $0.id == group.recommendedKeeperID } ? group : group.removing([])
        }
        var counts = GroupCounts(all: all.count)
        var filtered: [DuplicateGroup] = []
        filtered.reserveCapacity(all.count)

        for group in all {
            switch group.kind {
            case .exactMetadata:
                counts.exact += 1
                if kindFilter == .all || kindFilter == .exact { filtered.append(group) }
            case .visualDuplicate:
                counts.visual += 1
                if kindFilter == .all || kindFilter == .visual { filtered.append(group) }
            case .possible:
                counts.possible += 1
                if kindFilter == .all || kindFilter == .possible { filtered.append(group) }
            case .burst:
                counts.bursts += 1
                if kindFilter == .all || kindFilter == .bursts { filtered.append(group) }
            }
        }

        kindCounts = counts
        filteredGroups = filtered
    }

    private func resolve(
        group: DuplicateGroup,
        keeper: Photo,
        others: [Photo],
        deleteOthers: Bool,
        flagTag: String?
    ) async {
        guard !resolvingGroupIDs.contains(group.id), !model.activity.isDuplicateScanBlocking else { return }
        resolvingGroupIDs.insert(group.id)
        defer { resolvingGroupIDs.remove(group.id) }

        let position = model.duplicateGroups.firstIndex { $0.id == group.id } ?? 0
        let otherIDs = Set(others.map(\.id))
        let before = await knownPhotoIDs(among: otherIDs)

        await model.resolveDuplicateGroup(
            group,
            keeper: keeper,
            others: others,
            mergeTags: mergeTagsIntoKeeper,
            mergeAlbums: mergeAlbumsIntoKeeper,
            deleteOthers: deleteOthers,
            flagTag: flagTag
        )

        guard deleteOthers else { return }
        let deleted = before.subtracting(await knownPhotoIDs(among: otherIDs))
        guard !deleted.isEmpty else { return }
        scopePhotos.removeAll { deleted.contains($0.id) }
        // Bring back what couldn't be deleted, so it can be tried again.
        if !model.duplicateGroups.contains(where: { $0.id == group.id }), let rest = group.removing(deleted) {
            model.duplicateGroups.insert(rest, at: min(position, model.duplicateGroups.count))
        }
    }

    /// Which of `ids` are still on screen or in the local index. Deleted photos leave both.
    private func knownPhotoIDs(among ids: Set<String>) async -> Set<String> {
        var known = Set(model.photos.lazy.map(\.id).filter(ids.contains))
        for id in ids where !known.contains(id) {
            if (try? await model.libraryIndex.photo(id: id)) != nil { known.insert(id) }
        }
        return known
    }

    private func resolvedKeeper(in group: DuplicateGroup) -> Photo {
        if let chosenID = chosenKeeperByGroup[group.id],
           let found = group.photos.first(where: { $0.id == chosenID }) {
            return found
        }
        return group.photos.first(where: { $0.id == group.recommendedKeeperID }) ?? group.photos[0]
    }

    private func loadScopeAndQuickScan() async {
        model.allowAutomaticDuplicateComparison()
        switch scopeChoice {
        case .library:
            scopePhotos = await model.photosInScope(.photostream)
        case .lastView:
            scopePhotos = await model.photosInScope(model.lastLibrarySource)
        case .selection:
            scopePhotos = model.selectedPhotos
        }
        reclusterWithCachedEmbeddings()
    }

    private func reclusterWithCachedEmbeddings() {
        model.startDuplicateScan(
            in: scopePhotos,
            runVisualExtraction: false,
            options: scanOptions
        )
    }
}

// MARK: - Isolated Subviews for Progress & Activity Observation

private struct DuplicateScanProgressBanner: View {
    let activity: ActivityProgressStore
    let uncomparedCount: Int
    let areUnreadable: Bool

    private var uncomparedNote: String {
        let photos = "\(uncomparedCount.formatted()) photo\(uncomparedCount == 1 ? "" : "s")"
        return areUnreadable
            ? "\(photos) couldn\u{2019}t be loaded and compared, so copies may be missing. Run Visual AI Scan to try again."
            : "\(photos) not compared by appearance yet, so copies may be missing. Run Visual AI Scan to find them."
    }

    var body: some View {
        if activity.isScanningDuplicates {
            HStack(spacing: 10) {
                ProgressView().controlSize(.mini)
                Text(activity.duplicateScanLabel ?? "Scanning…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let progress = activity.duplicateScanProgress {
                    ProgressView(value: progress)
                        .frame(width: 180)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.08))
        } else if uncomparedCount > 0 {
            Label(uncomparedNote, systemImage: "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.10))
        }
    }
}

private struct DuplicateScanActionButton: View {
    let activity: ActivityProgressStore
    let canScan: Bool
    let onStart: () -> Void
    let onStop: () -> Void

    var body: some View {
        if activity.isScanningDuplicates {
            Button("Stop", role: .cancel, action: onStop)
                .controlSize(.small)
        } else {
            Button(action: onStart) {
                Label("Visual AI Scan", systemImage: "eye.circle")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canScan)
            .help("Analyze images locally on Apple Silicon using Vision VNFeaturePrintObservation")
        }
    }
}

private struct DuplicateResolutionBar: View {
    let activity: ActivityProgressStore
    let canWrite: Bool
    let canDelete: Bool
    let othersCount: Int
    let isBurst: Bool
    let isResolving: Bool
    @Binding var mergeTagsIntoKeeper: Bool
    @Binding var mergeAlbumsIntoKeeper: Bool
    let onDismiss: () -> Void
    let onTagDuplicates: () -> Void
    let onRequestDelete: () -> Void

    private var actionsBlocked: Bool {
        isResolving || activity.isDuplicateScanBlocking || othersCount == 0
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Copy tags from the others to the kept photo", isOn: $mergeTagsIntoKeeper)
                Toggle("Add the kept photo to the others\u{2019} albums", isOn: $mergeAlbumsIntoKeeper)
            }
            .controlSize(.small)
            .disabled(!canWrite || isResolving)

            Spacer()

            Button(isBurst ? "Keep All" : "Not Duplicates", action: onDismiss)
                .controlSize(.regular)
                .disabled(isResolving || activity.isDuplicateScanBlocking)

            Button(action: onTagDuplicates) {
                Label("Tag \(othersCount) as \(isBurst ? "burst" : "duplicate")", systemImage: "tag")
            }
            .disabled(!canWrite || actionsBlocked)
            .help("Non-destructive: merges tags/albums into keeper and tags the others with '\(isBurst ? "burst" : "duplicate")'")

            Button(role: .destructive, action: onRequestDelete) {
                Label(
                    isBurst
                        ? "Keep One & Delete \(othersCount) Other Frame\(othersCount == 1 ? "" : "s")…"
                        : "Keep Best & Delete \(othersCount)…",
                    systemImage: "trash"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!canDelete || actionsBlocked)
            .help(canDelete
                ? (isBurst
                    ? "Keep the chosen photo and permanently delete the other, different frames from Flickr"
                    : "Keep the selected best photo and permanently delete the other copies from Flickr")
                : "Reconnect with delete access in Settings to delete photos permanently")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

// MARK: - Candidate Card

private struct DuplicateCandidateCard: View {
    enum Role {
        case keeper, copy, frame
        /// Matches another photo in the group but not the kept one, so it stays.
        case unmatched
    }

    @Environment(AppModel.self) private var model

    let photo: Photo
    let albums: [Album]
    let role: Role
    let isRecommended: Bool
    let isBestResolution: Bool
    let isBestViews: Bool
    let isBestFaves: Bool
    let onChooseKeeper: () -> Void
    let onInspect: () -> Void
    let onOpenLightbox: () -> Void

    private var isKeeper: Bool { role == .keeper }

    private var resolutionLabel: String {
        guard let w = photo.originalWidth, let h = photo.originalHeight, w > 0, h > 0 else {
            return "Unknown"
        }
        let mp = (Double(w) * Double(h)) / 1_000_000.0
        return String(format: "%d × %d (%.1f MP)", w, h, mp)
    }

    private var uniquePreviewTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(12, photo.tags.count))
        for tag in photo.tags {
            if seen.insert(tag).inserted {
                result.append(tag)
                if result.count == 12 { break }
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Keeper header pill
            HStack {
                if isKeeper {
                    Label(isRecommended ? "Keep (Recommended)" : "Keep", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.green)
                } else {
                    Group {
                        switch role {
                        case .keeper, .copy: Label("Duplicate Copy", systemImage: "minus.circle")
                        case .frame: Label("Other Frame", systemImage: "minus.circle")
                        case .unmatched: Label("Doesn\u{2019}t Match, Stays", systemImage: "questionmark.circle")
                        }
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if !isKeeper {
                    Button("Keep This") { onChooseKeeper() }
                        .controlSize(.small)
                }
            }

            // Preview image
            RemoteImage(
                url: photo.url(size: .medium) ?? photo.url(size: .small),
                placeholderURL: photo.url(size: .thumbnail),
                contentMode: .fit,
                maxPixelSize: 800
            )
            .frame(width: 280, height: 210)
            .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                Button(action: onOpenLightbox) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(6)
                .help("Open in Lightbox")
                .accessibilityLabel("Open in Lightbox")
            }
            .contentShape(Rectangle())
            .onTapGesture { onInspect() }
            .simultaneousGesture(TapGesture(count: 2).onEnded { onOpenLightbox() })

            Text(photo.title.isEmpty ? "Untitled" : photo.title)
                .font(.headline)
                .lineLimit(2)

            // Metrics table
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                metricRow("Resolution", resolutionLabel, highlight: isBestResolution)
                metricRow("Views", photo.views.formatted(), highlight: isBestViews)
                metricRow("Faves", "\(photo.faves.formatted()) · \(photo.comments) comments", highlight: isBestFaves)
                metricRow("Visibility", photo.visibility.label, highlight: false)
                if let taken = photo.formattedDateTaken {
                    metricRow("Taken", taken, highlight: false)
                }
                if let uploaded = photo.dateUploaded {
                    metricRow("Uploaded", uploaded.formatted(date: .abbreviated, time: .shortened), highlight: false)
                }
                if photo.hasLocation {
                    metricRow("GPS", "Geotagged", highlight: true)
                }
                metricRow("Photo ID", photo.id, highlight: false)
            }
            .font(.caption)

            // Albums
            VStack(alignment: .leading, spacing: 4) {
                Text("Albums (\(albums.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                if albums.isEmpty {
                    Text("Not in any album")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    FlowLayout(spacing: 4) {
                        ForEach(albums) { album in
                            Label(album.title, systemImage: "rectangle.stack")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14), in: Capsule())
                        }
                    }
                }
            }

            // Tags
            VStack(alignment: .leading, spacing: 4) {
                Text("Tags (\(photo.tags.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                if photo.tags.isEmpty {
                    Text("No tags")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    FlowLayout(spacing: 4) {
                        ForEach(uniquePreviewTags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                        if photo.tags.count > 12 {
                            Text("+\(photo.tags.count - 12)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let url = model.webURL(for: photo) {
                Link("Open on Flickr", destination: url)
                    .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 304, alignment: .topLeading)
        .background(
            isKeeper ? Color.green.opacity(0.06) : Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isKeeper ? Color.green.opacity(0.7) : Color.primary.opacity(0.12),
                    lineWidth: isKeeper ? 2 : 1
                )
        )
    }

    private func metricRow(_ label: String, _ value: String, highlight: Bool) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(highlight ? .green : .primary)
                .fontWeight(highlight ? .semibold : .regular)
                .lineLimit(1)
        }
    }
}
