import AppKit
import Charts
import FlickrKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
private final class ExifFetchProgress {
    var isFetching = false
    var fetched = 0
    var total = 0
}

/// Main-window interactive library analytics workspace (no blocking modal sheet).
struct AnalyticsView: View {
    @Environment(AppModel.self) private var model

    @State private var scopeChoice: ScopeChoice?
    /// The selection when "Selected" was chosen. Opening a photo from here changes the live one.
    @State private var chosenPhotos: [Photo] = []
    @State private var analyzedCount = 0
    @State private var analysis: LibraryAnalysis?
    @State private var missingExifCount = 0
    @State private var isLoadingScope = true
    @State private var isExportingCSV = false
    @State private var topPhotosMode = TopMode.views
    @State private var runTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?
    @State private var exifProgress = ExifFetchProgress()

    enum ScopeChoice: String, CaseIterable, Identifiable {
        case library = "Entire Library"
        case lastView = "Last View"
        case selection = "Selected"
        var id: String { rawValue }
    }

    enum TopMode: String, CaseIterable, Identifiable {
        case views = "Most Viewed"
        case faves = "Most Faved"
        var id: String { rawValue }
    }

    private var activeScope: ScopeChoice {
        scopeChoice ?? defaultScopeChoice()
    }

    /// The view that holds the analyzed photos. A selection has none, so its numbers aren't links.
    private var gridSource: PhotoSource? {
        switch activeScope {
        case .library: return .photostream
        case .lastView: return model.lastLibrarySource
        case .selection: return nil
        }
    }

    private var canShowInGrid: Bool { model.isLocalIndexReady && gridSource != nil }

