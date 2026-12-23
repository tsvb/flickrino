import FlickrKit
import MapKit
import SwiftUI
import UniformTypeIdentifiers

/// Interactive place-search and click-to-drop-pin sheet for assigning a GPS coordinate
/// to one or many photos.
struct LocationPickerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let targetPhotos: [Photo]
    var initialCoordinate: GeoCoordinate? = nil

    @State private var query = ""
    @State private var results: [PlaceSearchResult] = []
    @State private var isSearching = false
    @State private var selectedCoordinate: GeoCoordinate?
    @State private var selectedPlace: PlaceInfo?
    @State private var cameraPosition: MapCameraPosition = .region(MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
        span: MKCoordinateSpan(latitudeDelta: 35, longitudeDelta: 55)
    ))
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(targetPhotos.count == 1 ? "Set Photo Location" : "Set Location for \(targetPhotos.count) Photos")
                        .font(.title2.bold())
                    Text("Search for a place or click anywhere on the map to drop a pin.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Place search field
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search city, landmark, or address…", text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit { runPlaceSearch() }
                        .onChange(of: query) { schedulePlaceSearch() }
                    if isSearching {
                        ProgressView().controlSize(.mini)
                    } else if !query.isEmpty {
                        Button {
                            query = ""
                            results = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))

                Button("Search") { runPlaceSearch() }
                    .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if !results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(results) { item in
                            Button {
                                pickSearchResult(item)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "mappin.circle.fill")
                                        .foregroundStyle(Color.accentColor)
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
                                    Spacer()
                                    Text(String(format: "%.4f, %.4f", item.coordinate.latitude, item.coordinate.longitude))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 130)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            }

            // Clickable MapKit picker
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    if let coord = selectedCoordinate {
                        Marker(
                            selectedPlace?.displayLabel.isEmpty == false ? (selectedPlace?.displayLabel ?? "Pin") : "Selected Location",
                            coordinate: CLLocationCoordinate2D(latitude: coord.latitude, longitude: coord.longitude)
                        )
                        .tint(Color.accentColor)
                    }
                }
                .mapStyle(.standard)
                .mapControls {
                    MapCompass()
                    MapScaleView()
                    MapZoomStepper()
                }
                .simultaneousGesture(
                    SpatialTapGesture().onEnded { value in
                        if let coord = proxy.convert(value.location, from: .local),
                           CLLocationCoordinate2DIsValid(coord) {
                            selectedCoordinate = GeoCoordinate(latitude: coord.latitude, longitude: coord.longitude)
                            selectedPlace = nil
                        }
                    }
                )
            }
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))

            HStack {
                if let coord = selectedCoordinate {
                    HStack(spacing: 6) {
                        Image(systemName: "mappin.and.ellipse")
                            .foregroundStyle(Color.accentColor)
                        if let label = selectedPlace?.displayLabel, !label.isEmpty {
                            Text(label).font(.callout.weight(.medium))
                        }
                        Text(String(format: "%.5f, %.5f", coord.latitude, coord.longitude))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Click the map or pick a search result.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Cancel") { dismiss() }
                Button("Set Location") {
                    guard let coord = selectedCoordinate else { return }
                    let place = selectedPlace
                    let targets = targetPhotos
                    dismiss()
                    Task {
                        await model.bulkSetLocation(
                            latitude: coord.latitude,
                            longitude: coord.longitude,
                            place: place,
                            for: targets
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCoordinate == nil || !model.canWrite)
            }
        }
        .padding(20)
        .frame(width: 620)
        .onAppear {
            if let initial = initialCoordinate {
                selectedCoordinate = initial
                cameraPosition = .region(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: initial.latitude, longitude: initial.longitude),
                    span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
                ))
            } else if let firstGeo = targetPhotos.first(where: \.hasLocation),
                      let lat = firstGeo.latitude, let lon = firstGeo.longitude {
                selectedCoordinate = GeoCoordinate(latitude: lat, longitude: lon)
                cameraPosition = .region(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                    span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
                ))
            }
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private func schedulePlaceSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            results = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await performSearch(trimmed)
        }
    }

    private func runPlaceSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchTask = Task { await performSearch(trimmed) }
    }

    private func performSearch(_ text: String) async {
        isSearching = true
        let found = await PlaceSearchService.search(query: text)
        guard !Task.isCancelled else { return }
        results = found
        isSearching = false
    }

    private func pickSearchResult(_ item: PlaceSearchResult) {
        selectedCoordinate = item.coordinate
        selectedPlace = item.placeInfo
        results = []
        withAnimation(.easeInOut(duration: 0.3)) {
            cameraPosition = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: item.coordinate.latitude, longitude: item.coordinate.longitude),
                span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
            ))
        }
    }
}

