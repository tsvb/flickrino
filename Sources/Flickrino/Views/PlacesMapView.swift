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

    @State private var cameraPosition: MapCameraPosition = .region(Self.worldMKRegion)
    @State private var visibleRegion: GeoRegion = .world
    @State private var styleChoice: MapStyleChoice = .standard
    @State private var mapQuery = ""
    @State private var appliedQuery = ""
    @State private var activeCluster: PhotoMapCluster?
    @State private var hasSetInitialCamera = false
    @State private var queryDebounceTask: Task<Void, Never>?

    // Geotagging & place browsing chrome
    @State private var showPlaceBrowser = false
    @State private var showJumpToPlace = false
    @State private var showUngeotaggedTray = false
    @State private var ungeotaggedQuery = ""
    @State private var ungeotaggedDebounceTask: Task<Void, Never>?
    @State private var isMapDropTargeted = false
    @State private var showGPXSheet = false

    private static let worldMKRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 20, longitude: 0),
        span: MKCoordinateSpan(latitudeDelta: 110, longitudeDelta: 160)
    )

    private var clusters: [PhotoMapCluster] {
        PhotoMapClusterer.cluster(
            photos: model.mapPhotos,
            visibleRegion: visibleRegion,
            gridColumns: 13,
            gridRows: 9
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
            if model.isGeocodingPlaces {
                geocodeProgressBar
            }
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
        .onChange(of: model.indexStats.geotaggedCount) {
            Task { await reloadMapPhotos(keepCamera: true) }
        }
        .onChange(of: model.mapFocusRequestID) {
            handlePendingFocus()
        }
        .onChange(of: showUngeotaggedTray) { _, isOpen in
            if isOpen {
                activeCluster = nil
                Task { await model.loadUngeotaggedPhotos(query: ungeotaggedQuery) }
            }
        }
        .sheet(isPresented: $showGPXSheet) {
            let targets: [Photo] = {
                let selectedUngeo = model.selectedPhotos.filter { !$0.hasLocation }
                if !selectedUngeo.isEmpty { return selectedUngeo }
                if !model.selectedPhotos.isEmpty { return model.selectedPhotos }
                if !model.ungeotaggedMapPhotos.isEmpty { return model.ungeotaggedMapPhotos }
                return model.mapPhotos
            }()
            GPXImportSheet(targetPhotos: targets)
                .environment(model)
        }
        .onDisappear {
            queryDebounceTask?.cancel()
            ungeotaggedDebounceTask?.cancel()
        }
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
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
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
                        model.focusSearchToken(place.searchToken)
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
                    showGPXSheet = true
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
                Image(systemName: "viewfinder")
            }
            .controlSize(.small)
            .disabled(model.mapPhotos.isEmpty)
            .help("Zoom to fit all geotagged photos")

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

    private var geocodeProgressBar: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.mini)
            Text(model.geocodeStatusLabel ?? "Resolving place names…")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let progress = model.geocodeProgress {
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

    // MARK: - MapKit Canvas with Drop-to-Geotag

    private var mapCanvas: some View {
        MapReader { proxy in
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
                        PhotoPinView(
                            cluster: cluster,
                            isSelected: isClusterSelected(cluster)
                        )
                        .onTapGesture {
                            handlePinTap(cluster)
                        }
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                handlePinDoubleTap(cluster)
                            }
                        )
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
                visibleRegion = GeoRegion(
                    center: GeoCoordinate(latitude: r.center.latitude, longitude: r.center.longitude),
                    latitudeDelta: r.span.latitudeDelta,
                    longitudeDelta: r.span.longitudeDelta
                )
            }
            .dropDestination(for: String.self) { items, dropLocation in
                guard model.canWrite,
                      let raw = items.first,
                      let ids = AppModel.decodeDragPayload(raw),
                      let coord = proxy.convert(dropLocation, from: .local),
                      CLLocationCoordinate2DIsValid(coord)
                else { return false }

                let idSet = Set(ids)
                let targets = (model.ungeotaggedMapPhotos + model.mapPhotos + model.photos)
                    .reduce(into: [String: Photo]()) { dict, photo in
                        if idSet.contains(photo.id), dict[photo.id] == nil {
                            dict[photo.id] = photo
                        }
                    }
                    .values
                    .map { $0 }

                guard !targets.isEmpty else { return false }
                Task {
                    await model.bulkSetLocation(
                        latitude: coord.latitude,
                        longitude: coord.longitude,
                        for: targets
                    )
                }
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
                            ungeotaggedDebounceTask = Task {
                                try? await Task.sleep(for: .milliseconds(160))
                                guard !Task.isCancelled else { return }
                                await model.loadUngeotaggedPhotos(query: ungeotaggedQuery)
                            }
                        }
                    if !ungeotaggedQuery.isEmpty {
                        Button {
                            ungeotaggedQuery = ""
                            Task { await model.loadUngeotaggedPhotos(query: "") }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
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
                        let center = visibleRegion.center
                        Task {
                            await model.bulkSetLocation(
                                latitude: center.latitude,
                                longitude: center.longitude,
                                for: selectedUngeo
                            )
                        }
                    } label: {
                        Label("Pin \(selectedUngeo.count) at Center", systemImage: "mappin.and.ellipse")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button {
                    showGPXSheet = true
                } label: {
                    Label("Match GPX…", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .controlSize(.small)

                Button {
                    showUngeotaggedTray = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if model.ungeotaggedMapPhotos.isEmpty {
                Text(ungeotaggedQuery.isEmpty
                    ? "Every photo in your library is geotagged!"
                    : "No ungeotagged photos matched \u{201C}\(ungeotaggedQuery)\u{201D}.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 84)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 8) {
                        ForEach(model.ungeotaggedMapPhotos) { photo in
                            let isSelected = model.selection.contains(photo.id)
                            let dragIDs: [String] = (isSelected && selectedUngeo.count > 1)
                                ? selectedUngeo.map(\.id)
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
                            .draggable(AppModel.encodeDragPayload(dragIDs)) {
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
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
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
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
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
                    showGPXSheet = true
                }
            }
        }
    }

    // MARK: - Interactions & Camera

    private func isClusterSelected(_ cluster: PhotoMapCluster) -> Bool {
        if activeCluster?.id == cluster.id { return true }
        if !cluster.isCluster, let first = cluster.photos.first {
            return model.selection.contains(first.id)
        }
        return false
    }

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
        Task { await reloadMapPhotos(keepCamera: false) }
    }

    private func loadAndPosition(forceFit: Bool) async {
        await reloadMapPhotos(keepCamera: !forceFit)
        handlePendingFocus()
    }

    private func reloadMapPhotos(keepCamera: Bool) async {
        var f = PhotoFilter()
        f.text = appliedQuery
        await model.loadGeotaggedPhotos(filter: f)

        if model.mapFocusPhotoID != nil {
            handlePendingFocus()
            return
        }

        if !keepCamera, let region = PhotoMapClusterer.fitRegion(for: model.mapPhotos) {
            hasSetInitialCamera = true
            setCamera(to: region)
        }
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

// MARK: - Popovers (Place Browser & Jump to Place)

private struct PlaceBrowserPopover: View {
    @Environment(AppModel.self) private var model
    let unresolvedCount: Int
    let onSelectPlace: (PlaceCount) -> Void
    let onOpenInGrid: (PlaceCount) -> Void

    @State private var filterText = ""

    private var filteredPlaces: [PlaceCount] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.placeCounts }
        return model.placeCounts.filter {
            $0.displayLabel.lowercased().contains(q) || $0.country.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Browse by Place")
                    .font(.headline)
                Spacer()
                if unresolvedCount > 0 && !model.isGeocodingPlaces {
                    Button("Resolve \(unresolvedCount.formatted())") {
                        model.startReverseGeocodingPlaces()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                } else if model.isGeocodingPlaces {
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
                    if unresolvedCount > 0 && !model.isGeocodingPlaces {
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
                    VStack(alignment: .leading, spacing: 2) {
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
                                    Image(systemName: "square.grid.2x2")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Open \(place.displayLabel) in photo grid")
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
        }
        .padding(14)
        .frame(width: 310)
    }
}

private struct JumpToPlacePopover: View {
    let onSelect: (PlaceSearchResult) -> Void

    @State private var query = ""
    @State private var results: [PlaceSearchResult] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?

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
                        guard trimmed.count >= 2 else { results = []; return }
                        searchTask = Task {
                            try? await Task.sleep(for: .milliseconds(250))
                            guard !Task.isCancelled else { return }
                            await execute(trimmed)
                        }
                    }
                if isSearching {
                    ProgressView().controlSize(.mini)
                }
            }

            if !results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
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
        .onDisappear { searchTask?.cancel() }
    }

    private func runSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchTask = Task { await execute(trimmed) }
    }

    private func execute(_ text: String) async {
        isSearching = true
        let found = await PlaceSearchService.search(query: text)
        guard !Task.isCancelled else { return }
        results = found
        isSearching = false
    }
}

// MARK: - Pin & Cluster Marker View

private struct PhotoPinView: View {
    let cluster: PhotoMapCluster
    let isSelected: Bool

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

    @State private var isHovering = false

    private var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private var cameraPosition: MapCameraPosition {
        .region(MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.025, longitudeDelta: 0.025)
        ))
    }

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
                if let mapsURL = URL(string: "https://maps.apple.com/?ll=\(latitude),\(longitude)&q=\(photo.title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Photo")") {
                    Link(destination: mapsURL) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                    }
                    .help("Open in Apple Maps")
                }
            }

            if let placeLabel, !placeLabel.isEmpty {
                Label(placeLabel, systemImage: "globe.americas")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            ZStack(alignment: .bottomLeading) {
                Map(position: .constant(cameraPosition), interactionModes: []) {
                    Marker(photo.title.isEmpty ? "Photo" : photo.title, coordinate: coordinate)
                        .tint(Color.accentColor)
                }
                .mapStyle(.standard)
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(
                            isHovering ? Color.accentColor : Color.primary.opacity(0.12),
                            lineWidth: isHovering ? 1.5 : 1
                        )
                )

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
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .onTapGesture {
                model.focusOnMap(photo: photo)
            }
            .help("Click to locate this photo on the Places map")
        }
    }
}
