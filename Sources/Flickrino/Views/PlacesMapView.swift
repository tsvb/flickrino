import AppKit
import FlickrKit
import MapKit
import SwiftUI

/// Native MapKit workspace plotting every geotagged photo from the local SQLite index,
/// with place browsing, reverse-geocoding, GPX matching, and drag-onto-map geotagging.
struct PlacesMapView: View {
    @Environment(AppModel.self) private var model

    enum MapStyleChoice: String, CaseIterable, Identifiable {
        case standard = "Standard"
        case hybrid = "Hybrid"
        case imagery = "Satellite"
        var id: String { rawValue }

        var mapStyle: MapStyle {
            switch self {
            case .standard: return .standard(elevation: .realistic)
            case .hybrid: return .hybrid(elevation: .realistic)
            case .imagery: return .imagery(elevation: .realistic)
            }
        }
    }

    private struct PendingBulkGeotag: Identifiable {
        let id = UUID()
        let targets: [Photo]
        let coordinate: GeoCoordinate
    }

    private struct MapPhotosSignature: Equatable {
        let count: Int
        let bufferAddress: Int
        let firstID: String?
        let firstLat: Double?
        let firstLon: Double?
        let lastID: String?
        let lastLat: Double?
        let lastLon: Double?
    }

    private struct GPXTargets: Identifiable {
        let id = UUID()
        /// `nil` when nothing is selected, to match every photo without a location.
        let photos: [Photo]?
    }

    @State private var cameraPosition: MapCameraPosition = .region(Self.worldMKRegion)
    @State private var visibleRegion: GeoRegion = .world
    @State private var clusters: [PhotoMapCluster] = []
    /// Changes with `clusters`, so the canvas can compare one number instead of every photo.
    @State private var clusterGeneration = 0
    @State private var pinHighlight = MapPinHighlight()
    @State private var clusterTask: Task<Void, Never>?
    @State private var styleChoice: MapStyleChoice = .standard
    @State private var mapQuery = ""
    @State private var appliedQuery = ""
    @State private var activeCluster: PhotoMapCluster?
    @State private var hasSetInitialCamera = false
    @State private var queryDebounceTask: Task<Void, Never>?
    @State private var mapLoadTask: Task<Void, Never>?

    // Geotagging & place browsing chrome
    @State private var showPlaceBrowser = false
    @State private var showJumpToPlace = false
    @State private var showUngeotaggedTray = false
    @State private var ungeotaggedQuery = ""
    @State private var ungeotaggedDebounceTask: Task<Void, Never>?
    @State private var ungeotaggedLoadTask: Task<Void, Never>?
    @State private var isLoadingUngeotagged = false
    @State private var isMapDropTargeted = false
    @State private var pendingBulkGeotag: PendingBulkGeotag?
    @State private var gpxTargets: GPXTargets?