// MARK: - GPX Track Auto-Match Sheet

/// Drop or import a `.gpx` track log to interpolate GPS coordinates for a shoot by capture timestamp.
struct GPXImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let targetPhotos: [Photo]

    @State private var track: GPXTrack?
    @State private var fileName: String?
    @State private var parseError: String?
    @State private var cameraOffsetMinutes: Int = TimeZone.current.secondsFromGMT() / 60
    @State private var suggestedOffsetNote: String?
    @State private var maxGapMinutes: Int = 30
    @State private var overwriteExisting = false
    @State private var showFileImporter = false
    @State private var isDropTargeted = false
    @State private var cameraPosition: MapCameraPosition = .automatic

    private static let gpxTypes: [UTType] = {
        var list: [UTType] = [.xml]
        if let gpx = UTType(filenameExtension: "gpx") {
            list.insert(gpx, at: 0)
        }
        return list
    }()

    private var summary: GPXMatchSummary {
        guard let track else {
            return GPXMatchSummary(matches: [], skippedAlreadyGeotagged: 0, skippedNoDate: 0, unmatchedOutOfRange: 0)
        }
        return GPXMatcher.match(
            photos: targetPhotos,
            track: track,
            cameraUTCOffsetSeconds: TimeInterval(cameraOffsetMinutes * 60),
            maxGapSeconds: TimeInterval(maxGapMinutes * 60),
            overwriteExisting: overwriteExisting
        )
    }

    private var trackPolylineCoords: [CLLocationCoordinate2D] {
        guard let track else { return [] }
        // Downsample very dense tracks for smooth MapKit polyline rendering.
        let pts = track.points
        let step = max(1, pts.count / 1000)
        var coords: [CLLocationCoordinate2D] = []
        coords.reserveCapacity(min(pts.count, 1002))
        for i in stride(from: 0, to: pts.count, by: step) {
            coords.append(CLLocationCoordinate2D(latitude: pts[i].latitude, longitude: pts[i].longitude))
        }
        if let last = pts.last {
            coords.append(CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude))
        }
        return coords
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Match GPX Track")
                        .font(.title2.bold())
                    Text("Auto-geotag \(targetPhotos.count) photo\(targetPhotos.count == 1 ? "" : "s") by matching capture timestamps against a GPX log.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Choose GPX…") { showFileImporter = true }
            }

            if let track {
                trackSummaryBar(track)
                controlsSection
                trackPreviewMap
                matchResultsList
            } else {
                dropZone
            }

            if let parseError {
                Label(parseError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            HStack {
                if track != nil {
                    let s = summary
                    Text("\(s.matches.count) matched · \(s.unmatchedOutOfRange) out of range"
                         + (s.skippedAlreadyGeotagged > 0 ? " · \(s.skippedAlreadyGeotagged) already geotagged" : "")
                         + (s.skippedNoDate > 0 ? " · \(s.skippedNoDate) undated" : ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Apply GPS to \(summary.matches.count) Photo\(summary.matches.count == 1 ? "" : "s")") {
                    let toApply = summary.matches
                    dismiss()
                    Task {
                        await model.applyGPXMatches(toApply)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(summary.matches.isEmpty || !model.canWrite)
            }
        }
        .padding(20)
        .frame(width: 680, height: track == nil ? 340 : 680)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.gpxTypes,
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                loadGPX(from: url)
            }
        }
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
            .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.45))
            .background(
                isDropTargeted ? Color.accentColor.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10)
            )
            .frame(maxHeight: .infinity)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.largeTitle)
                    Text("Drop a .gpx track file here")
                        .font(.headline)
                    Text("Supports GPX tracks from iPhone, Apple Watch, Garmin, and GPS loggers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let first = urls.first else { return false }
                loadGPX(from: first)
                return true
            } isTargeted: { isDropTargeted = $0 }
    }

    private func trackSummaryBar(_ track: GPXTrack) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath.fill")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name ?? fileName ?? "GPX Track")
                    .font(.callout.weight(.semibold))
                if let start = track.startDate, let end = track.endDate {
                    Text("\(track.points.count.formatted()) points · \(formatUTC(start)) – \(formatUTC(end)) UTC")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let note = suggestedOffsetNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var controlsSection: some View {
        HStack(spacing: 16) {
            Picker("Camera timezone", selection: $cameraOffsetMinutes) {
                ForEach(Self.timezoneOffsetOptions, id: \.self) { mins in
                    Text(Self.formatOffset(minutes: mins)).tag(mins)
                }
            }
            .frame(width: 240)

            Picker("Max gap", selection: $maxGapMinutes) {
                Text("5 min").tag(5)
                Text("15 min").tag(15)
                Text("30 min").tag(30)
                Text("1 hour").tag(60)
                Text("2 hours").tag(120)
                Text("6 hours").tag(360)
            }
            .frame(width: 170)

            Toggle("Overwrite existing GPS", isOn: $overwriteExisting)
        }
        .controlSize(.small)
    }

    private var trackPreviewMap: some View {
        Map(position: $cameraPosition) {
            if trackPolylineCoords.count >= 2 {
                MapPolyline(coordinates: trackPolylineCoords)
                    .stroke(Color.accentColor, lineWidth: 3)
            }
            ForEach(summary.matches.prefix(150)) { match in
                Annotation(
                    "",
                    coordinate: CLLocationCoordinate2D(
                        latitude: match.coordinate.latitude,
                        longitude: match.coordinate.longitude
                    )
                ) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                }
            }
        }
        .mapStyle(.standard)
        .frame(height: 190)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }

    private var matchResultsList: some View {
        Group {
            if summary.matches.isEmpty {
                ContentUnavailableView(
                    "No Photos Matched",
                    systemImage: "clock.badge.questionmark",
                    description: Text("Try adjusting the camera timezone offset or increasing the max gap tolerance.")
                )
                .frame(height: 150)
            } else {
                List(summary.matches) { match in
                    HStack(spacing: 10) {
                        RemoteImage(url: match.photo.url(size: .thumbnail), maxPixelSize: 96)
                            .frame(width: 32, height: 32)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(match.photo.title.isEmpty ? "Untitled" : match.photo.title)
                                .font(.callout)
                                .lineLimit(1)
                            if let taken = match.photo.formattedDateTaken {
                                Text(taken)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(String(format: "%.4f, %.4f", match.coordinate.latitude, match.coordinate.longitude))
                                .font(.caption.monospacedDigit())
                            Text(match.interpolated
                                ? "Interpolated (±\(Int(match.timeDeltaSeconds.rounded()))s)"
                                : "Exact / snapped (±\(Int(match.timeDeltaSeconds.rounded()))s)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .frame(height: 165)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            }
        }
    }

    private func loadGPX(from url: URL) {
        parseError = nil
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

        do {
            let parsed = try GPXParser.parse(url: url)
            track = parsed
            fileName = url.lastPathComponent

            if let suggested = GPXMatcher.suggestCameraUTCOffset(
                for: targetPhotos,
                track: parsed,
                maxGapSeconds: TimeInterval(maxGapMinutes * 60)
            ) {
                let mins = Int((suggested / 60.0).rounded())
                cameraOffsetMinutes = mins
                suggestedOffsetNote = "Auto-matched \(Self.formatOffset(minutes: mins))"
            } else {
                suggestedOffsetNote = nil
            }

            if let region = trackRegion(for: parsed) {
                cameraPosition = .region(region)
            }
        } catch {
            parseError = error.localizedDescription
        }
    }

    private func trackRegion(for track: GPXTrack) -> MKCoordinateRegion? {
        guard !track.points.isEmpty else { return nil }
        var minLat = Double.greatestFiniteMagnitude
        var maxLat = -Double.greatestFiniteMagnitude
        var minLon = Double.greatestFiniteMagnitude
        var maxLon = -Double.greatestFiniteMagnitude
        for pt in track.points {
            minLat = min(minLat, pt.latitude)
            maxLat = max(maxLat, pt.latitude)
            minLon = min(minLon, pt.longitude)
            maxLon = max(maxLon, pt.longitude)
        }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
            span: MKCoordinateSpan(
                latitudeDelta: max(0.015, (maxLat - minLat) * 1.35),
                longitudeDelta: max(0.015, (maxLon - minLon) * 1.35)
            )
        )
    }

    private func formatUTC(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    private static let timezoneOffsetOptions: [Int] = {
        var mins: [Int] = []
        for h in -12...14 {
            mins.append(h * 60)
            if h == 5 || h == 9 || h == -3 {
                mins.append(h * 60 + (h >= 0 ? 30 : -30))
            }
        }
        let current = TimeZone.current.secondsFromGMT() / 60
        if !mins.contains(current) { mins.append(current) }
        return mins.sorted()
    }()

    private static func formatOffset(minutes: Int) -> String {
        if minutes == 0 { return "UTC±00:00" }
        let sign = minutes > 0 ? "+" : "−"
        let absMin = abs(minutes)
        return String(format: "UTC%@%02d:%02d", sign, absMin / 60, absMin % 60)
    }
}
