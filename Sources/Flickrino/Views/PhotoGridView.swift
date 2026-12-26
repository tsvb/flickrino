import FlickrKit
import SwiftUI

private extension PhotoSource {
    var isAlbum: Bool {
        if case .album = self { return true }
        return false
    }
}

struct PhotoGridView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("flickrino.thumbnailSize") private var thumbnailSize: Double = 150
    @AppStorage("flickrino.showSuggestedShoots") private var showSuggestedShoots = true
    @AppStorage("flickrino.shootGapHours") private var shootGapHours: Double = 6.0
    @State private var anchorPhotoID: String?
    @State private var cursorPhotoID: String?
    @State private var dropTargetPhotoID: String?
    @State private var gridWidth: CGFloat = 800
    @State private var suggestedShoots: [PhotoShoot] = []
    @State private var prefetchCoalesceTask: Task<Void, Never>?
    @State private var pendingPrefetchMaxIndex: Int?
    @State private var requestedLoadMoreAtCount: Int?
    @State private var pendingAlbumRemoval: PendingAlbumRemoval?
    @State private var showRemoveFromAlbumConfirmation = false
    @FocusState private var isGridFocused: Bool

    var onRequestDelete: () -> Void = {}

    private struct PendingAlbumRemoval {
        let album: Album
        let photoIDs: Set<String>
    }

    private var canReorderInAlbum: Bool {
        model.canWrite
            && !model.filter.isActive
            && model.source.isAlbum
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: thumbnailSize, maximum: thumbnailSize * 1.6), spacing: 8)]
    }

    /// Matches `GridItem(.adaptive(minimum: thumbnailSize, ...), spacing: 8)` with 12pt padding.
    private var columnCount: Int {
        let available = max(1, gridWidth - 24)
        return max(1, Int((available + 8) / (thumbnailSize + 8)))
    }

    /// Switches from 150px square (`_q`) to 320px (`_n`) when zoomed in, keeping
    /// the cached 150px thumbnail as an instant placeholder while upgrading.
    private var preferredGridSize: PhotoSize {
        thumbnailSize > 165 ? .small : .thumbnail
    }

    private var preferredMaxPixels: Int {
        thumbnailSize > 165 ? 640 : 320
    }

    var body: some View {
        Group {
            if model.isLoadingPhotos && model.photos.isEmpty {
                ProgressView("Loading photos…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.photos.isEmpty, let error = model.photoLoadError {
                ContentUnavailableView {
                    Label("Couldn't load photos", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") {
                        model.schedulePhotoLoad(reset: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if model.photos.isEmpty && !model.hasLoadedPhotos {
                ProgressView("Loading your library…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.photos.isEmpty {
                ContentUnavailableView(
                    "Nothing here",
                    systemImage: "photo.on.rectangle",
                    description: emptyDescription
                )
            } else {
                grid
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { FilterBar() }
        .safeAreaInset(edge: .bottom) { statusBar }
        .onChange(of: model.source) {
            anchorPhotoID = nil
            cursorPhotoID = nil
            requestedLoadMoreAtCount = nil
            cancelCoalescedPrefetch()
        }
        .task(id: shootRefreshKey) {
            await refreshSuggestedShoots()
        }
        .onChange(of: model.filter) {
            anchorPhotoID = nil
            cursorPhotoID = nil
            requestedLoadMoreAtCount = nil
            cancelCoalescedPrefetch()
        }
        .onChange(of: model.photos.count) {
            requestedLoadMoreAtCount = nil
        }
        .onChange(of: model.isLoadingMore) { _, loading in
            if !loading {
                requestedLoadMoreAtCount = nil
            }
        }
        .onDisappear {
            cancelCoalescedPrefetch()
            ImageStore.shared.cancelPrefetch(scope: .grid)
        }
        .confirmationDialog(
            "Remove \(pendingAlbumRemoval?.photoIDs.count ?? 0) photo\((pendingAlbumRemoval?.photoIDs.count ?? 0) == 1 ? "" : "s") from \u{201C}\(pendingAlbumRemoval?.album.title ?? "")\u{201D}?",
            isPresented: $showRemoveFromAlbumConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove from Album", role: .destructive) {
                let pending = pendingAlbumRemoval
                pendingAlbumRemoval = nil
                guard let pending,
                      model.source == .album(pending.album.id),
                      !pending.photoIDs.isEmpty else { return }
                model.selection = pending.photoIDs
                Task { await model.removeSelectedFromCurrentAlbum() }
            }
            Button("Cancel", role: .cancel) {
                pendingAlbumRemoval = nil
            }
        } message: {
            Text("The photos will stay in your photostream and any other albums they belong to.")
        }
        .onChange(of: model.lightboxPhotoID) { _, newValue in
            // Restore grid keyboard focus as soon as the Lightbox closes.
            if newValue == nil {
                isGridFocused = true
                if let selected = model.singleSelectedPhoto {
                    cursorPhotoID = selected.id
                    anchorPhotoID = selected.id
                }
            }
        }
    }

    private var emptyDescription: Text {
        if model.filter.isActive {
            return Text("No photos matched these filters.")
        }
        if model.syncStatus.isSyncingIndex, !model.usesLocalIndex(for: model.source) {
            return Text("Your library is still being read from Flickr. Photos appear here once that finishes.")
        }
        switch model.source {
        case .notInAlbum: return Text("Every photo is filed in at least one album.")
        default: return Text("This view has no photos yet.")
        }
    }

    private var shootRefreshKey: String {
        guard model.source == .notInAlbum, showSuggestedShoots else { return "off" }
        if model.usesLocalIndex(for: model.source) {
            return "local-\(model.totalPhotos)-\(shootGapHours)-\(model.indexStats.placeIndexedCount)"
        }
        return "remote-\(model.photos.count)-\(model.totalPhotos)-\(shootGapHours)"
    }

    private func refreshSuggestedShoots() async {
        guard model.source == .notInAlbum, showSuggestedShoots else {
            if model.source != .notInAlbum {
                suggestedShoots = []
            }
            return
        }
        let opts = ShootClusterer.Options(
            maxTimeGapHours: shootGapHours,
            maxLocationJumpKm: 40.0,
            minPhotosPerShoot: 3
        )
        let shoots = await model.suggestedUnfiledShoots(options: opts)
        guard !Task.isCancelled else { return }
        suggestedShoots = shoots
    }

    private func cancelCoalescedPrefetch() {
        prefetchCoalesceTask?.cancel()
        prefetchCoalesceTask = nil
        pendingPrefetchMaxIndex = nil
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.source == .notInAlbum && (!showSuggestedShoots || !suggestedShoots.isEmpty) {
                    suggestedShootsStrip
                }

                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(model.photos) { photo in
                        PhotoGridCell(
                            photo: photo,
                            isSelected: model.selection.contains(photo.id),
                            isDropTarget: dropTargetPhotoID == photo.id,
                            size: preferredGridSize,
                            maxPixelSize: preferredMaxPixels,
                            model: model,
                            dragIDs: { dragPhotoIDs(for: photo) },
                            onTap: {
                                isGridFocused = true
                                handleTap(photo: photo)
                            },
                            onDrop: { payloads in
                                guard canReorderInAlbum,
                                      let ids = PhotoDragPayload.validatedIDs(from: payloads) else { return false }
                                Task { await model.reorderCurrentAlbum(moving: ids, before: photo.id) }
                                return true
                            },
                            onDropTargeted: { targeted in
                                if canReorderInAlbum {
                                    dropTargetPhotoID = targeted ? photo.id : (dropTargetPhotoID == photo.id ? nil : dropTargetPhotoID)
                                }
                            },
                            onRemoveFromAlbum: { album in removeFromAlbum(photo, album: album) }
                        )
                        .equatable()
                        .id(photo.id)
                        .onAppear { handleAppear(photo: photo) }
                    }
                }
                .padding(12)

                if model.isLoadingMore {
                    ProgressView().padding(.bottom, 16)
                } else if model.page < model.totalPages {
                    Button("Load more") {
                        model.schedulePhotoLoad(reset: false)
                    }
                    .padding(.bottom, 16)
                }
            }
            .fillsAvailableSpace()
            .background(Color(nsColor: .textBackgroundColor))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            .focusable()
            .focusEffectDisabled()
            .focused($isGridFocused)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                let delta: Int
                switch press.key {
                case .leftArrow: delta = -1
                case .rightArrow: delta = 1
                case .upArrow: delta = -columnCount
                case .downArrow: delta = columnCount
                default: return .ignored
                }
                moveSelection(by: delta, extend: press.modifiers.contains(.shift), scrollProxy: proxy)
                return .handled
            }
            .onKeyPress(keys: [.space, .return]) { _ in
                guard !model.photos.isEmpty else { return .ignored }
                model.openLightbox()
                return .handled
            }
            .onKeyPress(.escape) {
                guard !model.selection.isEmpty else { return .ignored }
                model.selection = []
                return .handled
            }
            .onKeyPress(keys: [.delete, .deleteForward]) { press in
                guard press.modifiers.contains(.command),
                      model.canDelete,
                      !model.selection.isEmpty else { return .ignored }
                onRequestDelete()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "aA")) { press in
                guard press.modifiers == .command else { return .ignored }
                model.selection = Set(model.photos.map(\.id))
                return .handled
            }
        }
    }

    private func moveSelection(by delta: Int, extend: Bool, scrollProxy: ScrollViewProxy) {
        guard !model.photos.isEmpty else { return }

        let currentIndex: Int
        if let cursorID = cursorPhotoID,
           let idx = model.photoIndex(for: cursorID) {
            currentIndex = idx
        } else if let selectedID = model.singleSelectedPhoto?.id ?? model.selectedPhotos.last?.id,
                  let idx = model.photoIndex(for: selectedID) {
            currentIndex = idx
        } else {
            let first = model.photos[0]
            model.selection = [first.id]
            anchorPhotoID = first.id
            cursorPhotoID = first.id
            withAnimation(.easeOut(duration: 0.12)) { scrollProxy.scrollTo(first.id) }
            return
        }

        let targetIndex = min(max(currentIndex + delta, 0), model.photos.count - 1)
        let targetPhoto = model.photos[targetIndex]
        cursorPhotoID = targetPhoto.id

        if extend,
           let anchorID = anchorPhotoID,
           let anchorIdx = model.photoIndex(for: anchorID) {
            let range = anchorIdx <= targetIndex ? anchorIdx...targetIndex : targetIndex...anchorIdx
            model.selection = Set(model.photos[range].map(\.id))
        } else {
            model.selection = [targetPhoto.id]
            anchorPhotoID = targetPhoto.id
        }

        withAnimation(.easeOut(duration: 0.12)) {
            scrollProxy.scrollTo(targetPhoto.id)
        }
    }

    private func handleAppear(photo: Photo) {
        guard let index = model.photoIndex(for: photo.id) else { return }

        // Coalesce viewport scroll prefetching into a single ~40ms batch rather than
        // cancelling and restarting prefetch on every appearing cell.
        if let currentMax = pendingPrefetchMaxIndex {
            if index > currentMax {
                pendingPrefetchMaxIndex = index
            }
        } else {
            pendingPrefetchMaxIndex = index
        }
        if prefetchCoalesceTask == nil {
            prefetchCoalesceTask = Task {
                try? await Task.sleep(for: .milliseconds(40))
                defer {
                    prefetchCoalesceTask = nil
                    pendingPrefetchMaxIndex = nil
                }
                guard !Task.isCancelled, let maxIndex = pendingPrefetchMaxIndex else { return }
                let prefetchStart = maxIndex + 12
                let prefetchEnd = min(model.photos.count, prefetchStart + 24)
                guard prefetchStart < prefetchEnd else { return }
                let size = preferredGridSize
                let maxPixels = preferredMaxPixels
                let urls = model.photos[prefetchStart..<prefetchEnd].compactMap { $0.url(size: size) }
                ImageStore.shared.prefetch(urls: urls, maxPixelSize: maxPixels, scope: .grid)
            }
        }

        // Page in more well before the user reaches the bottom (and resilient to short pages).
        let threshold = max(0, model.photos.count - 24)
        if index >= threshold,
           model.page < model.totalPages,
           !model.isLoadingMore,
           !model.isLoadingPhotos,
           requestedLoadMoreAtCount != model.photos.count {
            requestedLoadMoreAtCount = model.photos.count
            model.schedulePhotoLoad(reset: false)
        }
    }

    /// Plain click selects, ⌘-click toggles, ⇧-click extends from the last anchor —
    /// the same conventions as Finder.
    private func handleTap(photo: Photo) {
        guard let index = model.photoIndex(for: photo.id) else { return }
        let modifiers = NSEvent.modifierFlags

        if modifiers.contains(.command) {
            if model.selection.contains(photo.id) {
                model.selection.remove(photo.id)
            } else {
                model.selection.insert(photo.id)
                anchorPhotoID = photo.id
                cursorPhotoID = photo.id
            }
        } else if modifiers.contains(.shift),
                  let anchorID = anchorPhotoID,
                  let anchor = model.photoIndex(for: anchorID) {
            let range = anchor <= index ? anchor...index : index...anchor
            model.selection.formUnion(model.photos[range].map(\.id))
            cursorPhotoID = photo.id
        } else {
            model.selection = [photo.id]
            anchorPhotoID = photo.id
            cursorPhotoID = photo.id
        }
    }

    private func removeFromAlbum(_ photo: Photo, album: Album) {
        if !model.selection.contains(photo.id) { model.selection = [photo.id] }
        let targets = model.selection
        if targets.count > 1 {
            pendingAlbumRemoval = PendingAlbumRemoval(album: album, photoIDs: targets)
            showRemoveFromAlbumConfirmation = true
        } else {
            Task { await model.removeSelectedFromCurrentAlbum() }
        }
    }

    private func dragPhotoIDs(for photo: Photo) -> [String] {
        if model.selection.contains(photo.id) && model.selection.count > 1 {
            return model.selectedPhotos.map(\.id)
        }
        return [photo.id]
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Button("Select All") { model.selection = Set(model.photos.map(\.id)) }
                .buttonStyle(.link)
            Button("Deselect") { model.selection = [] }
                .buttonStyle(.link)
                .disabled(model.selection.isEmpty)

            if !model.selection.isEmpty {
                Divider().frame(height: 12)
                Button("Quick Look") { model.openLightbox() }
                    .buttonStyle(.link)
                    .help("View selected photo full size (Space)")
                if model.selection.count >= 2 {
                    Button("Compare 2-Up") {
                        let chosen = model.selectedPhotos
                        guard chosen.count >= 2 else { return }
                        model.openLightboxCompare(primaryID: chosen[0].id, secondaryID: chosen[1].id, in: chosen)
                    }
                    .buttonStyle(.link)
                    .help("Compare selected photos side-by-side with synced zoom & pan")
                }
            }

            if canReorderInAlbum {
                Text("Drag to reorder or drop onto a sidebar album")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer()

            Image(systemName: "photo").font(.caption2).foregroundStyle(.secondary)
            Slider(value: $thumbnailSize, in: 90...280).frame(width: 120)
            Image(systemName: "photo.fill").foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private var suggestedShootsStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showSuggestedShoots.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showSuggestedShoots ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Label(
                            showSuggestedShoots || !suggestedShoots.isEmpty
                                ? "Suggested Shoots (\(suggestedShoots.count))"
                                : "Suggested Shoots",
                            systemImage: "sparkles.rectangle.stack"
                        )
                        .font(.callout.weight(.semibold))
                    }
                }
                .buttonStyle(.plain)

                Text("Auto-grouped by capture time & GPS")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                if showSuggestedShoots {
                    Picker("Gap", selection: $shootGapHours) {
                        Text("4h gap").tag(4.0)
                        Text("6h gap").tag(6.0)
                        Text("12h gap").tag(12.0)
                        Text("24h gap").tag(24.0)
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 92)
                }
            }

            if showSuggestedShoots {
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 10) {
                        ForEach(suggestedShoots) { shoot in
                            SuggestedShootCard(
                                shoot: shoot,
                                canWrite: model.canWrite,
                                onSelect: {
                                    let ids = Set(shoot.photos.map(\.id))
                                    Task { await model.select(photoIDs: ids) }
                                },
                                onCreateAlbum: { albumTitle in
                                    let ids = shoot.photos.map(\.id)
                                    Task {
                                        await model.createAlbum(title: albumTitle, description: "", from: ids)
                                        await refreshSuggestedShoots()
                                    }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.background.secondary)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct SuggestedShootCard: View {
    let shoot: PhotoShoot
    let canWrite: Bool
    let onSelect: () -> Void
    let onCreateAlbum: (String) -> Void

    @State private var showTitlePopover = false
    @State private var albumTitle = ""

    private var previewPhotos: [Photo] {
        let list = shoot.photos
        if list.count <= 3 { return list }
        return [list[0], list[list.count / 2], list[list.count - 1]]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 3-photo strip collage
            HStack(spacing: 3) {
                ForEach(previewPhotos) { photo in
                    RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 160)
                        .frame(width: 68, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(shoot.suggestedTitle)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text("\(shoot.photos.count) photos")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if shoot.placeLabel != nil {
                        Text("· \(shoot.dateRangeLabel)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }

            HStack(spacing: 6) {
                Button("Select") { onSelect() }
                    .controlSize(.small)

                Spacer()

                Button {
                    albumTitle = shoot.suggestedTitle
                    showTitlePopover = true
                } label: {
                    Label("Create Album", systemImage: "rectangle.stack.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canWrite)
                .popover(isPresented: $showTitlePopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Create Album from Shoot")
                            .font(.headline)
                        Text("Files all \(shoot.photos.count) photos into a new Flickr album.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Album title", text: $albumTitle)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commit() }
                        HStack {
                            Spacer()
                            Button("Cancel") { showTitlePopover = false }
                            Button("Create") { commit() }
                                .buttonStyle(.borderedProminent)
                                .disabled(albumTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    .padding(14)
                    .frame(width: 280)
                }
            }
        }
        .padding(10)
        .frame(width: 230)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }

    private func commit() {
        let trimmed = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showTitlePopover = false
        onCreateAlbum(trimmed)
    }
}

/// One grid tile with its gestures, drag and drop, and menu.
///
/// `PhotoGridView` re-evaluates on every selection change. Comparing only what a tile draws keeps the
/// other visible tiles from rebuilding. The closures are left out of `==` on purpose: they read live
/// state when they run, so one from an earlier evaluation behaves the same.
private struct PhotoGridCell: View, Equatable {
    let photo: Photo
    let isSelected: Bool
    let isDropTarget: Bool
    let size: PhotoSize
    let maxPixelSize: Int
    let model: AppModel
    let dragIDs: () -> [String]
    let onTap: () -> Void
    let onDrop: ([PhotoDragPayload]) -> Bool
    let onDropTargeted: (Bool) -> Void
    let onRemoveFromAlbum: (Album) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isSelected == rhs.isSelected
            && lhs.isDropTarget == rhs.isDropTarget
            && lhs.size == rhs.size
            && lhs.maxPixelSize == rhs.maxPixelSize
            && lhs.photo == rhs.photo
    }

    var body: some View {
        PhotoCell(
            photo: photo,
            isSelected: isSelected,
            isDropTarget: isDropTarget,
            size: size,
            maxPixelSize: maxPixelSize
        )
        .onTapGesture(perform: onTap)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                model.openLightbox(for: photo.id)
            }
        )
        .draggable(PhotoDragPayload(photoIDs: dragIDs())) {
            PhotoDragPreview(photo: photo, model: model)
        }
        .dropDestination(for: PhotoDragPayload.self) { payloads, _ in
            onDrop(payloads)
        } isTargeted: { targeted in
            onDropTargeted(targeted)
        }
        .contextMenu {
            PhotoGridCellMenu(photo: photo, model: model, onRemoveFromAlbum: onRemoveFromAlbum)
        }
    }
}

/// A view of its own so the tile does not depend on the selection. Drag previews and menus are
/// hosted outside the window's view tree, so both take the model directly instead of from the environment.
private struct PhotoDragPreview: View {
    let photo: Photo
    let model: AppModel

    var body: some View {
        let count = (model.selection.contains(photo.id) && model.selection.count > 1)
            ? model.selection.count
            : 1
        HStack(spacing: 8) {
            RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 160)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            Text(count > 1 ? "\(count) photos" : (photo.title.isEmpty ? "Untitled" : photo.title))
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct PhotoGridCellMenu: View {
    let photo: Photo
    let model: AppModel
    let onRemoveFromAlbum: (Album) -> Void

    var body: some View {
        Button("View Full Size") {
            model.openLightbox(for: photo.id)
        }
        if model.selection.count >= 2 {
            Button("Compare Side-by-Side") {
                let chosen = model.selectedPhotos
                guard chosen.count >= 2 else { return }
                model.openLightboxCompare(primaryID: chosen[0].id, secondaryID: chosen[1].id, in: chosen)
            }
        }
        Button("Send to AI Queue") {
            if !model.selection.contains(photo.id) {
                model.selection = [photo.id]
            }
            model.enqueueSelectionInAIQueue(autoStart: false)
        }
        Divider()
        Button("Open on Flickr") {
            if let url = model.webURL(for: photo) { NSWorkspace.shared.open(url) }
        }
        Button("Copy Photo ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(photo.id, forType: .string)
        }
        Divider()
        Button("Select All") { model.selection = Set(model.photos.map(\.id)) }
        Button("Deselect All") { model.selection = [] }
        if let album = model.albumForCurrentSource {
            Divider()
            Button("Set as Album Cover") {
                Task { await model.setAlbumCover(album, photoID: photo.id) }
            }
            .disabled(!model.canWrite)
            Button("Remove from This Album", role: .destructive) {
                onRemoveFromAlbum(album)
            }
            .disabled(!model.canWrite)
        }
    }
}

struct PhotoCell: View {
    let photo: Photo
    let isSelected: Bool
    var isDropTarget: Bool = false
    var size: PhotoSize = .thumbnail
    var maxPixelSize: Int = 320

    var body: some View {
        VStack(spacing: 4) {
            RemoteImage(
                url: photo.url(size: size),
                placeholderURL: size == .thumbnail ? nil : photo.url(size: .thumbnail),
                maxPixelSize: maxPixelSize
            )
            .aspectRatio(1, contentMode: .fill)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.black.opacity(0.08),
                        lineWidth: isSelected ? 3 : 1
                    )
            }
            .overlay(alignment: .leading) {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.accentColor)
                        .frame(width: 4)
                        .padding(.vertical, 2)
                }
            }
            .overlay(alignment: .topTrailing) { badges }

            Text(photo.title.isEmpty ? "Untitled" : photo.title)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private var accessibilityText: String {
        var parts = [photo.title.isEmpty ? "Untitled photo" : photo.title]
        if photo.media == "video" { parts.append("video") }
        if !photo.isPublic { parts.append("private") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var badges: some View {
        if !photo.isPublic || photo.media == "video" {
            HStack(spacing: 3) {
                if !photo.isPublic {
                    Image(systemName: "lock.fill")
                }
                if photo.media == "video" {
                    Image(systemName: "video.fill")
                }
            }
            .font(.caption2)
            .foregroundStyle(.white)
            .padding(4)
            .background(.black.opacity(0.45), in: Capsule())
            .padding(5)
        }
    }
}
