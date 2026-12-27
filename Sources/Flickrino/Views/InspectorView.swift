import FlickrKit
import SwiftUI

/// Typed edits to one photo that aren't on Flickr yet.
struct UnsavedPhotoDraft: Equatable {
    var photoID: String
    var displayTitle: String
    var title: String?
    var description: String?
    var tags: [String]?
    /// The tags the edit started from, so saving only sends the difference.
    var originalTags: [String]?
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if !model.photoDrafts.isEmpty {
                unsavedDraftsBanner
                Divider()
            }

            Group {
                if model.leftoverSelection.isEmpty, let photo = model.singleSelectedPhoto {
                    PhotoDetailView(photo: photo)
                } else if model.selection.count > 1 || !model.leftoverSelection.isEmpty {
                    MultiSelectionView(count: model.selectedPhotos.count)
                } else {
                    ContentUnavailableView(
                        "No photo selected",
                        systemImage: "sidebar.trailing",
                        description: Text("Pick a photo to see its metadata, EXIF, and AI analysis.")
                    )
                }
            }
        }
    }

    private var unsavedDraftsBanner: some View {
        let drafts = model.photoDrafts.values.sorted { $0.photoID < $1.photoID }
        return HStack(spacing: 8) {
            Image(systemName: "pencil.circle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(drafts.count == 1 ? "Unsaved edits" : "Unsaved edits on \(drafts.count) photos")
                    .font(.caption.weight(.semibold))
                Text(drafts.map(\.displayTitle).joined(separator: ", "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(drafts.count == 1 ? "Discard" : "Discard All") {
                model.photoDrafts = [:]
            }
            .controlSize(.small)
            Button(drafts.count == 1 ? "Save" : "Save All") {
                Task {
                    for draft in drafts { await model.save(draft) }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!model.canWrite)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }
}

// MARK: - Bulk Editor Summary & Isolated Sections

private struct SelectionSummary: Equatable, Sendable {
    var count: Int = 0
    var totalViews: Int = 0
    var taggedCount: Int = 0
    var geotaggedCount: Int = 0
    var visibilitySummary: String = "—"
    var visibilityCounts: [PhotoVisibility: Int] = [:]
    var licenseCounts: [String: Int] = [:]
    var firstVisibility: PhotoVisibility? = nil
    var firstLicense: FlickrLicense? = nil
    var commonTags: [TagCount] = []
    var emptyTrimmedDescriptionCount: Int = 0
    var exactEmptyDescriptionCount: Int = 0
    var datedCount: Int = 0
    var firstDatedPhotoID: String? = nil
    var firstDatedTitle: String? = nil
    var firstDatedDateTaken: Date? = nil
    var lastDatedDateTaken: Date? = nil

    static func compute(from photos: [Photo]) -> SelectionSummary {
        var summary = SelectionSummary()
        summary.count = photos.count
        guard !photos.isEmpty else { return summary }

        var visCounts: [PhotoVisibility: Int] = [:]
        var licCounts: [String: Int] = [:]
        var tagCounts: [String: Int] = [:]

        for photo in photos {
            summary.totalViews += photo.views
            if !photo.tags.isEmpty {
                summary.taggedCount += 1
                var seenPhotoTags = Set<String>()
                seenPhotoTags.reserveCapacity(photo.tags.count)
                for tag in photo.tags where seenPhotoTags.insert(tag).inserted {
                    tagCounts[tag, default: 0] += 1
                }
            }
            if photo.hasLocation {
                summary.geotaggedCount += 1
            }
            visCounts[photo.visibility, default: 0] += 1
            licCounts[photo.license, default: 0] += 1

            if photo.description.isEmpty {
                summary.exactEmptyDescriptionCount += 1
                summary.emptyTrimmedDescriptionCount += 1
            } else if photo.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                summary.emptyTrimmedDescriptionCount += 1
            }

            if let taken = photo.dateTaken {
                summary.datedCount += 1
                if summary.firstDatedDateTaken == nil {
                    summary.firstDatedPhotoID = photo.id
                    summary.firstDatedTitle = photo.title
                    summary.firstDatedDateTaken = taken
                }
                summary.lastDatedDateTaken = taken
            }
        }

        summary.visibilityCounts = visCounts
        summary.licenseCounts = licCounts
        if let first = photos.first {
            summary.firstVisibility = first.visibility
            summary.firstLicense = FlickrLicense(rawValue: first.license)
        }
        if visCounts.count == 1, let only = visCounts.keys.first {
            summary.visibilitySummary = "All \(only.label)"
        } else if visCounts.isEmpty {
            summary.visibilitySummary = "—"
        } else {
            summary.visibilitySummary = "Mixed (\(visCounts.count) levels)"
        }

        var items: [TagCount] = []
        items.reserveCapacity(tagCounts.count)
        for (tag, tally) in tagCounts {
            items.append(TagCount(tag: tag, count: tally))
        }
        items.sort { lhs, rhs in
            lhs.count == rhs.count ? lhs.tag < rhs.tag : lhs.count > rhs.count
        }
        summary.commonTags = Array(items.prefix(20))
        return summary
    }
}

private struct MultiSelectionView: View {
    @Environment(AppModel.self) private var model
    let count: Int

    @State private var summary = SelectionSummary()

    var body: some View {
        let selectedSnapshot = model.selectedPhotos

        Form {
            Section("\(count) photo\(count == 1 ? "" : "s") selected") {
                if count == 1 {
                    Button("Show Photo Details") { model.leftoverSelection = [] }
                }
                LabeledContent("Total views", value: summary.totalViews.formatted())
                LabeledContent("Tagged", value: "\(summary.taggedCount) of \(count)")
                LabeledContent("Visibility", value: summary.visibilitySummary)
                LabeledContent("Geotagged", value: "\(summary.geotaggedCount)")
            }

            if !model.canWrite {
                Section {
                    Text("Reconnect with write access in Settings to bulk-edit metadata.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                BatchTagsSection(summary: summary)
                BatchVisibilityLicenseSection(summary: summary, count: count)
                BatchDescriptionSection(summary: summary)
                BatchDateShiftSection(summary: summary, count: count)
                BatchLocationSection(summary: summary, count: count)
            }
        }
        .formStyle(.grouped)
        .task(id: selectedSnapshot) {
            let photos = selectedSnapshot
            if photos.count <= 300 {
                summary = SelectionSummary.compute(from: photos)
                return
            }
            let computed = await Task.detached(priority: .userInitiated) {
                SelectionSummary.compute(from: photos)
            }.value
            guard !Task.isCancelled else { return }
            summary = computed
        }
    }
}

private struct BatchTagsSection: View {
    @Environment(AppModel.self) private var model
    let summary: SelectionSummary

    @State private var addTagText = ""
    @State private var removeTagText = ""

    var body: some View {
        let parsedAdd = FlickrTags.parse(addTagText)
        let parsedRemove = FlickrTags.parse(removeTagText)
        let removeSet = Set(parsedRemove.map { $0.lowercased() })

        Section("Batch Tags") {
            TextField("Add tags (comma separated)", text: $addTagText)
            TextField("Remove tags (comma separated)", text: $removeTagText)

            if !summary.commonTags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Present in selection (click to remove)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    FlowLayout(spacing: 4) {
                        ForEach(summary.commonTags, id: \.tag) { item in
                            let queued = removeSet.contains(item.tag.lowercased())
                            Button {
                                toggleRemoveTag(item.tag, current: parsedRemove)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(item.tag)
                                    Text("\(item.count)").foregroundStyle(.secondary)
                                    if queued {
                                        Image(systemName: "minus.circle.fill")
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .font(.caption)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    (queued ? Color.orange : Color.secondary).opacity(0.16),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Apply Tag Changes") {
                    let add = parsedAdd
                    let remove = parsedRemove
                    let targets = model.selectedPhotos
                    Task {
                        guard await model.bulkEditTags(adding: add, removing: remove, for: targets) else { return }
                        addTagText = ""
                        removeTagText = ""
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(parsedAdd.isEmpty && parsedRemove.isEmpty)
            }
        }
    }

    private func toggleRemoveTag(_ tag: String, current parsed: [String]) {
        var updated = parsed
        if let idx = updated.firstIndex(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            updated.remove(at: idx)
        } else {
            updated.append(tag)
        }
        removeTagText = updated.joined(separator: ", ")
    }
}

private struct BatchVisibilityLicenseSection: View {
    @Environment(AppModel.self) private var model
    let summary: SelectionSummary
    let count: Int

    enum SafetyHiddenChoice: String, CaseIterable, Identifiable {
        case unchanged = "Keep current"
        case visible = "Show in search"
        case hidden = "Hide from search"
        var id: String { rawValue }
        var boolValue: Bool? {
            switch self {
            case .unchanged: return nil
            case .visible: return false
            case .hidden: return true
            }
        }
    }

    @State private var targetVisibility: PhotoVisibility = .privateOnly
    @State private var targetLicense: FlickrLicense = .allRightsReserved
    @State private var targetContentType: FlickrContentType = .photo
    @State private var targetSafetyLevel: FlickrSafetyLevel = .safe
    @State private var safetyHiddenChoice: SafetyHiddenChoice = .unchanged
    @State private var hasInitializedDefaults = false

    @State private var confirmVisibility = false
    @State private var confirmLicense = false
    @State private var pendingClassification: PendingClassification?

    /// A content type or safety level to confirm, because the app can't show the current ones.
    private struct PendingClassification {
        enum Change {
            case type(FlickrContentType)
            case safety(FlickrSafetyLevel, hidden: Bool?)
        }
        let change: Change
        let targets: [Photo]

        var title: String {
            let photos = "\(targets.count.formatted()) photos"
            return switch change {
            case let .type(type): "Set the content type of \(photos) to \(type.label)?"
            case let .safety(level, _): "Set the safety level of \(photos) to \(level.label)?"
            }
        }
    }

    private func request(_ change: PendingClassification.Change) {
        let pending = PendingClassification(change: change, targets: model.selectedPhotos)
        if pending.targets.count > 1 { pendingClassification = pending } else { apply(pending) }
    }

    private func apply(_ pending: PendingClassification) {
        Task {
            switch pending.change {
            case let .type(type): await model.bulkSetContentType(type, for: pending.targets)
            case let .safety(level, hidden): await model.bulkSetSafetyLevel(level, hidden: hidden, for: pending.targets)
            }
        }
    }

    /// Photos the chosen visibility would show to people who can't see them now.
    private var moreVisibleCount: Int {
        summary.visibilityCounts.reduce(0) { total, entry in
            targetVisibility.reachesMorePeople(than: entry.key) ? total + entry.value : total
        }
    }

    private func applyVisibility() {
        let visibility = targetVisibility
        let targets = model.selectedPhotos
        Task { await model.bulkSetVisibility(visibility, for: targets) }
    }

    private func applyLicense() {
        let license = targetLicense
        let targets = model.selectedPhotos
        Task { await model.bulkSetLicense(license, for: targets) }
    }

    private func resetChoices() {
        if let first = summary.firstVisibility { targetVisibility = first }
        if let first = summary.firstLicense { targetLicense = first }
    }

    private var visibilityChangeCount: Int {
        max(0, summary.count - (summary.visibilityCounts[targetVisibility] ?? 0))
    }

    private var licenseChangeCount: Int {
        max(0, summary.count - (summary.licenseCounts[targetLicense.rawValue] ?? 0))
    }

    var body: some View {
        Section("Batch Visibility") {
            Picker("Set visibility to", selection: $targetVisibility) {
                ForEach(PhotoVisibility.allCases, id: \.self) { level in
                    Text(level.label).tag(level)
                }
            }

            HStack {
                if visibilityChangeCount == 0 {
                    Text("Already \(targetVisibility.label.lowercased())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Will update \(visibilityChangeCount) of \(count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                // Works even when nothing seems to need it: the photos may have changed on flickr.com.
                Button("Apply Visibility") {
                    if moreVisibleCount > 0 { confirmVisibility = true } else { applyVisibility() }
                }
                .confirmationDialog(
                    "Change \(count) photo\(count == 1 ? "" : "s") to \(targetVisibility.label)?",
                    isPresented: $confirmVisibility,
                    titleVisibility: .visible
                ) {
                    Button("Change to \(targetVisibility.label)") { applyVisibility() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("\(moreVisibleCount.formatted()) of them will be visible to \(targetVisibility.isPublic ? "anyone on Flickr" : "more people than now").")
                }
            }
        }
        .onChange(of: model.selection) {
            // A choice made for other photos must not carry over to these, unless these are the ones an
            // edit left undone: applying it again has to mean the same thing.
            guard model.leftoverSelection.isEmpty else { return }
            hasInitializedDefaults = false
            resetChoices()
        }
        .onChange(of: summary, initial: true) {
            guard !hasInitializedDefaults, summary.firstVisibility != nil else { return }
            resetChoices()
            hasInitializedDefaults = true
        }

        Section("Batch License, Type & Safety") {
            Picker("License", selection: $targetLicense) {
                ForEach(FlickrLicense.allCases) { lic in
                    Text(lic.shortLabel).tag(lic)
                }
            }
            HStack {
                Text(licenseChangeCount == 0
                    ? "Already \(targetLicense.shortLabel)"
                    : "Will update \(licenseChangeCount) of \(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply License") {
                    if targetLicense.permitsReuse, licenseChangeCount > 0 { confirmLicense = true } else { applyLicense() }
                }
                .confirmationDialog(
                    "License \(count) photo\(count == 1 ? "" : "s") as \(targetLicense.shortLabel)?",
                    isPresented: $confirmLicense,
                    titleVisibility: .visible
                ) {
                    Button("Apply \(targetLicense.shortLabel)") { applyLicense() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This lets other people reuse the photos. You can change the license later, but not for copies made in the meantime.")
                }
            }

            Divider()

            Picker("Content type", selection: $targetContentType) {
                ForEach(FlickrContentType.allCases) { type in
                    Text(type.label).tag(type)
                }
            }
            HStack {
                Text("Applies to all \(count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply Type") { request(.type(targetContentType)) }
            }

            Divider()

            Picker("Safety level", selection: $targetSafetyLevel) {
                ForEach(FlickrSafetyLevel.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            Picker("Public search", selection: $safetyHiddenChoice) {
                ForEach(SafetyHiddenChoice.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            HStack {
                Text("Applies to all \(count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply Safety") {
                    request(.safety(targetSafetyLevel, hidden: safetyHiddenChoice.boolValue))
                }
            }
        }
        .confirmationDialog(
            pendingClassification?.title ?? "",
            isPresented: Binding(
                get: { pendingClassification != nil },
                set: { if !$0 { pendingClassification = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingClassification
        ) { pending in
            Button("Apply to \(pending.targets.count.formatted()) Photos") { apply(pending) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This replaces what each photo has now, which \(AppInfo.name) can\u{2019}t show or restore.")
        }
    }
}

private struct BatchDescriptionSection: View {
    @Environment(AppModel.self) private var model
    let summary: SelectionSummary

    @State private var descriptionMode: BulkMetadata.DescriptionMode = .fillEmpty
    @State private var descriptionText = ""
    @State private var confirmsReplacing = false
    @State private var replacementTargets: [Photo] = []

    private var descriptionChangeCount: Int {
        switch descriptionMode {
        case .fillEmpty:
            return descriptionText.isEmpty ? 0 : summary.emptyTrimmedDescriptionCount
        case .append:
            return descriptionText.isEmpty ? 0 : summary.count
        case .replace:
            if descriptionText.isEmpty {
                return max(0, summary.count - summary.exactEmptyDescriptionCount)
            }
            let target = descriptionText
            return model.selectedPhotos.reduce(0) { $0 + ($1.description == target ? 0 : 1) }
        }
    }

    var body: some View {
        let changeCount = descriptionChangeCount

        Section("Batch Description") {
            Picker("Mode", selection: $descriptionMode) {
                ForEach(BulkMetadata.DescriptionMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            TextField(
                descriptionMode == .replace ? "New description (blank clears all)" : "Description text",
                text: $descriptionText,
                axis: .vertical
            )
            .lineLimit(2...5)

            HStack {
                Text("\(changeCount) photo\(changeCount == 1 ? "" : "s") affected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply Description") {
                    let targets = model.selectedPhotos
                    if descriptionMode == .replace, targets.contains(where: losesDescription) {
                        replacementTargets = targets
                        confirmsReplacing = true
                    } else {
                        applyDescription(to: targets)
                    }
                }
                .disabled(changeCount == 0)
            }
        }
        .confirmationDialog(
            replacementTitle,
            isPresented: $confirmsReplacing,
            titleVisibility: .visible
        ) {
            Button(descriptionText.isEmpty ? "Clear Descriptions" : "Replace Descriptions", role: .destructive) {
                applyDescription(to: replacementTargets)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The descriptions they have on Flickr now will be lost.")
        }
    }

    private func losesDescription(_ photo: Photo) -> Bool {
        !photo.description.isEmpty && photo.description != descriptionText
    }

    private var replacementTitle: String {
        let count = replacementTargets.count(where: losesDescription)
        let photos = "\(count.formatted()) photo\(count == 1 ? "" : "s")"
        return descriptionText.isEmpty ? "Clear descriptions on \(photos)?" : "Replace descriptions on \(photos)?"
    }

    private func applyDescription(to targets: [Photo]) {
        let mode = descriptionMode
        let text = descriptionText
        Task {
            if await model.bulkEditDescription(mode: mode, text: text, for: targets) {
                descriptionText = ""
            }
        }
    }
}

private struct BatchDateShiftSection: View {
    @Environment(AppModel.self) private var model
    let summary: SelectionSummary
    let count: Int

    enum DateShiftMode: String, CaseIterable, Identifiable {
        case offset = "Shift by Offset"
        case reference = "Match Reference"
        var id: String { rawValue }
    }

    @State private var dateShiftMode: DateShiftMode = .offset
    @State private var shiftDirection: BulkMetadata.DateShift.Direction = .forward
    @State private var shiftDays = 0
    @State private var shiftHours = 0
    @State private var shiftMinutes = 0
    @State private var shiftSeconds = 0
    @State private var referenceDate = Date()
    @State private var confirmDateShift = false

    private struct ReferenceSource: Equatable {
        let photoID: String?
        let date: Date?
    }

    private var activeDateShift: BulkMetadata.DateShift {
        switch dateShiftMode {
        case .offset:
            return BulkMetadata.DateShift(
                direction: shiftDirection,
                days: shiftDays,
                hours: shiftHours,
                minutes: shiftMinutes,
                seconds: shiftSeconds
            )
        case .reference:
            guard let old = summary.firstDatedDateTaken else {
                return BulkMetadata.DateShift()
            }
            return BulkMetadata.DateShift.between(from: old, to: referenceDate)
        }
    }

    private static let wallClockFormatStyle: Date.FormatStyle = {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = .gmt
        return style
    }()

    private func formatWallClock(_ date: Date) -> String {
        date.formatted(Self.wallClockFormatStyle)
    }

    var body: some View {
        let shift = activeDateShift
        let affectedCount = shift.isZero ? 0 : summary.datedCount

        Section("Batch Shift Capture Date") {
            if summary.datedCount == 0 {
                Text("None of the selected photos have a capture date.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Picker("Shift mode", selection: $dateShiftMode) {
                    ForEach(DateShiftMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if dateShiftMode == .offset {
                    Picker("Direction", selection: $shiftDirection) {
                        ForEach(BulkMetadata.DateShift.Direction.allCases) { dir in
                            Text(dir.label).tag(dir)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Grid(horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            shiftStepper("Days", value: $shiftDays, range: 0...3650)
                            shiftStepper("Hours", value: $shiftHours, range: 0...23)
                        }
                        GridRow {
                            shiftStepper("Min", value: $shiftMinutes, range: 0...59)
                            shiftStepper("Sec", value: $shiftSeconds, range: 0...59)
                        }
                    }

                    FlowLayout(spacing: 4) {
                        ForEach([-12, -3, -1, 1, 3, 12], id: \.self) { deltaHours in
                            Button(deltaHours > 0 ? "+\(deltaHours)h" : "\(deltaHours)h") {
                                shiftDirection = deltaHours >= 0 ? .forward : .backward
                                shiftDays = 0
                                shiftHours = abs(deltaHours)
                                shiftMinutes = 0
                                shiftSeconds = 0
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                } else if let refOld = summary.firstDatedDateTaken {
                    let refTitle = summary.firstDatedTitle ?? ""
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reference: \(refTitle.isEmpty ? "Untitled" : refTitle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("Current: \(formatWallClock(refOld))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        DatePicker(
                            "True capture time",
                            selection: $referenceDate,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .environment(\.timeZone, .gmt)
                        .labelsHidden()
                    }
                }

                if !shift.isZero, let firstOld = summary.firstDatedDateTaken {
                    let firstNew = shift.applying(to: firstOld)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Preview (\(shift.summary))")
                            .font(.caption.weight(.medium))
                        Text("\(formatWallClock(firstOld)) → \(formatWallClock(firstNew))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if summary.datedCount > 1, let lastOld = summary.lastDatedDateTaken {
                            let lastNew = shift.applying(to: lastOld)
                            Text("\(formatWallClock(lastOld)) → \(formatWallClock(lastNew))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }

                HStack {
                    let skipped = max(0, count - summary.datedCount)
                    Text(
                        skipped > 0
                            ? "\(summary.datedCount) dated (\(skipped) skipped)"
                            : "\(summary.datedCount) photo\(summary.datedCount == 1 ? "" : "s")"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                    if !shift.isZero {
                        Button("Reset") { resetDateShift() }
                            .controlSize(.small)
                    }
                    Button("Shift Dates…") {
                        confirmDateShift = true
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(affectedCount == 0)
                }
            }
        }
        .onChange(of: ReferenceSource(photoID: summary.firstDatedPhotoID, date: summary.firstDatedDateTaken), initial: true) {
            // Also follows the date itself: after a shift, a stale reference would preload the
            // reverse shift for the same photo.
            if let taken = summary.firstDatedDateTaken { referenceDate = taken }
        }
        .confirmationDialog(
            "Shift capture date by \(shift.summary) on \(affectedCount) photo\(affectedCount == 1 ? "" : "s")?",
            isPresented: $confirmDateShift,
            titleVisibility: .visible
        ) {
            Button("Shift Capture Dates") {
                let shiftToApply = shift
                let targets = model.selectedPhotos
                Task {
                    if await model.bulkShiftCaptureDate(shiftToApply, for: targets) {
                        // `summary` is the pre-shift value in this closure; `onChange` updates the reference.
                        clearShiftOffset()
                    } else {
                        // Spelled out, because the reference photo may be one that was already shifted.
                        dateShiftMode = .offset
                        shiftDirection = shiftToApply.direction
                        shiftDays = shiftToApply.days
                        shiftHours = shiftToApply.hours
                        shiftMinutes = shiftToApply.minutes
                        shiftSeconds = shiftToApply.seconds
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let firstOld = summary.firstDatedDateTaken {
                let firstNew = shift.applying(to: firstOld)
                Text("Calls flickr.photos.setDates on each photo. Example: \(formatWallClock(firstOld)) → \(formatWallClock(firstNew)).")
            } else {
                Text("Updates each photo's capture date on Flickr via flickr.photos.setDates.")
            }
        }
    }

    private func shiftStepper(_ label: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .leading)
            TextField(label, value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 46)
            Stepper("", value: value, in: range)
                .labelsHidden()
                .controlSize(.small)
        }
    }

    private func clearShiftOffset() {
        shiftDays = 0
        shiftHours = 0
        shiftMinutes = 0
        shiftSeconds = 0
    }

    private func resetDateShift() {
        clearShiftOffset()
        if let taken = summary.firstDatedDateTaken {
            referenceDate = taken
        }
    }
}

private struct BatchLocationSection: View {
    @Environment(AppModel.self) private var model
    let summary: SelectionSummary
    let count: Int

    @State private var placeQuery = ""
    @State private var placeResults: [PlaceSearchResult] = []
    @State private var isSearchingPlaces = false
    @State private var placeSearchTask: Task<Void, Never>?
    @State private var activeSearchToken: UUID?
    @State private var showLocationPicker = false
    @State private var showGPXSheet = false
    @State private var confirmRemoveLocations = false
    @State private var pendingRemoveLocationTargets: [Photo] = []
    @State private var pendingPlace: PendingPlace?

    private struct PendingPlace {
        let place: PlaceSearchResult
        let targets: [Photo]
    }

    var body: some View {
        Section("Batch Location & GPX") {
            HStack(spacing: 6) {
                TextField("Search place to assign…", text: $placeQuery)
                    .onSubmit { runQuickPlaceSearch() }
                if isSearchingPlaces {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        runQuickPlaceSearch()
                    } label: {
                        Image(systemName: "magnifyingglass").accessibilityLabel("Search for place")
                    }
                    .disabled(placeQuery.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if !placeResults.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(placeResults.prefix(5)) { item in
                        Button {
                            pendingPlace = PendingPlace(place: item, targets: model.selectedPhotos)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.primary)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    showLocationPicker = true
                } label: {
                    Label("Pick on Map…", systemImage: "mappin.and.ellipse")
                }
                .controlSize(.small)

                Button {
                    showGPXSheet = true
                } label: {
                    Label("Match GPX…", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .controlSize(.small)
            }

            if summary.geotaggedCount > 0 {
                HStack {
                    Text("\(summary.geotaggedCount) of \(count) geotagged")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove Locations…", role: .destructive) {
                        pendingRemoveLocationTargets = model.selectedPhotos.filter(\.hasLocation)
                        guard !pendingRemoveLocationTargets.isEmpty else { return }
                        confirmRemoveLocations = true
                    }
                    .controlSize(.small)
                }
            }
        }
        .onDisappear {
            placeSearchTask?.cancel()
            placeSearchTask = nil
            activeSearchToken = nil
            isSearchingPlaces = false
        }
        .sheet(isPresented: $showLocationPicker) {
            LocationPickerSheet(targetPhotos: model.selectedPhotos)
                .environment(model)
        }
        .sheet(isPresented: $showGPXSheet) {
            GPXImportSheet(targetPhotos: model.selectedPhotos)
                .environment(model)
        }
        .confirmationDialog(
            pendingPlace.map {
                "Set the location of \($0.targets.count.formatted()) photo\($0.targets.count == 1 ? "" : "s") to \($0.place.name)?"
            } ?? "",
            isPresented: Binding(get: { pendingPlace != nil }, set: { if !$0 { pendingPlace = nil } }),
            titleVisibility: .visible,
            presenting: pendingPlace
        ) { pending in
            Button("Set Location") {
                placeResults = []
                placeQuery = ""
                Task {
                    await model.bulkSetLocation(
                        latitude: pending.place.coordinate.latitude,
                        longitude: pending.place.coordinate.longitude,
                        place: pending.place.placeInfo,
                        for: pending.targets
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(LocationPickerSheet.confirmationMessage(for: pending.targets))
        }
        .confirmationDialog(
            "Remove GPS coordinates from \(pendingRemoveLocationTargets.count) photo\(pendingRemoveLocationTargets.count == 1 ? "" : "s")?",
            isPresented: $confirmRemoveLocations,
            titleVisibility: .visible
        ) {
            Button("Remove Locations", role: .destructive) {
                let targets = pendingRemoveLocationTargets
                pendingRemoveLocationTargets = []
                guard !targets.isEmpty else { return }
                Task { await model.bulkRemoveLocation(for: targets) }
            }
            Button("Cancel", role: .cancel) {
                pendingRemoveLocationTargets = []
            }
        } message: {
            Text("Calls flickr.photos.geo.removeLocation on each geotagged photo in the selection.")
        }
    }

    private func runQuickPlaceSearch() {
        placeSearchTask?.cancel()
        placeSearchTask = nil
        let trimmed = placeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            activeSearchToken = nil
            isSearchingPlaces = false
            placeResults = []
            return
        }
        let token = UUID()
        activeSearchToken = token
        isSearchingPlaces = true
        placeSearchTask = Task {
            defer {
                if activeSearchToken == token {
                    isSearchingPlaces = false
                    placeSearchTask = nil
                }
            }
            let hits = await PlaceSearchService.search(query: trimmed)
            guard !Task.isCancelled, activeSearchToken == token else { return }
            placeResults = hits
        }
    }
}

// MARK: - Single Photo Detail

struct PhotoDetailView: View {
    @Environment(AppModel.self) private var model
    let photo: Photo

    private struct DetailLoadKey: Equatable {
        let photoID: String
        let isLightboxOpen: Bool
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RemoteImage(
                    url: photo.url(size: .medium),
                    placeholderURL: photo.url(size: .thumbnail),
                    contentMode: .fit,
                    maxPixelSize: 1280
                )
                .frame(maxWidth: .infinity)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture { model.openLightbox(for: photo.id) }
                .help("Click to view full size (Space)")

                PhotoMetadataEditorView(photo: photo)
                Divider()
                PhotoFactsSection(photo: photo)
                Divider()
                PhotoLocationSection(photo: photo)
                Divider()
                VisionPanel(photo: photo)
                Divider()
                PhotoExifSection()
            }
            .padding(14)
        }
        .task(id: DetailLoadKey(photoID: photo.id, isLightboxOpen: model.lightboxPhotoID != nil)) {
            // Pause hidden Inspector prefetch/EXIF/place work while Lightbox is active;
            // automatically fires once Lightbox closes and isLightboxOpen returns to false.
            guard model.lightboxPhotoID == nil else { return }
            prefetchDetailNeighbors(around: photo.id)
            async let exifTask: Void = model.loadExif(for: photo)
            async let placeTask: Void = model.loadPlaceInfo(for: photo)
            _ = await (exifTask, placeTask)
        }
        .onDisappear {
            ImageStore.shared.cancelPrefetch(scope: .detail)
        }
    }

    private func prefetchDetailNeighbors(around photoID: String) {
        guard let index = model.photoIndex(for: photoID) else { return }
        let neighbors = [index - 1, index + 1, index + 2]
            .filter { model.photos.indices.contains($0) }
            .compactMap { model.photos[$0].url(size: .medium) }
        ImageStore.shared.prefetch(urls: neighbors, maxPixelSize: 1280, scope: .detail)
    }
}

// MARK: - Isolated Single-Photo Sections

/// Isolates title/description/tag editing state from facts, mini-map, VisionPanel, and EXIF,
/// and tracks per-field dirtiness so external edits stay synced and saves never clobber untouched fields.
private struct PhotoMetadataEditorView: View {
    @Environment(AppModel.self) private var model
    let photo: Photo

    @State private var title = ""
    @State private var description = ""
    @State private var tagText = ""
    @State private var loadedPhoto: Photo?
    @State private var loadedAccount = 0
    /// The tags as they were when the user began changing them. Unlike `loadedPhoto`, this doesn't
    /// follow later changes, which would read as removals the user never made.
    @State private var originalTags: [String] = []
    @State private var pendingVisibility: PhotoVisibility?
    @State private var isTitleDirty = false
    @State private var isDescriptionDirty = false
    @State private var isTagsDirty = false

    private var hasUnsavedChanges: Bool {
        guard let loadedPhoto, loadedPhoto.id == photo.id else { return false }
        return (isTitleDirty && title != photo.title)
            || (isDescriptionDirty && description != photo.description)
            || (isTagsDirty && FlickrTags.parse(tagText) != photo.tags)
    }

    private var titleBinding: Binding<String> {
        Binding(
            get: { title },
            set: { newValue in
                title = newValue
                if let base = loadedPhoto, base.id == photo.id {
                    isTitleDirty = (newValue != base.title)
                }
            }
        )
    }

    private var descriptionBinding: Binding<String> {
        Binding(
            get: { description },
            set: { newValue in
                description = newValue
                if let base = loadedPhoto, base.id == photo.id {
                    isDescriptionDirty = (newValue != base.description)
                }
            }
        )
    }

    private var tagTextBinding: Binding<String> {
        Binding(
            get: { tagText },
            set: { newValue in
                tagText = newValue
                if let base = loadedPhoto, base.id == photo.id {
                    isTagsDirty = (FlickrTags.parse(newValue) != base.tags)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Metadata").font(.headline)

            TextField("Title", text: titleBinding)
            TextField("Description", text: descriptionBinding, axis: .vertical)
                .lineLimit(2...5)
            TextField("Tags, comma separated", text: tagTextBinding, axis: .vertical)
                .lineLimit(1...4)

            Picker("Visibility", selection: Binding(
                get: { photo.visibility },
                set: { newValue in
                    guard newValue != photo.visibility else { return }
                    if newValue.reachesMorePeople(than: photo.visibility) {
                        pendingVisibility = newValue
                    } else {
                        Task { await model.setVisibility(photoID: photo.id, visibility: newValue) }
                    }
                }
            )) {
                ForEach(PhotoVisibility.allCases, id: \.self) { level in
                    Text(level.label).tag(level)
                }
            }
            .disabled(!model.canWrite)

            HStack {
                if hasUnsavedChanges {
                    Button("Revert") {
                        syncFields(from: photo)
                    }
                    .controlSize(.small)
                }

                Spacer()

                Button("Save") {
                    guard let draft = makeDraft() else { return }
                    Task {
                        guard await model.save(draft), loadedPhoto?.id == draft.photoID else { return }
                        if makeDraft() == draft {
                            // Everything typed is on Flickr now.
                            syncFields(from: model.inMemoryPhoto(for: draft.photoID) ?? photo)
                        } else if let savedTags = draft.tags {
                            // The next save has to start from what this one sent.
                            originalTags = savedTags
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasUnsavedChanges || !model.canWrite)
            }
            if !model.canWrite {
                Text("Reconnect with write access in Settings to edit metadata.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: photo.id, initial: true) {
            stashUnsavedDraft()
            loadFields(for: photo)
        }
        .onDisappear {
            stashUnsavedDraft()
            loadedPhoto = nil
            model.hasOpenEdits = false
        }
        .onChange(of: hasUnsavedChanges, initial: true) { _, unsaved in
            model.hasOpenEdits = unsaved
        }
        .confirmationDialog(
            "Change visibility to \(pendingVisibility?.label ?? "")?",
            isPresented: Binding(
                get: { pendingVisibility != nil },
                set: { if !$0 { pendingVisibility = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingVisibility
        ) { visibility in
            Button("Change to \(visibility.label)") {
                let photoID = photo.id
                Task { await model.setVisibility(photoID: photoID, visibility: visibility) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { visibility in
            Text(visibility.isPublic
                ? "Anyone will be able to see this photo on Flickr."
                : "More people will be able to see this photo on Flickr.")
        }
        .onChange(of: photo.title) { _, newValue in
            guard loadedPhoto?.id == photo.id else { return }
            loadedPhoto?.title = newValue
            if !isTitleDirty {
                title = newValue
            } else {
                isTitleDirty = (title != newValue)
            }
        }
        .onChange(of: photo.description) { _, newValue in
            guard loadedPhoto?.id == photo.id else { return }
            loadedPhoto?.description = newValue
            if !isDescriptionDirty {
                description = newValue
            } else {
                isDescriptionDirty = (description != newValue)
            }
        }
        .onChange(of: photo.tags) { _, newValue in
            guard loadedPhoto?.id == photo.id else { return }
            loadedPhoto?.tags = newValue
            if !isTagsDirty {
                originalTags = newValue
                tagText = newValue.joined(separator: ", ")
            } else {
                isTagsDirty = (FlickrTags.parse(tagText) != newValue)
                if !isTagsDirty { originalTags = newValue }
            }
        }
    }

    /// What the user changed on the loaded photo, or `nil` when that's nothing.
    private func makeDraft() -> UnsavedPhotoDraft? {
        guard let loaded = loadedPhoto else { return nil }
        let titleChanged = isTitleDirty && title != loaded.title
        let descriptionChanged = isDescriptionDirty && description != loaded.description
        let parsedTags = FlickrTags.parse(tagText)
        let tagsChanged = isTagsDirty && parsedTags != loaded.tags
        guard titleChanged || descriptionChanged || tagsChanged else { return nil }

        return UnsavedPhotoDraft(
            photoID: loaded.id,
            displayTitle: loaded.title.isEmpty ? "Untitled (\(loaded.id))" : loaded.title,
            title: titleChanged ? title : nil,
            description: descriptionChanged ? description : nil,
            tags: tagsChanged ? parsedTags : nil,
            originalTags: tagsChanged ? originalTags : nil
        )
    }

    private func stashUnsavedDraft() {
        // Not after signing out, or for a photo that was just deleted.
        guard loadedAccount == model.accountGeneration,
              let draft = makeDraft(),
              !model.deletedPhotoIDs.contains(draft.photoID) else { return }
        model.photoDrafts[draft.photoID] = draft
    }

    /// Shows the photo's values, with any edits put aside earlier on top.
    private func loadFields(for photo: Photo) {
        syncFields(from: photo)
        guard let draft = model.photoDrafts.removeValue(forKey: photo.id) else { return }
        if let edited = draft.title {
            title = edited
            isTitleDirty = edited != photo.title
        }
        if let edited = draft.description {
            description = edited
            isDescriptionDirty = edited != photo.description
        }
        if let edited = draft.tags {
            originalTags = draft.originalTags ?? photo.tags
            tagText = edited.joined(separator: ", ")
            isTagsDirty = edited != photo.tags
        }
    }

    private func syncFields(from photo: Photo) {
        loadedPhoto = photo
        loadedAccount = model.accountGeneration
        title = photo.title
        description = photo.description
        tagText = photo.tags.joined(separator: ", ")
        originalTags = photo.tags
        isTitleDirty = false
        isDescriptionDirty = false
        isTagsDirty = false
    }
}

private struct PhotoFactsSection: View {
    @Environment(AppModel.self) private var model
    let photo: Photo
    @State private var showSingleDateShift = false

    private var uniquePhotoTags: [String] {
        var seen = Set<String>()
        seen.reserveCapacity(photo.tags.count)
        var result: [String] = []
        result.reserveCapacity(photo.tags.count)
        for tag in photo.tags where seen.insert(tag).inserted {
            result.append(tag)
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Details").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                fact("Views", photo.views.formatted())
                fact("Faves", photo.faves.formatted())
                fact("Comments", photo.comments.formatted())
                if let taken = photo.formattedDateTaken {
                    GridRow {
                        Text("Taken").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(taken).textSelection(.enabled)
                            if model.canWrite {
                                Button("Shift…") {
                                    showSingleDateShift = true
                                }
                                .buttonStyle(.link)
                                .controlSize(.small)
                                .popover(isPresented: $showSingleDateShift, arrowEdge: .leading) {
                                    SinglePhotoDateShiftPopover(photo: photo, isPresented: $showSingleDateShift)
                                        .environment(model)
                                }
                            }
                        }
                    }
                }
                if let uploaded = photo.dateUploaded {
                    fact("Uploaded", uploaded.formatted(date: .abbreviated, time: .omitted))
                }
                if let width = photo.originalWidth, let height = photo.originalHeight {
                    fact("Original", "\(width) × \(height)")
                }
                if let latitude = photo.latitude, let longitude = photo.longitude {
                    fact("Location", String(format: "%.4f, %.4f", latitude, longitude))
                }
                if let license = FlickrLicense(rawValue: photo.license) {
                    fact("License", license.shortLabel)
                }
                fact("Photo ID", photo.id)
            }
            .font(.callout)

            if let url = model.webURL(for: photo) {
                Link("Open on Flickr", destination: url).font(.callout)
            }

            if !model.selectedPhotoAlbums.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Albums").font(.caption).foregroundStyle(.secondary)
                    FlowLayout(spacing: 4) {
                        ForEach(model.selectedPhotoAlbums) { album in
                            Button {
                                model.select(source: .album(album.id))
                            } label: {
                                Label(album.title, systemImage: "rectangle.stack")
                                    .font(.caption)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 4)
            }

            let tags = uniquePhotoTags
            if !tags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tags (click to filter)").font(.caption).foregroundStyle(.secondary)
                    FlowLayout(spacing: 4) {
                        ForEach(tags, id: \.self) { tag in
                            Button {
                                model.filterByTag(tag)
                            } label: {
                                Text(tag)
                                    .font(.caption)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

private struct PhotoLocationSection: View {
    @Environment(AppModel.self) private var model
    let photo: Photo

    @State private var showLocationPicker = false
    @State private var confirmRemoveLocation = false

    var body: some View {
        Group {
            if let latitude = photo.latitude, let longitude = photo.longitude {
                InspectorMiniMap(
                    photo: photo,
                    latitude: latitude,
                    longitude: longitude,
                    placeLabel: model.selectedPhotoPlace?.displayLabel,
                    onEditLocation: model.canWrite ? { showLocationPicker = true } : nil,
                    onRemoveLocation: model.canWrite ? { confirmRemoveLocation = true } : nil
                )
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Location").font(.headline)
                        Spacer()
                        if model.canWrite {
                            Button {
                                showLocationPicker = true
                            } label: {
                                Label("Add Location…", systemImage: "mappin.and.ellipse")
                            }
                            .controlSize(.small)
                        }
                    }
                    Text("No GPS coordinates on this photo.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $showLocationPicker) {
            LocationPickerSheet(
                targetPhotos: [photo],
                initialCoordinate: (photo.latitude != nil && photo.longitude != nil)
                    ? GeoCoordinate(latitude: photo.latitude!, longitude: photo.longitude!)
                    : nil
            )
            .environment(model)
        }
        .confirmationDialog(
            "Remove location from this photo?",
            isPresented: $confirmRemoveLocation,
            titleVisibility: .visible
        ) {
            Button("Remove Location", role: .destructive) {
                Task { await model.bulkRemoveLocation(for: [photo]) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the GPS coordinates on Flickr via flickr.photos.geo.removeLocation.")
        }
    }
}

private struct PhotoExifSection: View {
    @Environment(AppModel.self) private var model
    @State private var highlights: [ExifEntry] = []

    private static let wantedTags = [
        "Make", "Model", "LensModel", "Lens", "FocalLength", "FNumber",
        "ExposureTime", "ISO", "ISOSpeedRatings", "ExposureProgram", "Flash", "WhiteBalance"
    ]
    private static let wantedTagSet = Set(wantedTags)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("EXIF").font(.headline)
                if model.isLoadingExif { ProgressView().controlSize(.mini) }
            }
            if model.exifLoadFailed {
                Text("The EXIF couldn\u{2019}t be loaded from Flickr. Select the photo again to retry.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if model.exifEntries.isEmpty && !model.isLoadingExif {
                Text("No EXIF available for this photo.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(highlights, id: \.uniqueKey) { entry in
                    HStack(alignment: .top) {
                        Text(entry.label.isEmpty ? entry.tag : entry.label)
                            .foregroundStyle(.secondary)
                            .frame(width: 120, alignment: .leading)
                        Text(entry.displayValue)
                            .textSelection(.enabled)
                    }
                    .font(.callout)
                }
                DisclosureGroup("All \(model.exifEntries.count) tags") {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.exifEntries, id: \.uniqueKey) { entry in
                            HStack(alignment: .top) {
                                Text(entry.label.isEmpty ? entry.tag : entry.label)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 120, alignment: .leading)
                                Text(entry.displayValue).textSelection(.enabled)
                            }
                            .font(.caption)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.callout)
            }
        }
        .onChange(of: model.exifEntries, initial: true) { _, entries in
            highlights = Self.computeHighlights(from: entries)
        }
    }

    /// Precomputes the photographer-relevant EXIF tags in a single O(E) pass.
    private static func computeHighlights(from entries: [ExifEntry]) -> [ExifEntry] {
        guard !entries.isEmpty else { return [] }
        var firstByTag: [String: ExifEntry] = [:]
        firstByTag.reserveCapacity(min(entries.count, wantedTags.count))
        for entry in entries where wantedTagSet.contains(entry.tag) && firstByTag[entry.tag] == nil {
            firstByTag[entry.tag] = entry
        }
        return wantedTags.compactMap { firstByTag[$0] }
    }
}

private struct SinglePhotoDateShiftPopover: View {
    @Environment(AppModel.self) private var model
    let photo: Photo
    @Binding var isPresented: Bool

    @State private var targetDate = Date()

    private var computedShift: BulkMetadata.DateShift {
        guard let old = photo.dateTaken else { return BulkMetadata.DateShift() }
        return BulkMetadata.DateShift.between(from: old, to: targetDate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Adjust Capture Date")
                .font(.headline)

            DatePicker(
                "Capture date & time",
                selection: $targetDate,
                displayedComponents: [.date, .hourAndMinute]
            )
            .environment(\.timeZone, .gmt)
            .labelsHidden()

            HStack(spacing: 4) {
                ForEach([-3, -1, 1, 3], id: \.self) { deltaHours in
                    Button(deltaHours > 0 ? "+\(deltaHours)h" : "\(deltaHours)h") {
                        targetDate = targetDate.addingTimeInterval(TimeInterval(deltaHours * 3600))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if !computedShift.isZero {
                Text("Shift: \(computedShift.summary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save Date") {
                    let date = targetDate
                    isPresented = false
                    Task { await model.setCaptureDate(date, for: photo) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(computedShift.isZero)
            }
        }
        .padding(14)
        .frame(width: 270)
        .onAppear {
            targetDate = photo.dateTaken ?? Date()
        }
    }
}