    private func showInGrid(_ token: String?) {
        guard let gridSource, let token else { return }
        model.focusSearchToken(token, in: gridSource)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                header

                if isLoadingScope {
                    ProgressView("Computing library analytics…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 60)
                } else if let analysis {
                    summaryTiles(analysis)
                    topPhotosSection(analysis)
                    if !analysis.cameras.isEmpty {
                        barSection("Cameras", analysis.cameras) { label in
                            showInGrid(ParsedSearchQuery.exactToken("camera", label))
                        }
                    }
                    if !analysis.lenses.isEmpty {
                        barSection("Lenses", analysis.lenses) { label in
                            showInGrid(ParsedSearchQuery.exactToken("lens", label))
                        }
                    }
                    if !analysis.focalLengths.isEmpty {
                        barSection("Focal lengths", analysis.focalLengths) { label in
                            let num = label.replacingOccurrences(of: "mm", with: "")
                            showInGrid("focal:\(num)")
                        }
                    }
                    if !analysis.apertures.isEmpty {
                        barSection("Apertures", analysis.apertures) { label in
                            let num = label.replacingOccurrences(of: "f/", with: "")
                            showInGrid("f:\(num)")
                        }
                    }
                    if !analysis.isoValues.isEmpty {
                        barSection("ISO", analysis.isoValues) { label in
                            let num = label.filter(\.isNumber)
                            if !num.isEmpty { showInGrid("iso:\(num)") }
                        }
                    }
                    if !analysis.shutterSpeeds.isEmpty {
                        barSection("Shutter speeds", analysis.shutterSpeeds, onSelect: nil)
                    }
                    if !analysis.orientations.isEmpty {
                        barSection("Orientations", analysis.orientations, onSelect: nil)
                    }
                    barSection("Time of day taken", analysis.byHour, onSelect: nil)
                    if !analysis.byYear.isEmpty {
                        barSection("By year", analysis.byYear) { label in
                            showInGrid("year:\(label)")
                        }
                    }
                    barSection("By month", analysis.byMonth, onSelect: nil)
                    if !analysis.tags.isEmpty { tagSection(analysis.tags) }
                }
            }
            .padding(20)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: scopeChoice) {
            if scopeChoice == nil {
                scopeChoice = defaultScopeChoice()
                return
            }
            runTask?.cancel()
            chosenPhotos = scopeChoice == .selection ? model.selectedPhotos : []
            await computeInstantAnalysis(for: activeScope)
        }
        .onChange(of: model.lastLibrarySource) { _, source in
            // The album or Smart View being analyzed was deleted.
            if source == .photostream, scopeChoice == .lastView { scopeChoice = .library }
        }
        .onDisappear {
            runTask?.cancel()
            exportTask?.cancel()
        }
    }

    private func defaultScopeChoice() -> ScopeChoice {
        if !model.selection.isEmpty {
            return .selection
        } else if model.lastLibrarySource != .photostream {
            return .lastView
        } else {
            return .library
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(scopeDescription)
                        .font(.headline)
                    if activeScope == .library && !model.isLocalIndexComplete {
                        Label("Your library is still being indexed, so these numbers are incomplete.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if canShowInGrid {
                        Text("Click any highlighted tile, bar, or tag to jump straight to those photos.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                Picker("Scope", selection: Binding(
                    get: { activeScope },
                    set: { scopeChoice = $0 }
                )) {
                    Text("Entire Library").tag(ScopeChoice.library)
                    if model.lastLibrarySource != .photostream {
                        Text(model.title(for: model.lastLibrarySource)).tag(ScopeChoice.lastView)
                    }
                    let selectedCount = activeScope == .selection ? chosenPhotos.count : model.selection.count
                    if activeScope == .selection || selectedCount > 0 {
                        Text("Selected (\(selectedCount.formatted()))").tag(ScopeChoice.selection)
                    }
                }
                .labelsHidden()
                .frame(width: 170)

                if let analysis {
                    Menu {
                        Button(isExportingCSV ? "Exporting CSV…" : "Export Photos as CSV…") {
                            exportCSV()
                        }
                        .disabled(isExportingCSV)
                        Button("Export Summary as JSON…") { exportJSON(analysis) }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .fixedSize()
                }
            }

            AnalyticsExifProgressRow(
                progress: exifProgress,
                missingExifCount: missingExifCount,
                analyzedCount: analyzedCount,
                callInterval: model.client?.bulkCallInterval ?? .zero,
                onStartFetch: {
                    runTask?.cancel()
                    let targetScope = activeScope
                    runTask = Task { await fetchMissingExif(for: targetScope) }
                },
                onStopFetch: {
                    runTask?.cancel()
                }
            )
        }
    }

    private var scopeDescription: String {
        switch activeScope {
        case .selection:
            return "Analyzing \(analyzedCount.formatted()) selected photo\(analyzedCount == 1 ? "" : "s")"
        case .lastView:
            return "Analyzing \(analyzedCount.formatted()) photos in \(model.title(for: model.lastLibrarySource))"
        case .library:
            return "Analyzing all \(analyzedCount.formatted()) photos in your library"
        }
    }

    private func summaryTiles(_ analysis: LibraryAnalysis) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 10)], spacing: 10) {
            tile("Photos", analysis.photoCount.formatted())
            tile("With EXIF", analysis.withExif.formatted())
            tile("Total views", analysis.totalViews.formatted())
            tile("Total faves", analysis.totalFaves.formatted())
            tile("Geotagged", analysis.geotaggedCount.formatted(), action: analysis.geotaggedCount > 0 ? {
                showInGrid("is:geotagged")
            } : nil)
            tile("Private", analysis.privateCount.formatted(), action: analysis.privateCount > 0 ? {
                showInGrid("is:private")
            } : nil)
            tile("Untagged", analysis.untaggedCount.formatted(), action: analysis.untaggedCount > 0 ? {
                showInGrid("is:untagged")
            } : nil)
            if let median = analysis.medianISO {
                tile("Median ISO", "\(median)")
            }
            if let range = analysis.dateRange {
                // Capture dates have no time zone and are stored as GMT.
                let year = Date.FormatStyle(timeZone: .gmt).year()
                tile("Span", "\(range.earliest.formatted(year))–\(range.latest.formatted(year))")
            }
        }
    }

    @ViewBuilder
    private func tile(_ label: String, _ value: String, action: (() -> Void)? = nil) -> some View {
        let card = VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                if action != nil && canShowInGrid {
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(value).font(.title3.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))

        if let action, canShowInGrid {
            Button(action: action) { card }
                .buttonStyle(.plain)
                .help("Filter grid by \(label.lowercased())")
        } else {
            card
        }
    }

    @ViewBuilder
    private func topPhotosSection(_ analysis: LibraryAnalysis) -> some View {
        let items = topPhotosMode == .views
            ? analysis.mostViewed.filter { $0.views > 0 }
            : analysis.mostFaved.filter { $0.faves > 0 }

        if !analysis.mostViewed.isEmpty || !analysis.mostFaved.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Top Photos").font(.headline)
                    Spacer()
                    Picker("", selection: $topPhotosMode) {
                        ForEach(TopMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }

                if items.isEmpty {
                    Text("No photos with \(topPhotosMode == .views ? "views" : "faves") in this scope.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(items) { photo in
                                Button {
                                    model.openLightbox(for: photo.id, in: items)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        RemoteImage(url: photo.url(size: .thumbnail), maxPixelSize: 320)
                                            .frame(width: 96, height: 96)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                        Text(photo.title.isEmpty ? "Untitled" : photo.title)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .frame(width: 96, alignment: .leading)
                                        Text(
                                            topPhotosMode == .views
                                                ? "\(photo.views.formatted()) views"
                                                : "\(photo.faves.formatted()) faves"
                                        )
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("Click to view in Lightbox")
                            }
                        }
                    }
                }
            }
        }
    }

    private func barSection(
        _ title: String,
        _ tallies: [Tally],
        onSelect: ((String) -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                if onSelect != nil && canShowInGrid {
                    Text("Click a bar to filter")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Chart(tallies) { tally in
                BarMark(
                    x: .value("Count", tally.count),
                    y: .value(title, tally.label)
                )
                .foregroundStyle(Color.accentColor.gradient)
                .annotation(position: .trailing) {
                    Text("\(tally.count)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .chartXAxis(.hidden)
            .chartOverlay { proxy in
                if let onSelect, canShowInGrid {
                    GeometryReader { _ in
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .onTapGesture { location in
                                if let label = proxy.value(atY: location.y, as: String.self) {
                                    onSelect(label)
                                }
                            }
                    }
                }
            }
            .frame(height: CGFloat(tallies.count) * 22 + 20)
        }
    }

    private func tagSection(_ tags: [Tally]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Most used tags").font(.headline)
                if gridSource != nil {
                    Text("Click a tag to filter")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            FlowLayout(spacing: 5) {
                ForEach(tags) { tally in
                    Button {
                        if let gridSource { model.openTagInGrid(tally.label, in: gridSource) }
                    } label: {
                        HStack(spacing: 4) {
                            Text(tally.label)
                            Text("\(tally.count)").foregroundStyle(.secondary)
                        }
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(gridSource != nil)
                }
            }
        }
    }

    private func loadPhotos(for choice: ScopeChoice) async -> [Photo] {
        switch choice {
        case .selection:
            return chosenPhotos
        case .lastView:
            return await model.photosInScope(model.lastLibrarySource)
        case .library:
            return await model.photosInScope(.photostream)
        }
    }

    private func computeInstantAnalysis(for choice: ScopeChoice) async {
        isLoadingScope = true
        defer { isLoadingScope = false }

        let photos = await loadPhotos(for: choice)
        defer { releaseInBackground(photos) }
        guard !Task.isCancelled else { return }

        let computed = await Self.analyze(photos, exifCache: model.exifCache)
        guard !Task.isCancelled, activeScope == choice else { return }
        analyzedCount = photos.count
        missingExifCount = computed.missingExif
        analysis = computed.analysis
    }

    /// Runs off the main thread from end to end; even collecting the IDs of 100,000 photos takes
    /// longer than a frame.
    private nonisolated static func analyze(
        _ photos: [Photo],
        exifCache: ExifCache
    ) async -> (analysis: LibraryAnalysis, missingExif: Int) {
        let photoIDs = Set(photos.map(\.id))
        let exif = await exifCache.allEntries(for: photoIDs, onlyTags: MetadataAnalyzer.exifTags)
        let missing = photos.reduce(into: 0) { count, photo in
            if exif[photo.id] == nil { count += 1 }
        }
        return (MetadataAnalyzer.analyze(photos: photos, exif: exif), missing)
    }

    private func fetchMissingExif(for choice: ScopeChoice) async {
        guard let client = model.client else { return }
        let photos = await loadPhotos(for: choice)
        guard !Task.isCancelled, !photos.isEmpty else { return }

        exifProgress.isFetching = true
        exifProgress.fetched = 0
        exifProgress.total = missingExifCount
        defer {
            exifProgress.isFetching = false
            if !Task.isCancelled { runTask = nil }
        }

        let throttle = ExifProgressThrottle()
        let progressBox = exifProgress
        await model.exifCache.fetchMissing(for: photos, using: client) { done, total in
            guard throttle.shouldEmit(done: done, total: total) else { return }
            Task { @MainActor in
                progressBox.fetched = done
                progressBox.total = total
            }
        }
        // Stop keeps whatever was fetched, so the charts are refreshed even when canceled.
        guard activeScope == choice else { return }

        // `ExifCache` already wrote the new entries and their search rows.
        await model.refreshIndexStats()
        let computed = await Self.analyze(photos, exifCache: model.exifCache)
        guard activeScope == choice else { return }
        analyzedCount = photos.count
        missingExifCount = computed.missingExif
        analysis = computed.analysis
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "flickrino-library.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let targetScope = activeScope
        exportTask?.cancel()
        isExportingCSV = true
        exportTask = Task {
            defer { isExportingCSV = false }
            let photos = await loadPhotos(for: targetScope)
            guard !Task.isCancelled else { return }
            let photoIDs = Set(photos.map(\.id))
            let scopedExif = await model.exifCache.allEntries(for: photoIDs, onlyTags: MetadataAnalyzer.exifTags)
            guard !Task.isCancelled else { return }

            let result: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let csv = MetadataAnalyzer.exportCSV(photos: photos, exif: scopedExif)
                    try csv.write(to: url, atomically: true, encoding: .utf8)
                    return .success(photos.count)
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case let .success(count):
                model.report("Exported \(count.formatted()) rows to \(url.lastPathComponent).", kind: .success)
            case let .failure(error):
                model.report(error)
            }
        }
    }

    private func exportJSON(_ analysis: LibraryAnalysis) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "flickrino-analytics.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try MetadataAnalyzer.exportSummaryJSON(analysis)
            try data.write(to: url, options: .atomic)
            model.report("Exported analytics summary to \(url.lastPathComponent).", kind: .success)
        } catch {
            model.report(error)
        }
    }
}

private struct AnalyticsExifProgressRow: View {
    let progress: ExifFetchProgress
    let missingExifCount: Int
    let analyzedCount: Int
    let callInterval: Duration
    let onStartFetch: () -> Void
    let onStopFetch: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if progress.isFetching {
                Button("Stop", action: onStopFetch)
                    .buttonStyle(.borderedProminent)
                ProgressView(value: Double(progress.fetched), total: Double(max(progress.total, 1)))
                    .frame(width: 180)
                Text("Fetching EXIF \(progress.fetched)/\(progress.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if missingExifCount > 0 {
                Button("Fetch Missing EXIF (\(missingExifCount.formatted()))", action: onStartFetch)
                    .buttonStyle(.borderedProminent)
                    .disabled(analyzedCount == 0)
                Text(Self.explanation(missing: missingExifCount, interval: callInterval))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if analyzedCount > 0 {
                Label("All EXIF cached & indexed", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
            }
        }
    }

    private static func explanation(missing: Int, interval: Duration) -> String {
        guard interval > .zero else {
            return "1 API call per uncached photo; cached permanently in SQLite & search index."
        }
        let time = (interval * missing).formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 2, zeroValueUnits: .hide, fractionalPart: .hide(rounded: .up)))
        return "Takes about \(time), because everyone who uses \(AppInfo.name) shares Flickr\u{2019}s hourly limit. Leaving Analytics stops it, but what was fetched is kept, so you can go on later. With your own key in Settings \u{2192} Flickr, it\u{2019}s faster."
    }
}

private final class ExifProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: CFAbsoluteTime = 0

    func shouldEmit(done: Int, total: Int) -> Bool {
        if done >= total { return true }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if now - lastEmit >= 0.1 {
            lastEmit = now
            return true
        }
        return false
    }
}
