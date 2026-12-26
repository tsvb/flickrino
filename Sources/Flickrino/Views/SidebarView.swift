import FlickrKit
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    var onNewAlbum: () -> Void
    var onBackupAlbum: (Album) -> Void = { _ in }

    @AppStorage("flickrino.albumSort") private var albumSort = AlbumSort.defaultOrder
    @State private var albumQuery = ""
    @State private var showAlbumSearch = false
    @State private var cachedAlbums: [Album] = []
    @State private var renaming: Album?
    @State private var deleting: Album?
    @State private var showDeleteAlbumConfirmation = false
    @State private var editingSmartView: SavedSmartView?
    @State private var showNewSmartViewSheet = false

    enum AlbumSort: String, CaseIterable, Identifiable {
        case defaultOrder = "Default order"
        case alphabetical = "Title (A–Z)"
        case mostItems = "Most items"
        var id: String { rawValue }
    }

    private func recomputeCachedAlbums() {
        let trimmed = albumQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = trimmed.isEmpty
            ? model.albums
            : model.albums.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }

        switch albumSort {
        case .defaultOrder:
            break
        case .alphabetical:
            list.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .mostItems:
            list.sort {
                $0.totalCount == $1.totalCount
                    ? $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                    : $0.totalCount > $1.totalCount
            }
        }
        cachedAlbums = list
    }

    var body: some View {
        List(selection: Binding(
            get: { model.source },
            set: { if let value = $0 { model.select(source: value) } }
        )) {
            Section("Library") {
                Label("Photostream", systemImage: "photo.on.rectangle.angled")
                    .tag(PhotoSource.photostream)
                Label("Not in an album", systemImage: "tray")
                    .tag(PhotoSource.notInAlbum)
            }

            Section("Workspace") {
                SidebarPlacesRow()
                    .tag(PhotoSource.places)

                SidebarDuplicatesRow()
                    .tag(PhotoSource.duplicates)

                SidebarTagsRow()
                    .tag(PhotoSource.tags)

                SidebarAIQueueRow()
                    .tag(PhotoSource.aiQueue)

                Label("Analytics", systemImage: "chart.bar.xaxis")
                    .tag(PhotoSource.analytics)
            }

            SidebarSmartViewsSection(
                onEditSmartView: { editingSmartView = $0 },
                onNewSmartView: { showNewSmartViewSheet = true }
            )

            Section {
                if showAlbumSearch {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Filter albums…", text: $albumQuery)
                            .textFieldStyle(.plain)
                            .font(.callout)
                        if !albumQuery.isEmpty {
                            Button { albumQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").accessibilityLabel("Clear album filter")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }

                ForEach(cachedAlbums) { album in
                    SidebarAlbumRow(
                        album: album,
                        model: model,
                        onBackUp: { onBackupAlbum(album) },
                        onRename: { renaming = album },
                        onDelete: {
                            deleting = album
                            showDeleteAlbumConfirmation = true
                        }
                    )
                    .equatable()
                    .tag(PhotoSource.album(album.id))
                }
            } header: {
                HStack(spacing: 6) {
                    Text("Albums (\(model.albums.count))")
                    Spacer()
                    Button {
                        showAlbumSearch.toggle()
                        if !showAlbumSearch { albumQuery = "" }
                    } label: {
                        Image(systemName: "magnifyingglass").accessibilityLabel("Filter albums")
                            .foregroundStyle(showAlbumSearch || !albumQuery.isEmpty ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Filter albums")

                    Menu {
                        ForEach(AlbumSort.allCases) { option in
                            Button {
                                albumSort = option
                            } label: {
                                Label(option.rawValue, systemImage: albumSort == option ? "checkmark" : "")
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down").accessibilityLabel("Sort albums")
                            .foregroundStyle(albumSort == .defaultOrder ? .secondary : Color.accentColor)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Sort albums")

                    SidebarNewAlbumButton(onNewAlbum: onNewAlbum)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { SidebarAccountFooter() }
        .onChange(of: model.albums, initial: true) { recomputeCachedAlbums() }
        .onChange(of: albumQuery) { recomputeCachedAlbums() }
        .onChange(of: albumSort) { recomputeCachedAlbums() }
        .sheet(item: $renaming) { album in
            RenameAlbumSheet(album: album)
        }
        .sheet(item: $editingSmartView) { saved in
            SmartViewEditorSheet(existing: saved)
        }
        .sheet(isPresented: $showNewSmartViewSheet) {
            SmartViewEditorSheet(
                existing: nil,
                initialFilter: model.effectiveFilter(for: model.source, base: model.filter)
            )
        }
        .confirmationDialog(
            "Delete the album \u{201C}\(deleting?.title ?? "")\u{201D}?",
            isPresented: $showDeleteAlbumConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Album", role: .destructive) {
                let target = deleting
                deleting = nil
                if let album = target {
                    Task { await model.deleteAlbum(album) }
                }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("Only the album is removed. Every photo in it stays in your photostream.")
        }
    }
}

// MARK: - Isolated Sidebar Rows & Controls

/// Compared by album alone, so switching views does not rebuild the row of every album. The closures
/// only set sidebar state, which makes one from an earlier evaluation equivalent.
private struct SidebarAlbumRow: View, Equatable {
    let album: Album
    let model: AppModel
    let onBackUp: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var isTargeted = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.album == rhs.album
    }

    var body: some View {
        HStack(spacing: 8) {
            RemoteImage(url: album.coverURL, maxPixelSize: 120)
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 1) {
                Text(album.title).lineLimit(1)
                Text("\(album.totalCount) item\(album.totalCount == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .background(
            isTargeted ? Color.accentColor.opacity(0.22) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .dropDestination(for: PhotoDragPayload.self) { payloads, _ in
            guard model.canWrite,
                  let ids = PhotoDragPayload.validatedIDs(from: payloads) else { return false }
            Task { await model.addPhotoIDs(ids, toAlbum: album) }
            return true
        } isTargeted: { targeted in
            isTargeted = targeted && model.canWrite
        }
        .contextMenu {
            SidebarAlbumMenu(
                album: album,
                model: model,
                onBackUp: onBackUp,
                onRename: onRename,
                onDelete: onDelete
            )
        }
    }
}

private struct SidebarAlbumMenu: View {
    let album: Album
    let model: AppModel
    let onBackUp: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button("Back Up Album…", action: onBackUp)
        Button("Rename…", action: onRename)
            .disabled(!model.canWrite)
        Button("Open on Flickr") {
            if let url = URLValidator.buildFlickrAlbumWebURL(
                userID: model.token?.userID ?? "",
                albumID: album.id
            ) {
                NSWorkspace.shared.open(url)
            }
        }
        Divider()
        Button("Delete Album…", role: .destructive, action: onDelete)
            .disabled(!model.canWrite)
    }
}

private struct SidebarPlacesRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            Label("Places", systemImage: "map")
            Spacer()
            if model.indexStats.geotaggedCount > 0 {
                Text(model.indexStats.geotaggedCount.formatted())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SidebarDuplicatesRow: View {
    @Environment(AppModel.self) private var model
    @Environment(ActivityProgressStore.self) private var activity

    var body: some View {
        HStack {
            Label("Duplicates", systemImage: "square.on.square")
            Spacer()
            if activity.isScanningDuplicates {
                ProgressView().controlSize(.mini)
            } else if !model.duplicateGroups.isEmpty {
                Text("\(model.duplicateGroups.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct SidebarTagsRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            Label("Tags", systemImage: "tag")
            Spacer()
            if !model.tagCounts.isEmpty {
                Text(model.tagCounts.count.formatted())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SidebarAIQueueRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let queue = model.visionQueue
        HStack {
            Label("AI Queue", systemImage: "sparkles")
            Spacer()
            if queue.isRunning || queue.activeCount > 0 {
                ProgressView()
                    .controlSize(.mini)
            }
            if queue.totalCount > 0 {
                Text("\(queue.completedCount)/\(queue.totalCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SidebarSmartViewsSection: View {
    @Environment(AppModel.self) private var model
    let onEditSmartView: (SavedSmartView) -> Void
    let onNewSmartView: () -> Void

    @ViewBuilder
    var body: some View {
        if model.isLocalIndexReady || !model.savedSmartViews.isEmpty || model.filter.isActive {
            Section {
                if model.filter.isActive {
                    Button {
                        let effective = model.effectiveFilter(for: model.source, base: model.filter)
                        let name = SavedSmartView.suggestedName(for: effective)
                        let icon = SavedSmartView.suggestedIcon(for: effective)
                        model.saveSmartView(name: name, icon: icon, filter: effective)
                    } label: {
                        Label("Save Search as Smart View", systemImage: "plus.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Save the active search and filters as a reusable Smart View")
                }

                ForEach(model.savedSmartViews) { saved in
                    Label(saved.name, systemImage: saved.icon)
                        .help(saved.summary)
                        .tag(PhotoSource.customSmart(saved.id))
                        .contextMenu {
                            Button("Edit Smart View…") {
                                onEditSmartView(saved)
                            }
                            Button("Duplicate") {
                                model.duplicateSavedSmartView(saved)
                            }
                            if !saved.filter.text.trimmingCharacters(in: .whitespaces).isEmpty {
                                Button("Copy Query") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(saved.filter.text, forType: .string)
                                }
                            }
                            Divider()
                            Button("Delete Smart View", role: .destructive) {
                                model.deleteSavedSmartView(id: saved.id)
                            }
                        }
                }

                if model.isLocalIndexReady {
                    ForEach(SmartView.allCases) { view in
                        Label(view.title, systemImage: view.systemImage)
                            .tag(PhotoSource.smart(view))
                    }
                }
            } header: {
                HStack {
                    Text("Smart Views")
                    Spacer()
                    Button(action: onNewSmartView) {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Create or save a custom Smart View")
                }
            }
        }
    }
}

private struct SidebarNewAlbumButton: View {
    @Environment(AppModel.self) private var model
    let onNewAlbum: () -> Void

    var body: some View {
        Button(action: onNewAlbum) {
            Image(systemName: "plus")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Create an album from the selected photos")
        .disabled(!model.canWrite || !model.hasSelection)
    }
}

private struct SidebarAccountFooter: View {
    @Environment(AppModel.self) private var model

    @ViewBuilder
    var body: some View {
        if let token = model.token {
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle.fill")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(token.username.isEmpty ? token.userID : token.username)
                        .font(.callout)
                        .lineLimit(1)
                    Text(model.permission.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

struct RenameAlbumSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let album: Album

    @State private var title = ""
    @State private var description = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Album").font(.headline)
            Form {
                TextField("Title", text: $title)
                TextField("Description", text: $description, axis: .vertical)
                    .lineLimit(3...6)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let newTitle = title == album.title ? nil : title
                    let newDescription = description == album.description ? nil : description
                    Task { await model.renameAlbum(album, title: newTitle, description: newDescription) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            title = album.title
            description = album.description
        }
    }
}

struct NewAlbumSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var description = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Album").font(.headline)
            Text("Flickr albums need at least one photo. The first of your \(model.selection.count) selected photo\(model.selection.count == 1 ? "" : "s") becomes the cover.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                TextField("Title", text: $title)
                TextField("Description", text: $description, axis: .vertical)
                    .lineLimit(3...6)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    let ids = model.selectedPhotos.map(\.id)
                    Task { await model.createAlbum(title: title, description: description, from: ids) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || model.selection.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

struct AddToAlbumSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Album.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add \(model.selection.count) photo\(model.selection.count == 1 ? "" : "s") to an album")
                .font(.headline)

            if model.albums.isEmpty {
                ContentUnavailableView("No albums yet", systemImage: "rectangle.stack", description: Text("Create one from the sidebar."))
                    .frame(height: 180)
            } else {
                List(model.albums, selection: $chosen) { album in
                    HStack(spacing: 8) {
                        RemoteImage(url: album.coverURL, maxPixelSize: 120)
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        Text(album.title)
                        Spacer()
                        Text("\(album.totalCount)")
                            .foregroundStyle(.secondary)
                    }
                    .tag(album.id)
                }
                .frame(height: 260)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    if let id = chosen, let album = model.albums.first(where: { $0.id == id }) {
                        Task { await model.addSelectedToAlbum(album) }
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(chosen == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

struct SmartViewEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let existing: SavedSmartView?
    var initialFilter: PhotoFilter = PhotoFilter()

    @State private var name = ""
    @State private var icon = "bookmark"
    @State private var workingFilter = PhotoFilter()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? "Save Smart View" : "Edit Smart View")
                .font(.headline)

            Form {
                TextField("Name", text: $name)
                TextField("Search query (e.g. camera:nikon year:2024 is:untagged)", text: $workingFilter.text)

                Picker("Media", selection: $workingFilter.media) {
                    ForEach(PhotoFilter.Media.allCases, id: \.self) { m in
                        Text(m.label).tag(m)
                    }
                }
                Picker("Location", selection: $workingFilter.geo) {
                    ForEach(PhotoFilter.Geo.allCases, id: \.self) { g in
                        Text(g.label).tag(g)
                    }
                }
                Picker("Visibility", selection: $workingFilter.privacy) {
                    ForEach(PhotoFilter.Privacy.allCases, id: \.self) { p in
                        Text(p.label).tag(p)
                    }
                }
                Picker("Sort", selection: $workingFilter.sort) {
                    Text("Default order").tag(PhotoFilter.Sort?.none)
                    ForEach(PhotoFilter.Sort.allCases, id: \.self) { s in
                        Text(s.label).tag(PhotoFilter.Sort?.some(s))
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Icon")
                        .font(.callout)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 30), spacing: 6)], spacing: 6) {
                        ForEach(SavedSmartView.availableIcons, id: \.self) { symbol in
                            Button {
                                icon = symbol
                            } label: {
                                Image(systemName: symbol).accessibilityLabel(symbol.replacingOccurrences(of: ".", with: " "))
                                    .frame(width: 28, height: 28)
                                    .background(
                                        icon == symbol ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.1),
                                        in: RoundedRectangle(cornerRadius: 6)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(icon == symbol ? Color.accentColor : Color.clear, lineWidth: 1.5)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(existing == nil ? "Save Smart View" : "Update") {
                    if var updated = existing {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.name = trimmed.isEmpty ? SavedSmartView.suggestedName(for: workingFilter) : trimmed
                        updated.icon = icon
                        updated.filter = workingFilter
                        model.updateSavedSmartView(updated)
                    } else {
                        model.saveSmartView(name: name, icon: icon, filter: workingFilter)
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!workingFilter.isActive && name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            if let existing {
                name = existing.name
                icon = existing.icon
                workingFilter = existing.filter
            } else {
                workingFilter = initialFilter
                name = SavedSmartView.suggestedName(for: initialFilter)
                icon = SavedSmartView.suggestedIcon(for: initialFilter)
            }
        }
    }
}
