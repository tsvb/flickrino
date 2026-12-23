import AppKit
import Charts
import FlickrKit
import SwiftUI
import UniformTypeIdentifiers

/// Main-window interactive library analytics workspace (no blocking modal sheet).
struct AnalyticsView: View {
    @Environment(AppModel.self) private var model

    @State private var scopeChoice = ScopeChoice.library
    @State private var analyzedPhotos: [Photo] = []
    @State private var cachedExif: [String: [ExifEntry]] = [:]
    @State private var analysis: LibraryAnalysis?
    @State private var missingExifCount = 0
    @State private var isLoadingScope = true
    @State private var isFetchingExif = false
    @State private var fetched = 0
    @State private var totalToFetch = 0
    @State private var topPhotosMode = TopMode.views
    @State private var runTask: Task<Void, Never>?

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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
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
                            model.focusSearchToken("camera:\(quoted(label))")
                        }
                    }
                    if !analysis.lenses.isEmpty {
                        barSection("Lenses", analysis.lenses) { label in
                            model.focusSearchToken("lens:\(quoted(label))")
                        }
                    }
                    if !analysis.focalLengths.isEmpty {
                        barSection("Focal lengths", analysis.focalLengths) { label in
                            let num = label.replacingOccurrences(of: "mm", with: "")
                            model.focusSearchToken("focal:\(num)")
                        }
                    }
                    if !analysis.apertures.isEmpty {
                        barSection("Apertures", analysis.apertures) { label in
                            let num = label.replacingOccurrences(of: "f/", with: "")
                            model.focusSearchToken("f:\(num)")
                        }
                    }
                    if !analysis.isoValues.isEmpty {
                        barSection("ISO", analysis.isoValues) { label in
                            let num = label.filter(\.isNumber)
                            if !num.isEmpty { model.focusSearchToken("iso:\(num)") }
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
                            model.focusSearchToken("year:\(label)")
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
            await computeInstantAnalysis()
        }
        .onAppear {
            if !model.selection.isEmpty {
                scopeChoice = .selection
            } else if model.lastLibrarySource != .photostream {
                scopeChoice = .lastView
            } else {
                scopeChoice = .library
            }
        }
        .onDisappear { runTask?.cancel() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(scopeDescription)
                        .font(.headline)
                    if model.isLocalIndexReady {
                        Text("Click any highlighted tile, bar, or tag to jump straight to those photos.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                Picker("Scope", selection: $scopeChoice) {
                    Text("Entire Library").tag(ScopeChoice.library)
                    if model.lastLibrarySource != .photostream {
                        Text(model.title(for: model.lastLibrarySource)).tag(ScopeChoice.lastView)
                    }
                    if !model.selection.isEmpty {
                        Text("Selected (\(model.selection.count))").tag(ScopeChoice.selection)
                    }
                }
                .labelsHidden()
                .frame(width: 170)

                if let analysis {
                    Menu {
                        Button("Export Photos as CSV…") { exportCSV() }
                        Button("Export Summary as JSON…") { exportJSON(analysis) }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .fixedSize()
                }
            }

            HStack(spacing: 10) {
                if isFetchingExif {
                    Button("Stop") { runTask?.cancel() }
                        .buttonStyle(.borderedProminent)
                    ProgressView(value: Double(fetched), total: Double(max(totalToFetch, 1)))
                        .frame(width: 180)
                    Text("Fetching EXIF \(fetched)/\(totalToFetch)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if missingExifCount > 0 {
                    Button("Fetch Missing EXIF (\(missingExifCount.formatted()))") {
                        runTask = Task { await fetchMissingExif() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(analyzedPhotos.isEmpty)
                    Text("1 API call per uncached photo; cached permanently to disk & search index.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !analyzedPhotos.isEmpty {
                    Label("All EXIF cached & indexed", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                }
            }
        }
    }

    private var scopeDescription: String {
        switch scopeChoice {
        case .selection:
            return "Analyzing \(analyzedPhotos.count.formatted()) selected photo\(analyzedPhotos.count == 1 ? "" : "s")"
        case .lastView:
            return "Analyzing \(analyzedPhotos.count.formatted()) photos in \(model.title(for: model.lastLibrarySource))"
        case .library:
            return "Analyzing all \(analyzedPhotos.count.formatted()) photos in your library"
        }
    }

    private func summaryTiles(_ analysis: LibraryAnalysis) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 10)], spacing: 10) {
            tile("Photos", analysis.photoCount.formatted())
            tile("With EXIF", analysis.withExif.formatted())
            tile("Total views", analysis.totalViews.formatted())
            tile("Total faves", analysis.totalFaves.formatted())
            tile("Geotagged", analysis.geotaggedCount.formatted(), action: analysis.geotaggedCount > 0 ? {
                model.focusSearchToken("is:geotagged")
            } : nil)
            tile("Private", analysis.privateCount.formatted(), action: analysis.privateCount > 0 ? {
                model.focusSearchToken("is:private")
            } : nil)
            tile("Untagged", analysis.untaggedCount.formatted(), action: analysis.untaggedCount > 0 ? {
                model.focusSearchToken("is:untagged")
            } : nil)
            if let median = analysis.medianISO {
                tile("Median ISO", "\(median)")
            }
            if let range = analysis.dateRange {
                tile("Span", "\(range.earliest.formatted(.dateTime.year()))–\(range.latest.formatted(.dateTime.year()))")
            }
        }
    }

    @ViewBuilder
    private func tile(_ label: String, _ value: String, action: (() -> Void)? = nil) -> some View {
        let card = VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                if action != nil && model.isLocalIndexReady {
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

        if let action, model.isLocalIndexReady {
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
                                    openInLightbox(photo)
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
                if onSelect != nil && model.isLocalIndexReady {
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
                if let onSelect, model.isLocalIndexReady {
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
                Text("Click a tag to filter")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            FlowLayout(spacing: 5) {
                ForEach(tags) { tally in
                    Button {
                        model.filterByTag(tally.label)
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
                }
            }
        }
    }

    private func computeInstantAnalysis() async {
        isLoadingScope = true
        defer { isLoadingScope = false }

        let photos: [Photo]
        switch scopeChoice {
        case .selection:
            photos = model.selectedPhotos
        case .lastView:
            photos = await model.photosInScope(model.lastLibrarySource)
        case .library:
            photos = await model.photosInScope(.photostream)
        }

        let allCached = await model.exifCache.allEntries()
        var scopedExif: [String: [ExifEntry]] = [:]
        var missing = 0
        for photo in photos {
            if let entries = allCached[photo.id] {
                scopedExif[photo.id] = entries
            } else {
                missing += 1
            }
        }

        analyzedPhotos = photos
        cachedExif = scopedExif
        missingExifCount = missing
        analysis = MetadataAnalyzer.analyze(photos: photos, exif: scopedExif)
    }

    private func fetchMissingExif() async {
        guard let client = model.client else { return }
        let photos = analyzedPhotos
        isFetchingExif = true
        fetched = 0
        totalToFetch = missingExifCount
        defer {
            isFetchingExif = false
            runTask = nil
        }

        let exif = await model.exifCache.fetch(for: photos, using: client) { done, total in
            Task { @MainActor in
                fetched = done
                totalToFetch = total
            }
        }
        await model.indexExifEntries(exif)
        cachedExif = exif
        let allCached = await model.exifCache.allEntries()
        missingExifCount = photos.filter { allCached[$0.id] == nil }.count
        analysis = MetadataAnalyzer.analyze(photos: photos, exif: exif)
    }

    private func quoted(_ value: String) -> String {
        value.contains(" ") ? "\"\(value)\"" : value
    }

    private func openInLightbox(_ photo: Photo) {
        if !model.photos.contains(where: { $0.id == photo.id }) {
            model.photos.insert(photo, at: 0)
        }
        model.openLightbox(for: photo.id)
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "flickrino-library.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = MetadataAnalyzer.exportCSV(photos: analyzedPhotos, exif: cachedExif)
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            model.report("Exported \(analyzedPhotos.count.formatted()) rows to \(url.lastPathComponent).", kind: .success)
        } catch {
            model.report(error)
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
