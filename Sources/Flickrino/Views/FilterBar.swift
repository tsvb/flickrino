import FlickrKit
import SwiftUI

/// The filter and sort strip above the grid.
///
/// Each control is a menu that shows its current value and highlights when set,
/// so the active query is readable at a glance without opening anything.
struct FilterBar: View {
    @Environment(AppModel.self) private var model
    @State private var showDates = false
    @State private var showTags = false
    @State private var showSaveSmartView = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                FlowLayout(spacing: 6) {
                    sortMenu
                    datesButton
                    tagsButton
                    mediaMenu
                    geoMenu
                    privacyMenu
                    if !model.usesLocalIndex(for: model.source) {
                        contentTypeMenu
                    }

                    if !model.filter.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button {
                            model.searchText = ""
                            model.filter.text = ""
                            model.applyFilter()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "magnifyingglass")
                                Text(model.filter.text).lineLimit(1)
                                Image(systemName: "xmark").font(.system(size: 9))
                            }
                            .font(.callout)
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if let activeSaved = model.activeSavedSmartView {
                        HStack(spacing: 4) {
                            Image(systemName: activeSaved.icon)
                            Text(activeSaved.summary)
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                        .help("Saved Smart View criteria: \(activeSaved.summary)")
                    }

                    if model.filter.isActive {
                        Button {
                            showSaveSmartView.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bookmark.fill")
                                Text("Save Smart View")
                            }
                            .font(.callout)
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Save this query and filter combination to the sidebar")
                        .popover(isPresented: $showSaveSmartView, arrowEdge: .bottom) {
                            SaveSmartViewPopover(isPresented: $showSaveSmartView)
                                .environment(model)
                        }

                        Button("Clear (\(model.filter.activeCount))", systemImage: "xmark.circle") {
                            model.clearFilter()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }
                }

                Spacer(minLength: 4)

                FilterBarSyncIndicator()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            if let note = capabilityNote {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text(note)
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
        }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// Only shown before the local SQLite index is populated (once indexed, every view supports every filter).
    private var capabilityNote: String? {
        var notes: [String] = []
        let ignored = model.ignoredFilters
        if !ignored.isEmpty {
            notes.append("This view can't filter by \(ignored.formatted(.list(type: .and))) — Flickr doesn't offer it here.")
        }
        if model.sortIsClientSide {
            let loaded = model.photos.count
            notes.append(
                loaded < model.totalPhotos
                    ? "Sorting the \(loaded) loaded of \(model.totalPhotos) — scroll to load the rest for a true order."
                    : "Sorted locally; all \(loaded) are loaded."
            )
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    // MARK: - Controls

    private var sortMenu: some View {
        Menu {
            Button {
                model.filter.sort = nil
                model.applyFilter()
            } label: {
                Label("Default order", systemImage: model.filter.sort == nil ? "checkmark" : "")
            }
            Divider()
            ForEach(PhotoFilter.Sort.allCases, id: \.self) { option in
                Button {
                    model.filter.sort = option
                    model.applyFilter()
                } label: {
                    Label(option.label, systemImage: model.filter.sort == option ? "checkmark" : "")
                }
            }
        } label: {
            chip(
                icon: "arrow.up.arrow.down",
                text: model.filter.sort?.shortLabel ?? "Sort",
                active: model.filter.sort != nil
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var datesButton: some View {
        Button {
            showDates.toggle()
        } label: {
            chip(icon: "calendar", text: dateLabel, active: hasDateRange)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showDates, arrowEdge: .bottom) {
            DateRangePopover(filter: model.filter)
                .environment(model)
        }
    }

    private var hasDateRange: Bool {
        model.filter.takenFrom != nil || model.filter.takenTo != nil
            || model.filter.uploadedFrom != nil || model.filter.uploadedTo != nil
    }

    private var dateLabel: String {
        let filter = model.filter
        func format(_ date: Date) -> String { date.formatted(.dateTime.year().month(.abbreviated).day()) }

        if let from = filter.takenFrom, let to = filter.takenTo {
            return "\(format(from)) – \(format(to))"
        }
        if let from = filter.takenFrom { return "After \(format(from))" }
        if let to = filter.takenTo { return "Before \(format(to))" }
        if filter.uploadedFrom != nil || filter.uploadedTo != nil { return "Upload date" }
        return "Dates"
    }

    private var tagsButton: some View {
        Button {
            showTags.toggle()
        } label: {
            chip(
                icon: "tag",
                text: model.filter.tags.isEmpty
                    ? "Tags"
                    : model.filter.tags.count == 1
                        ? model.filter.tags[0]
                        : "\(model.filter.tags.count) tags",
                active: !model.filter.tags.isEmpty
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showTags, arrowEdge: .bottom) {
            TagFilterPopover()
                .environment(model)
        }
    }

    private var mediaMenu: some View {
        picker(icon: "film", current: model.filter.media, options: PhotoFilter.Media.allCases,
               label: \.label, isDefault: { $0 == .all }, defaultText: "Media") { value in
            model.filter.media = value
            model.applyFilter()
        }
    }

    private var geoMenu: some View {
        picker(icon: "mappin.and.ellipse", current: model.filter.geo, options: PhotoFilter.Geo.allCases,
               label: \.label, isDefault: { $0 == .any }, defaultText: "Location") { value in
            model.filter.geo = value
            model.applyFilter()
        }
    }

    private var privacyMenu: some View {
        picker(icon: "lock", current: model.filter.privacy, options: PhotoFilter.Privacy.allCases,
               label: \.label, isDefault: { $0 == .any }, defaultText: "Visibility") { value in
            model.filter.privacy = value
            model.applyFilter()
        }
    }

    /// Content type is the one multi-select — you're usually excluding screenshots
    /// rather than picking a single kind.
    private var contentTypeMenu: some View {
        Menu {
            ForEach(PhotoFilter.ContentType.allCases, id: \.self) { type in
                Button {
                    if model.filter.contentTypes.contains(type) {
                        if model.filter.contentTypes.count > 1 {
                            model.filter.contentTypes.remove(type)
                        }
                    } else {
                        model.filter.contentTypes.insert(type)
                    }
                    model.applyFilter()
                } label: {
                    Label(type.label, systemImage: model.filter.contentTypes.contains(type) ? "checkmark" : "")
                }
            }
            Divider()
            Button("Include all") {
                model.filter.contentTypes = Set(PhotoFilter.ContentType.allCases)
                model.applyFilter()
            }
        } label: {
            let all = model.filter.contentTypes.count == PhotoFilter.ContentType.allCases.count
            chip(
                icon: "photo.stack",
                text: all ? "Kind" : "\(model.filter.contentTypes.count) kinds",
                active: !all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Building blocks

    private func picker<Value: Hashable>(
        icon: String,
        current: Value,
        options: [Value],
        label: KeyPath<Value, String>,
        isDefault: @escaping (Value) -> Bool,
        defaultText: String,
        onSelect: @escaping (Value) -> Void
    ) -> some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button {
                    onSelect(option)
                } label: {
                    Label(option[keyPath: label], systemImage: current == option ? "checkmark" : "")
                }
            }
        } label: {
            chip(
                icon: icon,
                text: isDefault(current) ? defaultText : current[keyPath: label],
                active: !isDefault(current)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func chip(icon: String, text: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(text).lineLimit(1)
        }
        .font(.callout)
        .foregroundStyle(active ? Color.accentColor : .secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            active ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.10),
            in: Capsule()
        )
    }
}

// MARK: - Sync Indicator

/// Isolated child view reading `SyncStatusStore` so background index sync ticks
/// never rebuild `FilterBar`'s filter menus or `FlowLayout`.
private struct FilterBarSyncIndicator: View {
    @Environment(AppModel.self) private var model
    @Environment(SyncStatusStore.self) private var syncStatus
    @State private var showSearchHelp = false

    var body: some View {
        HStack(spacing: 6) {
            if syncStatus.isSyncingIndex {
                ProgressView()
                    .controlSize(.mini)
                if let label = syncStatus.syncStatusLabel {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if model.isLocalIndexReady {
                if let ms = model.lastSearchDurationMs, model.filter.isActive {
                    Text(ms < 1 ? "<1 ms" : String(format: "%.0f ms", ms))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Button {
                    showSearchHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle").accessibilityLabel("Search help")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Search syntax and power-user filters")
                .accessibilityLabel("Search help")
                .popover(isPresented: $showSearchHelp, arrowEdge: .bottom) {
                    SearchHelpPopover()
                        .environment(model)
                }
            }
        }
        .fixedSize()
    }
}

// MARK: - Popovers

private struct SearchHelpPopover: View {
    @Environment(AppModel.self) private var model

    private let quickTokens: [(group: String, items: [(token: String, hint: String)])] = [
        ("Curation", [
            ("is:untagged", "No tags"),
            ("is:no-description", "Missing description"),
            ("is:not-in-album", "Not in any album"),
            ("is:private", "Private photos"),
            ("is:analyzed", "Has AI Vision"),
        ]),
        ("Camera & EXIF", [
            ("camera:nikon", "Camera match"),
            ("lens:50mm", "Lens match"),
            ("iso:>=1600", "High ISO"),
            ("f:<=2.8", "Wide aperture"),
            ("focal:>=85", "Telephoto"),
        ]),
        ("Places & Dates", [
            ("place:kyoto", "Place match"),
            ("country:japan", "Country match"),
            ("year:2024", "Capture year"),
            ("views:>=100", "Popular"),
            ("is:portrait", "Vertical"),
            ("is:landscape", "Horizontal"),
            ("-wedding", "Exclude term"),
        ]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Local Full-Text Search")
                .font(.headline)
            Text("Searches titles, descriptions, tags, EXIF, and AI Vision locally across all \(model.indexStats.photoCount.formatted()) indexed photos. Click any token to add it:")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(quickTokens, id: \.group) { section in
                VStack(alignment: .leading, spacing: 4) {
                    Text(section.group)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    FlowLayout(spacing: 4) {
                        ForEach(section.items, id: \.token) { item in
                            Button {
                                model.appendSearchToken(item.token)
                            } label: {
                                Text(item.token)
                                    .font(.caption.monospaced())
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help(item.hint)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

private struct DateRangePopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var basis: Basis
    /// Kept here until Apply, so the grid never disagrees with the filter that is shown.
    @State private var draft: PhotoFilter

    init(filter: PhotoFilter) {
        _draft = State(initialValue: filter)
        let isUploadOnly = filter.takenFrom == nil && filter.takenTo == nil
            && (filter.uploadedFrom != nil || filter.uploadedTo != nil)
        _basis = State(initialValue: isUploadOnly ? .uploaded : .taken)
    }

    enum Basis: String, CaseIterable {
        case taken = "Capture date"
        case uploaded = "Upload date"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $basis) {
                ForEach(Basis.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if basis == .taken {
                bound("From", date: $draft.takenFrom)
                bound("To", date: $draft.takenTo)
                Text("Capture date comes from EXIF. Flickr falls back to the upload time when a photo has none, so scans and screenshots can sort oddly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 260)
            } else {
                bound("From", date: $draft.uploadedFrom)
                bound("To", date: $draft.uploadedTo)
            }

            HStack {
                Button("Clear") {
                    draft = PhotoFilter()
                    apply()
                }
                Spacer()
                Button("Apply") { apply() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 290)
    }

    private func apply() {
        model.filter.takenFrom = draft.takenFrom
        model.filter.takenTo = draft.takenTo
        model.filter.uploadedFrom = draft.uploadedFrom
        model.filter.uploadedTo = draft.uploadedTo
        model.applyFilter()
        dismiss()
    }

    private func bound(_ label: String, date: Binding<Date?>) -> some View {
        HStack {
            Toggle(isOn: Binding(
                get: { date.wrappedValue != nil },
                set: { date.wrappedValue = $0 ? Date() : nil }
            )) {
                Text(label).frame(width: 40, alignment: .leading)
            }
            .toggleStyle(.checkbox)

            DatePicker(
                "",
                selection: Binding(get: { date.wrappedValue ?? Date() }, set: { date.wrappedValue = $0 }),
                displayedComponents: .date
            )
            .labelsHidden()
            .disabled(date.wrappedValue == nil)
        }
    }
}

private struct TagFilterPopover: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    private func matchingTags(in pool: [TagCount]) -> [TagCount] {
        guard !pool.isEmpty else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let search = trimmed.hasPrefix("-") ? String(trimmed.dropFirst()) : trimmed
        let activeSet = Set(model.filter.tags)
        let limit = 60

        var result: [TagCount] = []
        result.reserveCapacity(min(limit, pool.count))

        for item in pool {
            if activeSet.contains(item.tag) || activeSet.contains("-\(item.tag)") {
                continue
            }
            if !search.isEmpty, !item.tag.localizedCaseInsensitiveContains(search) {
                continue
            }
            result.append(item)
            if result.count >= limit {
                break
            }
        }
        return result
    }

    var body: some View {
        @Bindable var model = model
        let pool: [TagCount] = model.tagCounts.isEmpty
            ? model.availableTags.map { TagCount(tag: $0, count: 0) }
            : model.tagCounts
        let matches = matchingTags(in: pool)

        VStack(alignment: .leading, spacing: 10) {
            if !model.filter.tags.isEmpty {
                FlowLayout(spacing: 4) {
                    ForEach(model.filter.tags, id: \.self) { tag in
                        let excluded = tag.hasPrefix("-")
                        Button {
                            model.filter.tags.removeAll { $0 == tag }
                            model.applyFilter()
                        } label: {
                            HStack(spacing: 3) {
                                Text(tag)
                                Image(systemName: "xmark").font(.system(size: 8)).accessibilityLabel("Remove")
                            }
                            .font(.caption)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                (excluded ? Color.orange : Color.accentColor).opacity(0.18),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Picker("Match", selection: $model.filter.tagMode) {
                    ForEach(PhotoFilter.TagMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .onChange(of: model.filter.tagMode) { model.applyFilter() }
                Divider()
            }

            TextField("Filter tags (prefix - to exclude, ⏎ to add)", text: $query)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed != "-" else { return }
                    if !model.filter.tags.contains(trimmed) {
                        model.filter.tags.append(trimmed)
                    }
                    query = ""
                    model.applyFilter()
                }

            if pool.isEmpty {
                Text("No tags loaded yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { item in
                            Button {
                                let exclude = query.trimmingCharacters(in: .whitespaces).hasPrefix("-")
                                let value = exclude ? "-\(item.tag)" : item.tag
                                if !model.filter.tags.contains(value) {
                                    model.filter.tags.append(value)
                                }
                                query = ""
                                model.applyFilter()
                            } label: {
                                HStack {
                                    Text(item.tag)
                                    Spacer()
                                    if item.count > 0 {
                                        Text("\(item.count)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 3)
                                .padding(.horizontal, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 180)
            }

            Text("\(pool.count.formatted()) tags in your library")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 290)
    }
}

private struct SaveSmartViewPopover: View {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool

    @State private var name = ""
    @State private var icon = "bookmark"

    private var effectiveFilter: PhotoFilter {
        model.effectiveFilter(for: model.source, base: model.filter)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Save Search as Smart View")
                .font(.headline)

            Text(SavedSmartView(name: "", filter: effectiveFilter).summary)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)

            TextField("Smart View name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 28), spacing: 5)], spacing: 5) {
                ForEach(SavedSmartView.availableIcons.prefix(12), id: \.self) { symbol in
                    Button {
                        icon = symbol
                    } label: {
                        Image(systemName: symbol).accessibilityLabel(symbol.replacingOccurrences(of: ".", with: " "))
                            .font(.callout)
                            .frame(width: 26, height: 26)
                            .background(
                                icon == symbol ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(icon == symbol ? Color.accentColor : Color.clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(icon == symbol ? .isSelected : [])
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Save") { commit() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            let eff = effectiveFilter
            name = SavedSmartView.suggestedName(for: eff)
            icon = SavedSmartView.suggestedIcon(for: eff)
        }
    }

    private func commit() {
        model.saveSmartView(name: name, icon: icon, filter: effectiveFilter)
        isPresented = false
    }
}