    private static let worldMKRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 20, longitude: 0),
        span: MKCoordinateSpan(latitudeDelta: 110, longitudeDelta: 160)
    )

    /// O(1) structural signature of `model.mapPhotos` so clustering reacts immediately to
    /// loads/edits without doing O(N) array equality checks or reacting to unrelated UI state.
    private var mapPhotosSignature: MapPhotosSignature {
        let list = model.mapPhotos
        let address = list.withUnsafeBufferPointer { Int(bitPattern: $0.baseAddress) }
        return MapPhotosSignature(
            count: list.count,
            bufferAddress: address,
            firstID: list.first?.id,
            firstLat: list.first?.latitude,
            firstLon: list.first?.longitude,
            lastID: list.last?.id,
            lastLat: list.last?.latitude,
            lastLon: list.last?.longitude
        )
    }

    private var selectedMapPhoto: Photo? {
        guard let single = model.singleSelectedPhoto, single.hasLocation else { return nil }
        return single
    }

    private var ungeotaggedTotalCount: Int {
        max(0, model.indexStats.photoCount - model.indexStats.geotaggedCount)
    }

    private var unresolvedPlacesCount: Int {
        max(0, model.indexStats.geotaggedCount - model.indexStats.placeIndexedCount)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            PlacesGeocodeProgressBar()
            Divider()

            ZStack(alignment: .bottom) {
                if model.isLoadingMapPhotos && model.mapPhotos.isEmpty {
                    ProgressView("Loading geotagged photos…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.mapPhotos.isEmpty && !showUngeotaggedTray {
                    emptyState
                } else {
                    mapCanvas

                    if isMapDropTargeted {
                        VStack {
                            Label("Drop photos here to geotag at this spot", systemImage: "mappin.and.ellipse")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(.regularMaterial, in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.accentColor, lineWidth: 1.5))
                                .shadow(radius: 8, y: 3)
                                .padding(.top, 16)
                            Spacer()
                        }
                        .allowsHitTesting(false)
                    }

                    if showUngeotaggedTray {
                        ungeotaggedTray
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if let cluster = activeCluster {
                        clusterTray(cluster)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if let photo = selectedMapPhoto {
                        singlePhotoCard(photo)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .animation(.easeInOut(duration: 0.18), value: showUngeotaggedTray)
            .animation(.easeInOut(duration: 0.18), value: activeCluster?.id)
            .animation(.easeInOut(duration: 0.18), value: selectedMapPhoto?.id)
        }
        .task {
            await loadAndPosition(forceFit: !hasSetInitialCamera)
        }
        .onChange(of: activeCluster?.id) { _, id in
            pinHighlight.activeClusterID = id
        }
        .onChange(of: visibleRegion) {
            scheduleClustering(debounce: true)
        }
        .onChange(of: mapPhotosSignature) {
            scheduleClustering(debounce: false)
        }
        .onChange(of: model.indexStats.geotaggedCount) {
            triggerMapReload(keepCamera: true)
        }
        .onChange(of: model.mapFocusRequestID) {
            handlePendingFocus()
        }
        .onChange(of: model.ungeotaggedMapPhotos.isEmpty) { _, isEmpty in
            // The tray holds only the first few hundred, so there may be more once those are done.
            if isEmpty, showUngeotaggedTray { triggerUngeotaggedLoad(query: ungeotaggedQuery) }
        }
        .onChange(of: showUngeotaggedTray) { _, isOpen in
            if isOpen {
                activeCluster = nil
                triggerUngeotaggedLoad(query: ungeotaggedQuery)
            } else {
                ungeotaggedLoadTask?.cancel()
                ungeotaggedLoadTask = nil
            }
        }
        .sheet(item: $gpxTargets) { targets in
            GPXImportSheet(targetPhotos: targets.photos)
                .environment(model)
        }
        .confirmationDialog(
            bulkGeotagDialogTitle,
            isPresented: Binding(
                get: { pendingBulkGeotag != nil },
                set: { if !$0 { pendingBulkGeotag = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pending = pendingBulkGeotag {
                Button("Geotag \(pending.targets.count.formatted()) Photos") {
                    pendingBulkGeotag = nil
                    applyGeotag(targets: pending.targets, at: pending.coordinate)
                }
            }
            Button("Cancel", role: .cancel) { pendingBulkGeotag = nil }
        } message: {
            Text(bulkGeotagDialogMessage)
        }
        .onDisappear {
            queryDebounceTask?.cancel()
            queryDebounceTask = nil
            mapLoadTask?.cancel()
            mapLoadTask = nil
            ungeotaggedDebounceTask?.cancel()
            ungeotaggedDebounceTask = nil
            ungeotaggedLoadTask?.cancel()
            ungeotaggedLoadTask = nil
            clusterTask?.cancel()
            clusterTask = nil
        }
    }

    private var bulkGeotagDialogTitle: String {
        guard let pending = pendingBulkGeotag else { return "Geotag photos?" }
        return "Geotag \(pending.targets.count.formatted()) photos at this location?"
    }

    private var bulkGeotagDialogMessage: String {
        guard let pending = pendingBulkGeotag else { return "" }
        let total = pending.targets.count
        let publicCount = pending.targets.filter(\.isPublic).count
        let existingGeoCount = pending.targets.filter(\.hasLocation).count
        let coordText = String(format: "%.4f, %.4f", pending.coordinate.latitude, pending.coordinate.longitude)

        var parts: [String] = [
            "Sets GPS coordinates (\(coordText)) on \(total.formatted()) photos on Flickr."
        ]
        if publicCount > 0 {
            parts.append("\(publicCount.formatted()) of these \(publicCount == 1 ? "photo is" : "photos are") public, so their location will be publicly visible.")
        } else {
            parts.append("None of these photos are public.")
        }
        if existingGeoCount > 0 {
            parts.append("Existing GPS coordinates on \(existingGeoCount.formatted()) photo\(existingGeoCount == 1 ? "" : "s") will be overwritten.")
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Top Control Strip

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.callout)
                TextField("Filter map (place:kyoto, year:2024, camera:nikon)…", text: $mapQuery)
                    .textFieldStyle(.plain)
                    .onSubmit { applyMapQuery() }
                    .onChange(of: mapQuery) { scheduleMapQuery() }
                if !mapQuery.isEmpty {
                    Button {
                        mapQuery = ""
                        applyMapQuery()
                    } label: {
                        Image(systemName: "xmark.circle.fill").accessibilityLabel("Clear search")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear map filter")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
            .frame(maxWidth: 300)

            Button {
                showPlaceBrowser.toggle()
            } label: {
                Label(
                    model.placeCounts.isEmpty ? "Places" : "Places (\(model.placeCounts.count))",
                    systemImage: "globe.americas"
                )
            }
            .controlSize(.small)
            .popover(isPresented: $showPlaceBrowser, arrowEdge: .bottom) {
                PlaceBrowserPopover(
                    unresolvedCount: unresolvedPlacesCount,
                    onSelectPlace: { place in
                        showPlaceBrowser = false
                        mapQuery = place.searchToken
                        applyMapQuery()
                        setCamera(to: GeoRegion(
                            center: place.sampleCoordinate,
                            latitudeDelta: 0.12,
                            longitudeDelta: 0.16
                        ))
                    },
                    onOpenInGrid: { place in
                        showPlaceBrowser = false
                        model.focusSearchToken(place.searchToken, in: .photostream)
                    }
                )
                .environment(model)
            }
            .help("Browse reverse-geocoded cities and countries")

            Button {
                showJumpToPlace.toggle()
            } label: {
                Label("Jump", systemImage: "location.magnifyingglass")
            }
            .controlSize(.small)
            .popover(isPresented: $showJumpToPlace, arrowEdge: .bottom) {
                JumpToPlacePopover { result in
                    showJumpToPlace = false
                    setCamera(to: GeoRegion(
                        center: result.coordinate,
                        latitudeDelta: 0.04,
                        longitudeDelta: 0.06
                    ))
                }
            }
            .help("Fly the map to any city, landmark, or address")

            if model.canWrite {
                Button {
                    showUngeotaggedTray.toggle()
                } label: {
                    Label(
                        ungeotaggedTotalCount > 0 ? "Ungeotagged (\(ungeotaggedTotalCount.formatted()))" : "Ungeotagged",
                        systemImage: showUngeotaggedTray ? "tray.fill" : "mappin.slash"
                    )
                }
                .controlSize(.small)
                .tint(showUngeotaggedTray ? Color.accentColor : nil)
                .help("Open ungeotagged photos to drag directly onto the map")

                Button {
                    openGPXImportSheet()
                } label: {
                    Label("GPX…", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .controlSize(.small)
                .help("Import a .gpx track log to auto-geotag photos by timestamp")
            }

            Spacer(minLength: 4)

            Text("\(model.mapPhotos.count.formatted()) pinned")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                fitAllPhotos()
            } label: {
                Image(systemName: "viewfinder").accessibilityLabel("Zoom to fit all photos")
            }
            .controlSize(.small)
            .disabled(model.mapPhotos.isEmpty)
            .help("Zoom to fit all geotagged photos")
            .accessibilityLabel("Zoom to fit all photos")

            Picker("Map Style", selection: $styleChoice) {
                ForEach(MapStyleChoice.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - MapKit Canvas with Drop-to-Geotag

    private var mapCanvas: some View {
        MapReader { proxy in
            PlacesMapCanvas(
                clusters: clusters,
                clusterGeneration: clusterGeneration,
                styleChoice: styleChoice,
                cameraPosition: $cameraPosition,
                highlight: pinHighlight,
                model: model,
                onTap: { handlePinTap($0) },
                onDoubleTap: { handlePinDoubleTap($0) },
                onRegionChange: { visibleRegion = $0 }
            )
            .equatable()
            .dropDestination(for: PhotoDragPayload.self) { payloads, dropLocation in
                guard model.canWrite,
                      let ids = PhotoDragPayload.validatedIDs(from: payloads),
                      let coord = proxy.convert(dropLocation, from: .local),
                      CLLocationCoordinate2DIsValid(coord),
                      NumericGuards.isValidCoordinate(latitude: coord.latitude, longitude: coord.longitude)
                else { return false }

                let targets = resolveDroppedPhotos(for: ids)
                guard !targets.isEmpty else { return false }
                requestGeotag(
                    targets: targets,
                    at: GeoCoordinate(latitude: coord.latitude, longitude: coord.longitude)
                )
                return true
            } isTargeted: { targeted in
                if model.canWrite {
                    isMapDropTargeted = targeted
                }
            }
            .overlay {
                if isMapDropTargeted {
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    // MARK: - Ungeotagged Drag-to-Map Tray

    private var ungeotaggedTray: some View {
        let selectedUngeo = model.ungeotaggedMapPhotos.filter { model.selection.contains($0.id) }
        let selectedUngeoIDs = selectedUngeo.map(\.id)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label("Drag photos onto the map to geotag", systemImage: "hand.draw")
                    .font(.headline)

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Filter ungeotagged (e.g. year:2024, camera:nikon)…", text: $ungeotaggedQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .onChange(of: ungeotaggedQuery) {
                            ungeotaggedDebounceTask?.cancel()
                            let querySnapshot = ungeotaggedQuery
                            ungeotaggedDebounceTask = Task {
                                try? await Task.sleep(for: .milliseconds(160))
                                guard !Task.isCancelled else { return }
                                triggerUngeotaggedLoad(query: querySnapshot)
                            }
                        }
                    if !ungeotaggedQuery.isEmpty {
                        Button {
                            ungeotaggedDebounceTask?.cancel()
                            ungeotaggedQuery = ""
                            triggerUngeotaggedLoad(query: "")
                        } label: {
                            Image(systemName: "xmark.circle.fill").accessibilityLabel("Clear search")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                .frame(maxWidth: 260)

                Spacer()

                if !selectedUngeo.isEmpty {
                    Button {
                        requestGeotag(targets: selectedUngeo, at: visibleRegion.center)
                    } label: {
                        Label("Pin \(selectedUngeo.count) at Center", systemImage: "mappin.and.ellipse")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button {
                    openGPXImportSheet()
                } label: {
                    Label("Match GPX…", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .controlSize(.small)

                Button {
                    showUngeotaggedTray = false
                } label: {
                    Image(systemName: "xmark.circle.fill").accessibilityLabel("Close")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }

            if model.ungeotaggedMapPhotos.isEmpty {
                Text(isLoadingUngeotagged
                    ? "Looking for photos without a location…"
                    : ungeotaggedQuery.isEmpty
                    ? model.isLocalIndexComplete
                        ? "Every photo in your library is geotagged!"
                        : "No photos without a location so far. Your library is still being indexed."
                    : "No ungeotagged photos matched \u{201C}\(ungeotaggedQuery)\u{201D}.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 84)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 8) {
                        ForEach(model.ungeotaggedMapPhotos) { photo in
                            let isSelected = model.selection.contains(photo.id)
                            let dragIDs: [String] = (isSelected && selectedUngeoIDs.count > 1)
                                ? selectedUngeoIDs
                                : [photo.id]

                            VStack(spacing: 4) {
                                RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 160)
                                    .frame(width: 74, height: 74)
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(
                                                isSelected ? Color.accentColor : Color.primary.opacity(0.1),
                                                lineWidth: isSelected ? 2.5 : 1
                                            )
                                    )
                                Text(photo.title.isEmpty ? "Untitled" : photo.title)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .frame(width: 74)
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if NSEvent.modifierFlags.contains(.command) {
                                    if model.selection.contains(photo.id) {
                                        model.selection.remove(photo.id)
                                    } else {
                                        model.selection.insert(photo.id)
                                    }
                                } else {
                                    model.selection = [photo.id]
                                }
                            }
                            .modifier(TrayPhotoAccessibility(photo: photo, isSelected: isSelected) {
                                model.selection = [photo.id]
                            })
                            .draggable(PhotoDragPayload(photoIDs: dragIDs)) {
                                HStack(spacing: 8) {
                                    RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 120)
                                        .frame(width: 40, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(dragIDs.count > 1 ? "\(dragIDs.count) photos" : (photo.title.isEmpty ? "Untitled" : photo.title))
                                            .font(.callout.weight(.medium))
                                        Text("Drop on map to geotag")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(8)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 98)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        )
        .shadow(radius: 14, y: 4)
        .padding(16)
    }

    // MARK: - Selection Overlays

    private func singlePhotoCard(_ photo: Photo) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 180)
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .onTapGesture {
                    model.openLightbox(for: photo.id, in: model.mapPhotos)
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(photo.title.isEmpty ? "Untitled" : photo.title)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 10) {
                    if let place = model.selectedPhotoPlace?.displayLabel, !place.isEmpty {
                        Label(place, systemImage: "globe.americas")
                    }
                    if let taken = photo.formattedDateTaken {
                        Label(taken, systemImage: "calendar")
                    }
                    if let lat = photo.latitude, let lon = photo.longitude {
                        Label(String(format: "%.4f, %.4f", lat, lon), systemImage: "mappin.and.ellipse")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                zoomToPhoto(photo)
            } label: {
                Label("Zoom", systemImage: "plus.magnifyingglass")
            }
            .controlSize(.small)

            Button {
                model.openLightbox(for: photo.id, in: model.mapPhotos)
            } label: {
                Label("Lightbox", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                model.selection = []
            } label: {
                Image(systemName: "xmark.circle.fill").accessibilityLabel("Dismiss")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .frame(maxWidth: 680)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        )
        .shadow(radius: 12, y: 4)
        .padding(16)
    }

    private func clusterTray(_ cluster: PhotoMapCluster) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(
                    "\(cluster.photos.count.formatted()) photo\(cluster.photos.count == 1 ? "" : "s") in this area",
                    systemImage: "photo.stack"
                )
                .font(.headline)

                Spacer()

                Button {
                    zoomIntoCluster(cluster)
                } label: {
                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                }
                .controlSize(.small)

                Button {
                    model.selection = Set(cluster.photos.map(\.id))
                } label: {
                    Label("Select All", systemImage: "checkmark.circle")
                }
                .controlSize(.small)
                .help("Select all photos in this cluster for bulk editing in the Inspector")

                Button {
                    if let first = cluster.photos.first {
                        model.openLightbox(for: first.id, in: cluster.photos)
                    }
                } label: {
                    Label("Open in Lightbox", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    activeCluster = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").accessibilityLabel("Close")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }

            ScrollView(.horizontal, showsIndicators: true) {
                LazyHStack(spacing: 8) {
                    ForEach(cluster.photos) { photo in
                        let isSelected = model.selection.contains(photo.id)
                        VStack(spacing: 4) {
                            RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 180)
                                .frame(width: 78, height: 78)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(
                                            isSelected ? Color.accentColor : Color.primary.opacity(0.1),
                                            lineWidth: isSelected ? 2.5 : 1
                                        )
                                )
                            Text(photo.title.isEmpty ? "Untitled" : photo.title)
                                .font(.caption2)
                                .lineLimit(1)
                                .frame(width: 78)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if NSEvent.modifierFlags.contains(.command) {
                                if model.selection.contains(photo.id) {
                                    model.selection.remove(photo.id)
                                } else {
                                    model.selection.insert(photo.id)
                                }
                            } else {
                                model.selection = [photo.id]
                            }
                        }
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                model.openLightbox(for: photo.id, in: cluster.photos)
                            }
                        )
                        .modifier(TrayPhotoAccessibility(photo: photo, isSelected: isSelected) {
                            model.selection = [photo.id]
                        })
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 102)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        )
        .shadow(radius: 14, y: 4)
        .padding(16)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(
                appliedQuery.isEmpty ? "No Geotagged Photos" : "No Matching Geotagged Photos",
                systemImage: "map"
            )
        } description: {
            if !appliedQuery.isEmpty {
                Text("None of your geotagged photos matched \u{201C}\(appliedQuery)\u{201D}.")
            } else if !model.isLocalIndexReady {
                Text("Sync your local library index to plot all of your geotagged photos on the map.")
            } else {
                Text("Drag ungeotagged photos onto the map or import a .gpx track to start mapping your library.")
            }
        } actions: {
            if !appliedQuery.isEmpty {
                Button("Clear Map Filter") {
                    mapQuery = ""
                    applyMapQuery()
                }
                .buttonStyle(.borderedProminent)
            } else if model.canWrite {
                Button("Open Ungeotagged Tray") {
                    showUngeotaggedTray = true
                }
                .buttonStyle(.borderedProminent)
                Button("Import GPX Track…") {
                    openGPXImportSheet()
                }
            }
        }
    }

    // MARK: - Interactions & Camera

    private func handlePinTap(_ cluster: PhotoMapCluster) {
        if cluster.isCluster {
            showUngeotaggedTray = false
            activeCluster = cluster
            if let first = cluster.photos.first {
                model.selection = [first.id]
            }
        } else if let photo = cluster.photos.first {
            activeCluster = nil
            model.selection = [photo.id]
        }
    }

    private func handlePinDoubleTap(_ cluster: PhotoMapCluster) {
        if cluster.isCluster {
            zoomIntoCluster(cluster)
        } else if let photo = cluster.photos.first {
            model.openLightbox(for: photo.id, in: model.mapPhotos)
        }
    }

    private func zoomIntoCluster(_ cluster: PhotoMapCluster) {
        let region = cluster.boundingRegion
        let targetLat = max(0.003, min(region.latitudeDelta, visibleRegion.latitudeDelta * 0.45))
        let targetLon = max(0.003, min(region.longitudeDelta, visibleRegion.longitudeDelta * 0.45))
        let next = GeoRegion(center: region.center, latitudeDelta: targetLat, longitudeDelta: targetLon)
        setCamera(to: next)
    }

    private func zoomToPhoto(_ photo: Photo) {
        guard let lat = photo.latitude, let lon = photo.longitude else { return }
        let next = GeoRegion(
            center: GeoCoordinate(latitude: lat, longitude: lon),
            latitudeDelta: 0.012,
            longitudeDelta: 0.012
        )
        setCamera(to: next)
    }

    private func fitAllPhotos() {
        activeCluster = nil
        if let region = PhotoMapClusterer.fitRegion(for: model.mapPhotos) {
            setCamera(to: region)
        }
    }

    private func setCamera(to region: GeoRegion) {
        let mkRegion = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: region.center.latitude, longitude: region.center.longitude),
            span: MKCoordinateSpan(latitudeDelta: region.latitudeDelta, longitudeDelta: region.longitudeDelta)
        )
        visibleRegion = region
        withAnimation(.easeInOut(duration: 0.35)) {
            cameraPosition = .region(mkRegion)
        }
    }

    private func scheduleMapQuery() {
        queryDebounceTask?.cancel()
        queryDebounceTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            applyMapQuery()
        }
    }

    private func applyMapQuery() {
        let trimmed = mapQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != appliedQuery else { return }
        appliedQuery = trimmed
        activeCluster = nil
        triggerMapReload(keepCamera: false)
    }

    private func triggerMapReload(keepCamera: Bool) {
        mapLoadTask?.cancel()
        mapLoadTask = Task {
            await reloadMapPhotos(keepCamera: keepCamera)
        }
    }

    private func triggerUngeotaggedLoad(query: String) {
        ungeotaggedLoadTask?.cancel()
        isLoadingUngeotagged = true
        ungeotaggedLoadTask = Task {
            await model.loadUngeotaggedPhotos(query: query)
            if !Task.isCancelled { isLoadingUngeotagged = false }
        }
    }

    private func scheduleClustering(debounce: Bool) {
        clusterTask?.cancel()
        let photosSnapshot = model.mapPhotos
        let regionSnapshot = visibleRegion
        let current = clusters
        if photosSnapshot.isEmpty {
            clusters = []
            clusterGeneration += 1
            return
        }
        clusterTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
            }
            let computed = await Task.detached(priority: .userInitiated) { () -> [PhotoMapCluster]? in
                let next = PhotoMapClusterer.cluster(
                    photos: photosSnapshot,
                    visibleRegion: regionSnapshot,
                    gridColumns: 13,
                    gridRows: 9
                )
                return next == current ? nil : next
            }.value
            guard !Task.isCancelled, let computed else { return }
            clusters = computed
            clusterGeneration += 1
        }
    }

    private func resolveDroppedPhotos(for ids: [String]) -> [Photo] {
        var byID: [String: Photo] = [:]
        byID.reserveCapacity(ids.count)
        let idSet = Set(ids)

        for photo in model.ungeotaggedMapPhotos where idSet.contains(photo.id) {
            if byID[photo.id] == nil {
                byID[photo.id] = photo
            }
        }
        if byID.count < idSet.count {
            for id in ids where byID[id] == nil {
                if let idx = model.photoIndex(for: id), model.photos.indices.contains(idx) {
                    byID[id] = model.photos[idx]
                }
            }
        }
        if byID.count < idSet.count {
            for photo in model.mapPhotos where idSet.contains(photo.id) && byID[photo.id] == nil {
                byID[photo.id] = photo
                if byID.count == idSet.count { break }
            }
        }
        return ids.compactMap { byID[$0] }
    }

    private func requestGeotag(targets: [Photo], at coordinate: GeoCoordinate) {
        guard model.canWrite, !targets.isEmpty else { return }
        if targets.count > 1 {
            pendingBulkGeotag = PendingBulkGeotag(targets: targets, coordinate: coordinate)
        } else {
            applyGeotag(targets: targets, at: coordinate)
        }
    }

    private func applyGeotag(targets: [Photo], at coordinate: GeoCoordinate) {
        Task {
            await model.bulkSetLocation(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                for: targets
            )
            scheduleClustering(debounce: false)
        }
    }

    private func openGPXImportSheet() {
        let selected = model.selectedPhotos
        let withoutLocation = selected.filter { !$0.hasLocation }
        gpxTargets = GPXTargets(photos: selected.isEmpty ? nil : (withoutLocation.isEmpty ? selected : withoutLocation))
    }

    private func loadAndPosition(forceFit: Bool) async {
        await reloadMapPhotos(keepCamera: !forceFit)
        handlePendingFocus()
    }

    private func reloadMapPhotos(keepCamera: Bool) async {
        var f = PhotoFilter()
        f.text = appliedQuery
        await model.loadGeotaggedPhotos(filter: f)
        guard !Task.isCancelled else { return }

        if model.mapFocusPhotoID != nil {
            handlePendingFocus()
            scheduleClustering(debounce: false)
            return
        }

        if !keepCamera, let region = PhotoMapClusterer.fitRegion(for: model.mapPhotos) {
            hasSetInitialCamera = true
            setCamera(to: region)
        }
        scheduleClustering(debounce: false)
    }

    private func handlePendingFocus() {
        guard let targetID = model.mapFocusPhotoID else { return }
        model.mapFocusPhotoID = nil
        guard let target = model.mapPhotos.first(where: { $0.id == targetID })
                ?? model.photos.first(where: { $0.id == targetID }),
              target.hasLocation
        else { return }

        hasSetInitialCamera = true
        activeCluster = nil
        showUngeotaggedTray = false
        model.selection = [target.id]
        zoomToPhoto(target)
    }
}

// MARK: - Isolated Reverse-Geocode Progress Bar

private struct PlacesGeocodeProgressBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let activity = model.activity
        if activity.isGeocodingPlaces {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.mini)
                Text(activity.geocodeStatusLabel ?? "Resolving place names…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let progress = activity.geocodeProgress {
                    ProgressView(value: progress)
                        .frame(width: 140)
                }
                Spacer()
                Button("Stop") {
                    model.stopReverseGeocodingPlaces()
                }
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.08))
        }
    }
}

// MARK: - Popovers (Place Browser & Jump to Place)

private struct PlaceBrowserPopover: View {
    @Environment(AppModel.self) private var model
    let unresolvedCount: Int
    let onSelectPlace: (PlaceCount) -> Void
    let onOpenInGrid: (PlaceCount) -> Void

    @State private var filterText = ""
    @State private var filteredPlaces: [PlaceCount] = []
    @State private var filterTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Browse by Place")
                    .font(.headline)
                Spacer()
                if unresolvedCount > 0 && !model.activity.isGeocodingPlaces {
                    Button("Resolve \(unresolvedCount.formatted())") {
                        model.startReverseGeocodingPlaces()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                } else if model.activity.isGeocodingPlaces {
                    Button("Stop") {
                        model.stopReverseGeocodingPlaces()
                    }
                    .controlSize(.small)
                }
            }

            if !model.placeCounts.isEmpty {
                TextField("Filter cities or countries…", text: $filterText)
                    .textFieldStyle(.roundedBorder)
            }

            if model.placeCounts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No place names cached yet.")
                        .font(.callout.weight(.medium))
                    Text("Reverse-geocode your geotagged photos into SQLite so you can browse by city/country and search with place:kyoto or country:japan.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if unresolvedCount > 0 && !model.activity.isGeocodingPlaces {
                        Button("Resolve Place Names (\(unresolvedCount.formatted()))") {
                            model.startReverseGeocodingPlaces()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredPlaces) { place in
                            HStack(spacing: 6) {
                                Button {
                                    onSelectPlace(place)
                                } label: {
                                    HStack {
                                        Text(place.displayLabel)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(place.count.formatted())")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    onOpenInGrid(place)
                                } label: {
                                    Image(systemName: "square.grid.2x2").accessibilityLabel("Open \(place.displayLabel) in photo grid")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Open \(place.displayLabel) in photo grid")
                                .accessibilityLabel("Open \(place.displayLabel) in photo grid")
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                        }
                    }
                }
                .frame(height: 220)
            }

            if model.indexStats.placeIndexedCount > 0 {
                Text("\(model.indexStats.placeIndexedCount.formatted()) of \(model.indexStats.geotaggedCount.formatted()) geotagged photos have cached place names.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Label(
                "Reverse-geocoding sends approximate (~1 km quantized) coordinates to Apple's geocoding service.",
                systemImage: "hand.raised"
            )
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 310)
        .onAppear {
            updateFilteredPlaces(debounce: false)
        }
        .onChange(of: filterText) {
            updateFilteredPlaces(debounce: true)
        }
        .onChange(of: model.placeCounts) {
            updateFilteredPlaces(debounce: false)
        }
        .onDisappear {
            filterTask?.cancel()
            filterTask = nil
        }
    }

    private func updateFilteredPlaces(debounce: Bool) {
        filterTask?.cancel()
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = model.placeCounts
        if query.isEmpty {
            filteredPlaces = source
            return
        }
        filterTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            let matched = await Task.detached(priority: .userInitiated) {
                source.filter {
                    $0.displayLabel.lowercased().contains(query) || $0.country.lowercased().contains(query)
                }
            }.value
            guard !Task.isCancelled else { return }
            filteredPlaces = matched
        }
    }
}

private struct JumpToPlacePopover: View {
    let onSelect: (PlaceSearchResult) -> Void

    @State private var query = ""
    @State private var results: [PlaceSearchResult] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var searchToken = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Jump to Place")
                .font(.headline)

            HStack(spacing: 6) {
                TextField("City, landmark, or address…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runSearch() }
                    .onChange(of: query) {
                        searchTask?.cancel()
                        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard trimmed.count >= 2 else {
                            searchToken = UUID()
                            isSearching = false
                            results = []
                            return
                        }
                        let token = UUID()
                        searchToken = token
                        searchTask = Task {
                            try? await Task.sleep(for: .milliseconds(250))
                            guard !Task.isCancelled, searchToken == token else { return }
                            await execute(trimmed, token: token)
                        }
                    }
                if isSearching {
                    ProgressView().controlSize(.mini)
                }
            }

            if !results.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(results) { item in
                            Button {
                                onSelect(item)
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if !item.subtitle.isEmpty {
                                        Text(item.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 190)
            } else {
                Text("Search any location to center the map there.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
            searchToken = UUID()
            isSearching = false
        }
    }

    private func runSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchToken = UUID()
            isSearching = false
            return
        }
        let token = UUID()
        searchToken = token
        searchTask = Task { await execute(trimmed, token: token) }
    }

    private func execute(_ text: String, token: UUID) async {
        isSearching = true
        defer {
            if searchToken == token {
                isSearching = false
            }
        }
        let found = await PlaceSearchService.search(query: text)
        guard !Task.isCancelled, searchToken == token else { return }
        results = found
    }
}

// MARK: - Pin & Cluster Marker View

/// Which cluster's tray is open. Pins read it themselves so that opening one leaves the map alone.
@MainActor
@Observable
private final class MapPinHighlight {
    var activeClusterID: String?
}

/// The map and its pins, updated only when the pins or the map style change.
///
/// Each time this view updates, MapKit re-measures every pin and re-sorts all of them once per pin.
/// `PlacesMapView` re-evaluates on every selection change, so it must not reach the map from there.
private struct PlacesMapCanvas: View, Equatable {
    let clusters: [PhotoMapCluster]
    let clusterGeneration: Int
    let styleChoice: PlacesMapView.MapStyleChoice
    @Binding var cameraPosition: MapCameraPosition
    let highlight: MapPinHighlight
    let model: AppModel
    let onTap: (PhotoMapCluster) -> Void
    let onDoubleTap: (PhotoMapCluster) -> Void
    let onRegionChange: (GeoRegion) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.clusterGeneration == rhs.clusterGeneration && lhs.styleChoice == rhs.styleChoice
    }

    var body: some View {
        Map(position: $cameraPosition) {
            ForEach(clusters) { cluster in
                Annotation(
                    "",
                    coordinate: CLLocationCoordinate2D(
                        latitude: cluster.coordinate.latitude,
                        longitude: cluster.coordinate.longitude
                    ),
                    anchor: .bottom
                ) {
                    SelectablePinView(cluster: cluster, highlight: highlight, model: model)
                        .onTapGesture { onTap(cluster) }
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded { onDoubleTap(cluster) }
                        )
                        .accessibilityAction { onTap(cluster) }
                        .accessibilityAction(named: cluster.isCluster ? "Zoom In" : "Open in Lightbox") { onDoubleTap(cluster) }
                }
            }
        }
        .mapStyle(styleChoice.mapStyle)
        .mapControls {
            MapCompass()
            MapScaleView()
            MapZoomStepper()
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            let r = context.region
            onRegionChange(GeoRegion(
                center: GeoCoordinate(latitude: r.center.latitude, longitude: r.center.longitude),
                latitudeDelta: r.span.latitudeDelta,
                longitudeDelta: r.span.longitudeDelta
            ))
        }
    }
}

private struct SelectablePinView: View {
    let cluster: PhotoMapCluster
    let highlight: MapPinHighlight
    let model: AppModel

    private var isSelected: Bool {
        if highlight.activeClusterID == cluster.id { return true }
        return !cluster.isCluster && model.selection.contains(cluster.representativePhoto.id)
    }

    private var accessibilityLabel: String {
        if cluster.isCluster { return "\(cluster.photos.count.formatted()) photos" }
        let title = cluster.representativePhoto.title
        return title.isEmpty ? "Untitled photo" : title
    }

    var body: some View {
        PhotoPinView(cluster: cluster, isSelected: isSelected)
            .equatable()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct PhotoPinView: View, Equatable {
    let cluster: PhotoMapCluster
    let isSelected: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isSelected == rhs.isSelected
            && lhs.cluster.photos.count == rhs.cluster.photos.count
            && lhs.cluster.representativePhoto == rhs.cluster.representativePhoto
    }

    private var photo: Photo { cluster.representativePhoto }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                if cluster.isCluster {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .windowBackgroundColor))
                        .frame(width: 46, height: 46)
                        .offset(x: 3, y: -3)
                        .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                }

                RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 140)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .padding(2)
                    .background(
                        isSelected ? Color.accentColor : Color.white,
                        in: RoundedRectangle(cornerRadius: 9)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 4, y: 2)

                if cluster.isCluster {
                    Text(clusterCountLabel(cluster.photos.count))
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            isSelected ? Color.accentColor : Color.blue,
                            in: Capsule()
                        )
                        .overlay(Capsule().strokeBorder(.white, lineWidth: 1.5))
                        .offset(x: 7, y: -6)
                }
            }

            PinPointer()
                .fill(isSelected ? Color.accentColor : Color.white)
                .frame(width: 12, height: 7)
                .shadow(color: .black.opacity(0.25), radius: 1, y: 1)
        }
        .scaleEffect(isSelected ? 1.12 : 1.0)
        .animation(.spring(duration: 0.2), value: isSelected)
    }

    private func clusterCountLabel(_ count: Int) -> String {
        count >= 1000 ? String(format: "%.1fk", Double(count) / 1000.0) : "\(count)"
    }
}

/// Presents a tray thumbnail as one button, since it only responds to taps.
private struct TrayPhotoAccessibility: ViewModifier {
    let photo: Photo
    let isSelected: Bool
    let select: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(photo.title.isEmpty ? "Untitled photo" : photo.title)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, select)
    }
}

