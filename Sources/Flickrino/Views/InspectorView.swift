import FlickrKit
import SwiftUI

struct UnsavedPhotoDraft: Equatable {
    var photoID: String
    var displayTitle: String
    var title: String?
    var description: String?
    var tags: [String]?
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    @State private var unsavedDraft: UnsavedPhotoDraft?

    var body: some View {
        VStack(spacing: 0) {
            if let draft = unsavedDraft {
                unsavedDraftBanner(draft)
                Divider()
            }

            Group {
                if let photo = model.singleSelectedPhoto {
                    PhotoDetailView(
                        photo: photo,
                        onUnsavedDraft: { draft in
                            unsavedDraft = draft
                        }
                    )
                } else if model.selection.count > 1 {
                    MultiSelectionView(count: model.selection.count)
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

    private func unsavedDraftBanner(_ draft: UnsavedPhotoDraft) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil.circle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Unsaved edits")
                    .font(.caption.weight(.semibold))
                Text(draft.displayTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Discard") {
                unsavedDraft = nil
            }
            .controlSize(.small)
            Button("Save") {
                let toSave = draft
                unsavedDraft = nil
                Task {
                    await model.saveMetadataAndTags(
                        photoID: toSave.photoID,
                        title: toSave.title,
                        description: toSave.description,
                        tags: toSave.tags
                    )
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

// MARK: - Bulk Editor

private struct MultiSelectionView: View {
    @Environment(AppModel.self) private var model
    let count: Int

    @State private var addTagText = ""
    @State private var removeTagText = ""
    @State private var targetVisibility: PhotoVisibility = .privateOnly
    @State private var targetLicense: FlickrLicense = .allRightsReserved
    @State private var targetContentType: FlickrContentType = .photo
    @State private var targetSafetyLevel: FlickrSafetyLevel = .safe
    @State private var safetyHiddenChoice: SafetyHiddenChoice = .unchanged
    @State private var descriptionMode: BulkMetadata.DescriptionMode = .fillEmpty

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
    @State private var descriptionText = ""
    @State private var confirmClearDescriptions = false

    // Batch Date-Shift state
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
    @State private var referencePhotoID: String?
    @State private var confirmDateShift = false

    // Batch Location & GPX state
    @State private var placeQuery = ""
    @State private var placeResults: [PlaceSearchResult] = []
    @State private var isSearchingPlaces = false
    @State private var placeSearchTask: Task<Void, Never>?
    @State private var showLocationPicker = false
    @State private var showGPXSheet = false
    @State private var confirmRemoveLocations = false

    private var selected: [Photo] { model.selectedPhotos }

    private var parsedAddTags: [String] { FlickrTags.parse(addTagText) }
    private var parsedRemoveTags: [String] { FlickrTags.parse(removeTagText) }

    /// Tags shared across multiple selected photos, sorted by frequency so removing a
    /// common or mistyped tag takes one click.
    private var commonTags: [TagCount] {
        var counts: [String: Int] = [:]
        for photo in selected {
            for tag in Set(photo.tags) {
                counts[tag, default: 0] += 1
            }
        }
        var items: [TagCount] = []
        items.reserveCapacity(counts.count)
        for (tag, tally) in counts {
            items.append(TagCount(tag: tag, count: tally))
        }
        items.sort { lhs, rhs in
            lhs.count == rhs.count ? lhs.tag < rhs.tag : lhs.count > rhs.count
        }
        return Array(items.prefix(20))
    }

    private var currentVisibilitySummary: String {
        let levels = Set(selected.map(\.visibility))
        if levels.count == 1, let only = levels.first {
            return "All \(only.label)"
        }
        return "Mixed (\(levels.count) levels)"
    }

    private var visibilityChangeCount: Int {
        selected.filter { $0.visibility != targetVisibility }.count
    }

    private var licenseChangeCount: Int {
        selected.filter { $0.license != targetLicense.rawValue }.count
    }

    private var descriptionChangeCount: Int {
        selected.compactMap {
            BulkMetadata.updatedDescription(
                existing: $0.description,
                mode: descriptionMode,
                text: descriptionText
            )
        }.count
    }

    private var datedSelected: [Photo] {
        selected.filter { $0.dateTaken != nil }
    }

    private var referencePhoto: Photo? {
        datedSelected.first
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
            guard let old = referencePhoto?.dateTaken else {
                return BulkMetadata.DateShift()
            }
            return BulkMetadata.DateShift.between(from: old, to: referenceDate)
        }
    }

    private var dateShiftPlan: [BulkMetadata.DateShiftEntry] {
        BulkMetadata.dateShiftPlan(for: selected, shift: activeDateShift)
    }

    private func formatWallClock(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    var body: some View {
        let views = selected.reduce(0) { $0 + $1.views }
        let tagged = selected.filter { !$0.tags.isEmpty }.count

        Form {
            Section("\(count) photos selected") {
                LabeledContent("Total views", value: views.formatted())
                LabeledContent("Tagged", value: "\(tagged) of \(count)")
                LabeledContent("Visibility", value: currentVisibilitySummary)
                LabeledContent("Geotagged", value: "\(selected.filter(\.hasLocation).count)")
            }

            if !model.canWrite {
                Section {
                    Text("Reconnect with write access in Settings to bulk-edit metadata.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Batch Tags") {
                    TextField("Add tags (comma separated)", text: $addTagText)
                    TextField("Remove tags (comma separated)", text: $removeTagText)

                    if !commonTags.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Present in selection (click to remove)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            FlowLayout(spacing: 4) {
                                ForEach(commonTags, id: \.tag) { item in
                                    let queued = parsedRemoveTags.contains { $0.caseInsensitiveCompare(item.tag) == .orderedSame }
                                    Button {
                                        toggleRemoveTag(item.tag)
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
                            let add = parsedAddTags
                            let remove = parsedRemoveTags
                            let targets = selected
                            Task {
                                await model.bulkEditTags(adding: add, removing: remove, for: targets)
                                addTagText = ""
                                removeTagText = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(parsedAddTags.isEmpty && parsedRemoveTags.isEmpty)
                    }
                }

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
                        Button("Apply Visibility") {
                            let vis = targetVisibility
                            let targets = selected
                            Task { await model.bulkSetVisibility(vis, for: targets) }
                        }
                        .disabled(visibilityChangeCount == 0)
                    }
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
                            let lic = targetLicense
                            let targets = selected
                            Task { await model.bulkSetLicense(lic, for: targets) }
                        }
                        .disabled(licenseChangeCount == 0)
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
                        Button("Apply Type") {
                            let type = targetContentType
                            let targets = selected
                            Task { await model.bulkSetContentType(type, for: targets) }
                        }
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
                            let safety = targetSafetyLevel
                            let hidden = safetyHiddenChoice.boolValue
                            let targets = selected
                            Task { await model.bulkSetSafetyLevel(safety, hidden: hidden, for: targets) }
                        }
                    }
                }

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
                        Text("\(descriptionChangeCount) photo\(descriptionChangeCount == 1 ? "" : "s") affected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Apply Description") {
                            if descriptionMode == .replace && descriptionText.isEmpty {
                                confirmClearDescriptions = true
                            } else {
                                applyDescription()
                            }
                        }
                        .disabled(descriptionChangeCount == 0)
                    }
                }

                Section("Batch Shift Capture Date") {
                    if datedSelected.isEmpty {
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
                        } else if let ref = referencePhoto, let refOld = ref.dateTaken {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Reference: \(ref.title.isEmpty ? "Untitled" : ref.title)")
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

                        if let firstEntry = dateShiftPlan.first {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Preview (\(activeDateShift.summary))")
                                    .font(.caption.weight(.medium))
                                Text("\(formatWallClock(firstEntry.oldDate)) → \(formatWallClock(firstEntry.newDate))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if dateShiftPlan.count > 1, let lastEntry = dateShiftPlan.last {
                                    Text("\(formatWallClock(lastEntry.oldDate)) → \(formatWallClock(lastEntry.newDate))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        }

                        HStack {
                            let skipped = count - datedSelected.count
                            Text(
                                skipped > 0
                                    ? "\(datedSelected.count) dated (\(skipped) skipped)"
                                    : "\(datedSelected.count) photo\(datedSelected.count == 1 ? "" : "s")"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Spacer()
                            if !activeDateShift.isZero {
                                Button("Reset") { resetDateShift() }
                                    .controlSize(.small)
                            }
                            Button("Shift Dates…") {
                                confirmDateShift = true
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(dateShiftPlan.isEmpty)
                        }
                    }
                }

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
                                Image(systemName: "magnifyingglass")
                            }
                            .disabled(placeQuery.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }

                    if !placeResults.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(placeResults.prefix(5)) { item in
                                Button {
                                    let targets = selected
                                    placeResults = []
                                    placeQuery = ""
                                    Task {
                                        await model.bulkSetLocation(
                                            latitude: item.coordinate.latitude,
                                            longitude: item.coordinate.longitude,
                                            place: item.placeInfo,
                                            for: targets
                                        )
                                    }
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

                    let geotaggedCount = selected.filter(\.hasLocation).count
                    if geotaggedCount > 0 {
                        HStack {
                            Text("\(geotaggedCount) of \(count) geotagged")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Remove Locations…", role: .destructive) {
                                confirmRemoveLocations = true
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            placeSearchTask?.cancel()
        }
        .sheet(isPresented: $showLocationPicker) {
            LocationPickerSheet(targetPhotos: selected)
                .environment(model)
        }
        .sheet(isPresented: $showGPXSheet) {
            GPXImportSheet(targetPhotos: selected)
                .environment(model)
        }
        .confirmationDialog(
            "Remove GPS coordinates from \(selected.filter(\.hasLocation).count) photos?",
            isPresented: $confirmRemoveLocations,
            titleVisibility: .visible
        ) {
            Button("Remove Locations", role: .destructive) {
                let targets = selected
                Task { await model.bulkRemoveLocation(for: targets) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Calls flickr.photos.geo.removeLocation on each geotagged photo in the selection.")
        }
        .onAppear {
            if let first = selected.first {
                targetVisibility = first.visibility
                if let lic = FlickrLicense(rawValue: first.license) {
                    targetLicense = lic
                }
            }
            syncReferenceDateIfNeeded()
        }
        .onChange(of: referencePhoto?.id) {
            syncReferenceDateIfNeeded()
        }
        .confirmationDialog(
            "Clear descriptions on \(descriptionChangeCount) photos?",
            isPresented: $confirmClearDescriptions,
            titleVisibility: .visible
        ) {
            Button("Clear Descriptions", role: .destructive) { applyDescription() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces existing descriptions with blank text on Flickr.")
        }
        .confirmationDialog(
            "Shift capture date by \(activeDateShift.summary) on \(dateShiftPlan.count) photo\(dateShiftPlan.count == 1 ? "" : "s")?",
            isPresented: $confirmDateShift,
            titleVisibility: .visible
        ) {
            Button("Shift Capture Dates") {
                let shift = activeDateShift
                let targets = selected
                Task {
                    await model.bulkShiftCaptureDate(shift, for: targets)
                    resetDateShift()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let sample = dateShiftPlan.first {
                Text("Calls flickr.photos.setDates on each photo. Example: \(formatWallClock(sample.oldDate)) → \(formatWallClock(sample.newDate)).")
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

    private func syncReferenceDateIfNeeded() {
        if let ref = referencePhoto, let taken = ref.dateTaken, referencePhotoID != ref.id {
            referencePhotoID = ref.id
            referenceDate = taken
        }
    }

    private func resetDateShift() {
        shiftDays = 0
        shiftHours = 0
        shiftMinutes = 0
        shiftSeconds = 0
        if let taken = referencePhoto?.dateTaken {
            referenceDate = taken
        }
    }

    private func runQuickPlaceSearch() {
        placeSearchTask?.cancel()
        let trimmed = placeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            placeResults = []
            return
        }
        isSearchingPlaces = true
        placeSearchTask = Task {
            let hits = await PlaceSearchService.search(query: trimmed)
            guard !Task.isCancelled else { return }
            placeResults = hits
            isSearchingPlaces = false
        }
    }

    private func toggleRemoveTag(_ tag: String) {
        var current = parsedRemoveTags
        if let idx = current.firstIndex(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            current.remove(at: idx)
        } else {
            current.append(tag)
        }
        removeTagText = current.joined(separator: ", ")
    }

    private func applyDescription() {
        let mode = descriptionMode
        let text = descriptionText
        let targets = selected
        Task {
            await model.bulkEditDescription(mode: mode, text: text, for: targets)
            descriptionText = ""
        }
    }
}

// MARK: - Single Photo Detail

struct PhotoDetailView: View {
    @Environment(AppModel.self) private var model
    let photo: Photo
    var onUnsavedDraft: (UnsavedPhotoDraft?) -> Void = { _ in }

    @State private var title = ""
    @State private var description = ""
    @State private var tagText = ""
    @State private var loadedPhoto: Photo?
    @State private var showSingleDateShift = false
    @State private var showLocationPicker = false
    @State private var confirmRemoveLocation = false

    /// Computes dirtiness against the live `photo` rather than a fragile flag, so
    /// switching photos never falsely enables Save and external updates stay in sync.
    private var hasUnsavedChanges: Bool {
        guard let loadedPhoto, loadedPhoto.id == photo.id else { return false }
        return title != photo.title
            || description != photo.description
            || FlickrTags.parse(tagText) != photo.tags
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

                editor
                Divider()
                facts
                Divider()
                locationSection
                Divider()
                VisionPanel(photo: photo)
                Divider()
                exifSection
            }
            .padding(14)
        }
        .task(id: photo.id) {
            stashUnsavedDraftIfNeeded(beforeSwitchingTo: photo)
            syncFields(from: photo)
            model.prefetchAdjacentPreviews(around: photo.id)
            async let exifTask: Void = model.loadExif(for: photo)
            async let placeTask: Void = model.loadPlaceInfo(for: photo)
            _ = await (exifTask, placeTask)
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
        .onDisappear {
            stashUnsavedDraftIfNeeded(beforeSwitchingTo: nil)
        }
        .onChange(of: photo.title) { oldValue, newValue in
            if title == oldValue { title = newValue }
        }
        .onChange(of: photo.description) { oldValue, newValue in
            if description == oldValue { description = newValue }
        }
        .onChange(of: photo.tags) { oldValue, newValue in
            if FlickrTags.parse(tagText) == oldValue {
                tagText = newValue.joined(separator: ", ")
            }
        }
    }

    private func stashUnsavedDraftIfNeeded(beforeSwitchingTo next: Photo?) {
        guard let prev = loadedPhoto, prev.id != next?.id else { return }
        let metaChanged = title != prev.title || description != prev.description
        let parsedTags = FlickrTags.parse(tagText)
        let tagsChanged = parsedTags != prev.tags
        guard metaChanged || tagsChanged else { return }

        onUnsavedDraft(UnsavedPhotoDraft(
            photoID: prev.id,
            displayTitle: prev.title.isEmpty ? "Untitled (\(prev.id))" : prev.title,
            title: metaChanged ? title : nil,
            description: metaChanged ? description : nil,
            tags: tagsChanged ? parsedTags : nil
        ))
    }

    private func syncFields(from photo: Photo) {
        loadedPhoto = photo
        title = photo.title
        description = photo.description
        tagText = photo.tags.joined(separator: ", ")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Metadata").font(.headline)

            TextField("Title", text: $title)
            TextField("Description", text: $description, axis: .vertical)
                .lineLimit(2...5)
            TextField("Tags, comma separated", text: $tagText, axis: .vertical)
                .lineLimit(1...4)

            Picker("Visibility", selection: Binding(
                get: { photo.visibility },
                set: { newValue in
                    guard newValue != photo.visibility else { return }
                    Task { await model.setVisibility(photoID: photo.id, visibility: newValue) }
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
                    let metaChanged = title != photo.title || description != photo.description
                    let parsedTags = FlickrTags.parse(tagText)
                    let tagsChanged = parsedTags != photo.tags
                    onUnsavedDraft(nil)
                    Task {
                        await model.saveMetadataAndTags(
                            photoID: photo.id,
                            title: metaChanged ? title : nil,
                            description: metaChanged ? description : nil,
                            tags: tagsChanged ? parsedTags : nil
                        )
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
    }

    private var facts: some View {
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

            if !photo.tags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tags (click to filter)").font(.caption).foregroundStyle(.secondary)
                    FlowLayout(spacing: 4) {
                        ForEach(photo.tags, id: \.self) { tag in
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

    @ViewBuilder
    private var locationSection: some View {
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

    @ViewBuilder
    private var exifSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("EXIF").font(.headline)
                if model.isLoadingExif { ProgressView().controlSize(.mini) }
            }
            if model.exifEntries.isEmpty && !model.isLoadingExif {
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
                .font(.callout)
            }
        }
    }

    /// The tags a photographer actually looks at first.
    private var highlights: [ExifEntry] {
        let wanted = ["Make", "Model", "LensModel", "Lens", "FocalLength", "FNumber",
                      "ExposureTime", "ISO", "ISOSpeedRatings", "ExposureProgram", "Flash", "WhiteBalance"]
        var seen = Set<String>()
        var result: [ExifEntry] = []
        for tag in wanted {
            guard let entry = model.exifEntries.first(where: { $0.tag == tag }), !seen.contains(tag) else { continue }
            seen.insert(tag)
            result.append(entry)
        }
        return result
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
                Button("Save Date") {
                    let shift = computedShift
                    isPresented = false
                    Task {
                        await model.bulkShiftCaptureDate(shift, for: [photo])
                    }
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
