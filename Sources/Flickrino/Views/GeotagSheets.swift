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
    @State private var searchToken = UUID()
    @State private var showBulkConfirmation = false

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
                            searchTask?.cancel()
                            searchTask = nil
                            searchToken = UUID()
                            isSearching = false
                            query = ""
                            results = []
                        } label: {
                            Image(systemName: "xmark.circle.fill").accessibilityLabel("Clear search")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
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
                    .keyboardShortcut(.cancelAction)
                Button("Set Location") {
                    guard selectedCoordinate != nil else { return }
                    if targetPhotos.count > 1 {
                        showBulkConfirmation = true
                    } else {
                        commitSelectedLocation()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCoordinate == nil || !model.canWrite)
            }
        }
        .padding(20)
        .frame(width: 620)
        .confirmationDialog(
            "Set location on \(targetPhotos.count.formatted()) photos?",
            isPresented: $showBulkConfirmation,
            titleVisibility: .visible
        ) {
            Button("Set Location on \(targetPhotos.count.formatted()) Photos") {
                commitSelectedLocation()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.confirmationMessage(for: targetPhotos))
        }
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
            searchTask = nil
            searchToken = UUID()
            isSearching = false
        }
    }

    /// What giving several photos the same location changes, for a confirmation.
    static func confirmationMessage(for targetPhotos: [Photo]) -> String {
        let publicCount = targetPhotos.filter(\.isPublic).count
        let existingGeoCount = targetPhotos.filter(\.hasLocation).count
        var parts: [String] = [
            "Updates GPS coordinates on \(targetPhotos.count.formatted()) photos on Flickr."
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

    private func commitSelectedLocation() {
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

    private func schedulePlaceSearch() {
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
            await performSearch(trimmed, token: token)
        }
    }

    private func runPlaceSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchToken = UUID()
            isSearching = false
            return
        }
        let token = UUID()
        searchToken = token
        searchTask = Task { await performSearch(trimmed, token: token) }
    }

    private func performSearch(_ text: String, token: UUID) async {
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

    /// `nil` matches every photo without a location that was taken around the track's dates.
    let targetPhotos: [Photo]?

    private struct MatchParams: Equatable {
        let trackPointCount: Int
        let cameraOffsetMinutes: Int
        let maxGapMinutes: Int
        let overwriteExisting: Bool
    }

    private static let emptySummary = GPXMatchSummary(
        matches: [],
        skippedAlreadyGeotagged: 0,
        skippedNoDate: 0,
        unmatchedOutOfRange: 0
    )

    private static let allowedGPXExtensions: Set<String> = ["gpx", "xml"]

    @State private var track: GPXTrack?
    @State private var photosToMatch: [Photo] = []
    @State private var fileName: String?
    @State private var parseError: String?
    @State private var isParsingGPX = false
    @State private var isMatching = false
    @State private var cameraOffsetMinutes: Int = TimeZone.current.secondsFromGMT() / 60
    @State private var suggestedOffset: GPXMatcher.CameraOffsetSuggestion?
    @State private var maxGapMinutes: Int = 30
    @State private var overwriteExisting = false
    @State private var showFileImporter = false
    @State private var isDropTargeted = false
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var summary: GPXMatchSummary = GPXImportSheet.emptySummary
    @State private var trackPolylineCoords: [CLLocationCoordinate2D] = []
    @State private var lastMatchedParams: MatchParams?
    @State private var parseTask: Task<Void, Never>?
    @State private var parseToken = UUID()
    @State private var matchTask: Task<Void, Never>?
    @State private var matchToken = UUID()
    @State private var showApplyConfirmation = false

    private static let gpxTypes: [UTType] = {
        var list: [UTType] = [.xml]
        if let gpx = UTType(filenameExtension: "gpx") {
            list.insert(gpx, at: 0)
        }
        return list
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Match GPX Track")
                        .font(.title2.bold())
                    Text(introduction)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Choose GPX…") { showFileImporter = true }
                    .disabled(isParsingGPX)
            }

            if isParsingGPX {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Parsing GPX track & matching camera timezone…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let track {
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
                    if isMatching {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Matching timestamps…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        let s = summary
                        Text("\(s.matches.count) matched · \(s.unmatchedOutOfRange) out of range"
                             + (s.skippedAlreadyGeotagged > 0 ? " · \(s.skippedAlreadyGeotagged) already geotagged" : "")
                             + (s.skippedNoDate > 0 ? " · \(s.skippedNoDate) undated" : ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply GPS to \(summary.matches.count) Photo\(summary.matches.count == 1 ? "" : "s")") {
                    guard !summary.matches.isEmpty else { return }
                    if summary.matches.count > 1 || overwriteExisting {
                        showApplyConfirmation = true
                    } else {
                        commitMatches()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(summary.matches.isEmpty || !model.canWrite || isParsingGPX || isMatching)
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
        .confirmationDialog(
            gpxApplyConfirmationTitle,
            isPresented: $showApplyConfirmation,
            titleVisibility: .visible
        ) {
            Button("Apply GPS to \(summary.matches.count.formatted()) Photo\(summary.matches.count == 1 ? "" : "s")") {
                commitMatches()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(gpxApplyConfirmationMessage)
        }
        .onChange(of: cameraOffsetMinutes) {
            if cameraOffsetMinutes != suggestedOffset.map(Self.minutes) { suggestedOffset = nil }
            scheduleRematch()
        }
        .onChange(of: maxGapMinutes) {
            scheduleRematch()
        }
        .onChange(of: overwriteExisting) {
            scheduleRematch()
        }
        .onDisappear {
            parseTask?.cancel()
            parseTask = nil
            matchTask?.cancel()
            matchTask = nil
        }
    }

    private var introduction: String {
        guard let targetPhotos else {
            return "Geotag photos without a location by matching when they were taken against a GPX track."
        }
        return "Geotag \(targetPhotos.count.formatted()) photo\(targetPhotos.count == 1 ? "" : "s") by matching when they were taken against a GPX track."
    }

    private var gpxApplyConfirmationTitle: String {
        let count = summary.matches.count
        return "Apply GPX coordinates to \(count.formatted()) photo\(count == 1 ? "" : "s")?"
    }

    private var gpxApplyConfirmationMessage: String {
        let matches = summary.matches
        let publicCount = matches.filter(\.photo.isPublic).count
        let overwriteCount = matches.filter(\.photo.hasLocation).count
        var parts: [String] = [
            "Writes interpolated GPS coordinates to \(matches.count.formatted()) photo\(matches.count == 1 ? "" : "s") on Flickr."
        ]
        if publicCount > 0 {
            parts.append("\(publicCount.formatted()) of these \(publicCount == 1 ? "photo is" : "photos are") public, so their location will be publicly visible.")
        } else {
            parts.append("None of these photos are public.")
        }
        if overwriteCount > 0 {
            parts.append("Existing GPS coordinates on \(overwriteCount.formatted()) already geotagged photo\(overwriteCount == 1 ? "" : "s") will be overwritten.")
        }
        return parts.joined(separator: " ")
    }

    private func commitMatches() {
        let toApply = summary.matches
        guard !toApply.isEmpty else { return }
        dismiss()
        Task {
            await model.applyGPXMatches(toApply)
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
            if let suggestedOffset {
                let color = suggestedOffset.isAmbiguous ? Color.orange : Color.accentColor
                Text(suggestedOffset.isAmbiguous
                    ? "Check the time zone"
                    : "Auto-matched \(Self.formatOffset(minutes: Self.minutes(suggestedOffset)))")
                    .font(.caption)
                    .foregroundStyle(color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(color.opacity(0.12), in: Capsule())
                    .help(suggestedOffset.isAmbiguous
                        ? "Several time zones match these photos equally well. Choose the one the camera was set to."
                        : "This time zone matches the most photos")
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var controlsSection: some View {
        HStack(spacing: 16) {
            Picker("Camera timezone", selection: $cameraOffsetMinutes) {
                ForEach(timezoneOffsetOptions, id: \.self) { mins in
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

            if targetPhotos != nil {
                Toggle("Overwrite existing GPS", isOn: $overwriteExisting)
            }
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
                    description: Text(photosToMatch.isEmpty
                        ? "No photos without a location were taken around this track\u{2019}s dates. To replace existing locations, select those photos first."
                        : "Try adjusting the camera timezone offset or increasing the max gap tolerance.")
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
        parseTask?.cancel()
        matchTask?.cancel()
        parseError = nil

        let ext = url.pathExtension.lowercased()
        guard Self.allowedGPXExtensions.contains(ext) else {
            parseError = "Only .gpx or .xml track files can be imported."
            return
        }

        let token = UUID()
        parseToken = token
        isParsingGPX = true

        let gapMinutes = maxGapMinutes
        let overwrite = overwriteExisting

        parseTask = Task {
            defer {
                if parseToken == token {
                    isParsingGPX = false
                }
            }

            let outcome: Result<(
                track: GPXTrack,
                polylineCoords: [(lat: Double, lon: Double)],
                bounds: (centerLat: Double, centerLon: Double, latDelta: Double, lonDelta: Double)?
            ), Error> = await Task.detached(priority: .userInitiated) {
                let needsScope = url.startAccessingSecurityScopedResource()
                defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

                do {
                    guard SecureFileIO.isRegularNonSymlinkFile(url) else {
                        throw GPXError.unsupportedFile
                    }
                    if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
                       let fileSize = values.fileSize,
                       fileSize > GPXParser.maxFileBytes {
                        throw GPXError.fileTooLarge(maxBytes: GPXParser.maxFileBytes)
                    }
                    try Task.checkCancellation()

                    let parsed = try GPXParser.parse(url: url)
                    try Task.checkCancellation()

                    let pts = parsed.points
                    let step = max(1, pts.count / 1000)
                    var polyline: [(lat: Double, lon: Double)] = []
                    polyline.reserveCapacity(min(pts.count, 1002))
                    for i in stride(from: 0, to: pts.count, by: step) {
                        polyline.append((pts[i].latitude, pts[i].longitude))
                    }
                    if let last = pts.last {
                        polyline.append((last.latitude, last.longitude))
                    }

                    let bounds: (Double, Double, Double, Double)?
                    if pts.isEmpty {
                        bounds = nil
                    } else {
                        var minLat = Double.greatestFiniteMagnitude
                        var maxLat = -Double.greatestFiniteMagnitude
                        var minLon = Double.greatestFiniteMagnitude
                        var maxLon = -Double.greatestFiniteMagnitude
                        for pt in pts {
                            minLat = min(minLat, pt.latitude)
                            maxLat = max(maxLat, pt.latitude)
                            minLon = min(minLon, pt.longitude)
                            maxLon = max(maxLon, pt.longitude)
                        }
                        bounds = (
                            (minLat + maxLat) / 2,
                            (minLon + maxLon) / 2,
                            max(0.015, (maxLat - minLat) * 1.35),
                            max(0.015, (maxLon - minLon) * 1.35)
                        )
                    }

                    return .success((parsed, polyline, bounds))
                } catch {
                    return .failure(error)
                }
            }.value

            guard !Task.isCancelled, parseToken == token else { return }

            switch outcome {
            case let .success(result):
                let parsed = result.track
                let photos: [Photo]
                if let targetPhotos {
                    photos = targetPhotos
                } else {
                    photos = await model.ungeotaggedPhotos(around: parsed)
                }
                let matched = await Task.detached(priority: .userInitiated) {
                    let suggestion = GPXMatcher.suggestCameraUTCOffset(
                        for: photos,
                        track: parsed,
                        maxGapSeconds: TimeInterval(gapMinutes * 60)
                    )
                    let offset = suggestion.map(Self.minutes)
                        ?? Int((GPXMatcher.localUTCOffset(on: parsed) / 60).rounded())
                    let summary = GPXMatcher.match(
                        photos: photos,
                        track: parsed,
                        cameraUTCOffsetSeconds: TimeInterval(offset * 60),
                        maxGapSeconds: TimeInterval(gapMinutes * 60),
                        overwriteExisting: overwrite
                    )
                    return (suggestion: suggestion, offsetMinutes: offset, summary: summary)
                }.value
                guard !Task.isCancelled, parseToken == token else { return }

                let params = MatchParams(
                    trackPointCount: parsed.points.count,
                    cameraOffsetMinutes: matched.offsetMinutes,
                    maxGapMinutes: gapMinutes,
                    overwriteExisting: overwrite
                )
                lastMatchedParams = params
                track = parsed
                photosToMatch = photos
                fileName = url.lastPathComponent
                cameraOffsetMinutes = matched.offsetMinutes
                suggestedOffset = matched.suggestion
                summary = matched.summary
                trackPolylineCoords = result.polylineCoords.map {
                    CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
                }
                if let bounds = result.bounds {
                    cameraPosition = .region(MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: bounds.centerLat, longitude: bounds.centerLon),
                        span: MKCoordinateSpan(latitudeDelta: bounds.latDelta, longitudeDelta: bounds.lonDelta)
                    ))
                }
            case let .failure(error):
                if !(error is CancellationError) {
                    parseError = HardenedSession.redactSensitiveText(error.localizedDescription)
                }
            }
        }
    }

    private func scheduleRematch() {
        guard let currentTrack = track else { return }
        let params = MatchParams(
            trackPointCount: currentTrack.points.count,
            cameraOffsetMinutes: cameraOffsetMinutes,
            maxGapMinutes: maxGapMinutes,
            overwriteExisting: overwriteExisting
        )
        matchTask?.cancel()
        if lastMatchedParams == params {
            // Back to the settings already on screen: drop any match still running for others.
            matchToken = UUID()
            isMatching = false
            return
        }

        let token = UUID()
        matchToken = token
        isMatching = true

        let photosSnapshot = photosToMatch
        matchTask = Task {
            defer {
                if matchToken == token {
                    isMatching = false
                }
            }
            let computed = await Task.detached(priority: .userInitiated) {
                GPXMatcher.match(
                    photos: photosSnapshot,
                    track: currentTrack,
                    cameraUTCOffsetSeconds: TimeInterval(params.cameraOffsetMinutes * 60),
                    maxGapSeconds: TimeInterval(params.maxGapMinutes * 60),
                    overwriteExisting: params.overwriteExisting
                )
            }.value
            guard !Task.isCancelled, matchToken == token else { return }
            lastMatchedParams = params
            summary = computed
        }
    }

    private func formatUTC(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    /// Every whole hour plus the offsets real time zones use, such as UTC+05:45, in winter and summer.
    private static let knownOffsets: Set<Int> = {
        let now = Date()
        let halfYearLater = now.addingTimeInterval(182 * 86_400)
        var offsets = Set((-12...14).map { $0 * 60 })
        for zone in TimeZone.knownTimeZoneIdentifiers.compactMap(TimeZone.init(identifier:)) {
            offsets.insert(zone.secondsFromGMT(for: now) / 60)
            offsets.insert(zone.secondsFromGMT(for: halfYearLater) / 60)
        }
        return offsets
    }()

    private var timezoneOffsetOptions: [Int] {
        Self.knownOffsets.union([cameraOffsetMinutes]).sorted()
    }

    nonisolated private static func minutes(_ suggestion: GPXMatcher.CameraOffsetSuggestion) -> Int {
        Int((suggestion.offsetSeconds / 60).rounded())
    }

    nonisolated private static func formatOffset(minutes: Int) -> String {
        if minutes == 0 { return "UTC±00:00" }
        let sign = minutes > 0 ? "+" : "−"
        let absMin = abs(minutes)
        return String(format: "UTC%@%02d:%02d", sign, absMin / 60, absMin % 60)
    }
}