private struct PinPointer: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Inspector Clickable Mini-Map

/// Compact, clickable native MapKit mini-map embedded inside the Inspector for geotagged photos.
struct InspectorMiniMap: View {
    @Environment(AppModel.self) private var model
    let photo: Photo
    let latitude: Double
    let longitude: Double
    var placeLabel: String? = nil
    var onEditLocation: (() -> Void)? = nil
    var onRemoveLocation: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Location").font(.headline)
                Spacer()
                if let onEditLocation {
                    Button("Edit…", action: onEditLocation)
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
                if let onRemoveLocation {
                    Button("Remove", role: .destructive, action: onRemoveLocation)
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
                if let mapsURL = URLValidator.buildAppleMapsURL(
                    latitude: latitude,
                    longitude: longitude,
                    label: photo.title
                ) {
                    Link(destination: mapsURL) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                    }
                    .help("Open in Apple Maps")
                    .accessibilityLabel("Open in Apple Maps")
                }
            }

            if let placeLabel, !placeLabel.isEmpty {
                Label(placeLabel, systemImage: "globe.americas")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            ZStack(alignment: .bottomLeading) {
                MiniMapCanvas(pin: MiniMapCanvas.Pin(
                    photoID: photo.id,
                    title: photo.title,
                    latitude: latitude,
                    longitude: longitude
                ))
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 6) {
                    Text(String(format: "%.4f, %.4f", latitude, longitude))
                        .font(.caption2.monospacedDigit())
                    Spacer()
                    Label("Open in Places", systemImage: "map")
                        .font(.caption2.weight(.medium))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .padding(6)
                .allowsHitTesting(false)

                MiniMapHoverBorderOverlay {
                    model.focusOnMap(photo: photo)
                }
            }
            .frame(height: 150)
            .help("Click to locate this photo on the Places map")
        }
    }
}

/// Draws the map once the selection rests on a photo. Creating a map view is by far the slowest part
/// of the inspector, and nobody sees the ones made while arrowing through the grid or lightbox.
private struct MiniMapCanvas: View {
    struct Pin: Equatable {
        let photoID: String
        let title: String
        let latitude: Double
        let longitude: Double
    }

    private struct LoadKey: Equatable {
        let pin: Pin
        let isLightboxOpen: Bool
    }

    @Environment(AppModel.self) private var model
    let pin: Pin

    @State private var shownPin: Pin?

    private static let settleDelay: Duration = .milliseconds(200)

    var body: some View {
        ZStack {
            if let shownPin {
                let coordinate = CLLocationCoordinate2D(latitude: shownPin.latitude, longitude: shownPin.longitude)
                Map(
                    position: .constant(.region(MKCoordinateRegion(
                        center: coordinate,
                        span: MKCoordinateSpan(latitudeDelta: 0.025, longitudeDelta: 0.025)
                    ))),
                    interactionModes: []
                ) {
                    Marker(shownPin.title.isEmpty ? "Photo" : shownPin.title, coordinate: coordinate)
                        .tint(Color.accentColor)
                }
                .mapStyle(.standard)
            }
            // Never show the previous photo's location, even briefly.
            if shownPin?.photoID != pin.photoID {
                Rectangle().fill(Color(nsColor: .windowBackgroundColor))
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: LoadKey(pin: pin, isLightboxOpen: model.lightboxPhotoID != nil)) {
            guard shownPin != pin, model.lightboxPhotoID == nil else { return }
            if shownPin?.photoID != pin.photoID {
                try? await Task.sleep(for: Self.settleDelay)
                guard !Task.isCancelled else { return }
            }
            shownPin = pin
        }
    }
}

/// Isolated hover border overlay so cursor enter/exit never re-evaluates `InspectorMiniMap`'s `Map`.
private struct MiniMapHoverBorderOverlay: View {
    let onTap: () -> Void
    @State private var isHovering = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .strokeBorder(
                isHovering ? Color.accentColor : Color.primary.opacity(0.12),
                lineWidth: isHovering ? 1.5 : 1
            )
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .onTapGesture(perform: onTap)
            .accessibilityElement()
            .accessibilityLabel("Show on Places map")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, onTap)
    }
}
