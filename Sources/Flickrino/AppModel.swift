import AppKit
import FlickrKit
import Observation
import SwiftUI

enum SmartView: String, CaseIterable, Hashable, Identifiable {
    case untagged
    case noDescription
    case privatePhotos
    case mostViewed
    case videos
    case aiAnalyzed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .untagged: return "Untagged"
        case .noDescription: return "No Description"
        case .privatePhotos: return "Private"
        case .mostViewed: return "Most Viewed"
        case .videos: return "Videos"
        case .aiAnalyzed: return "AI Analyzed"
        }
    }

    var systemImage: String {
        switch self {
        case .untagged: return "tag.slash"
        case .noDescription: return "text.badge.minus"
        case .privatePhotos: return "lock"
        case .mostViewed: return "eye"
        case .videos: return "video"
        case .aiAnalyzed: return "sparkles"
        }
    }

    /// Merges this smart view's preset constraints with any active user filter.
    func applying(to base: PhotoFilter) -> PhotoFilter {
        var merged = base
        func appendToken(_ token: String) {
            merged.text = merged.text.isEmpty ? token : "\(token) \(merged.text)"
        }
        switch self {
        case .untagged:
            appendToken("is:untagged")
        case .noDescription:
            appendToken("is:no-description")
        case .privatePhotos:
            appendToken("is:private")
        case .mostViewed:
            if merged.sort == nil { merged.sort = .interestingnessDesc }
        case .videos:
            merged.media = .videos
        case .aiAnalyzed:
            appendToken("is:analyzed")
        }
        return merged
    }
}

enum PhotoSource: Hashable {
    case photostream
    case notInAlbum
    case smart(SmartView)
    case customSmart(UUID)
    case album(String)
    case places
    case duplicates
    case tags
    case aiQueue
    case analytics

    var title: String {
        switch self {
        case .photostream: return "Photostream"
        case .notInAlbum: return "Not in an album"
        case let .smart(view): return view.title
        case .customSmart: return "Smart View"
        case .album: return "Album"
        case .places: return "Places"
        case .duplicates: return "Duplicates"
        case .tags: return "Tags"
        case .aiQueue: return "AI Queue"
        case .analytics: return "Analytics"
        }
    }

    /// True for full-window workspaces that replace the photo grid rather than fetching a photo list.
    var isWorkspace: Bool {
        switch self {
        case .places, .duplicates, .tags, .aiQueue, .analytics: return true
        default: return false
        }
    }

    /// Which Flickr method backs this view when falling back to live API calls.
    var method: PhotoFilter.Method {
        switch self {
        case .photostream, .smart, .customSmart, .places, .duplicates, .tags, .aiQueue, .analytics: return .search
        case .notInAlbum: return .notInSet
        case .album: return .photoset
        }
    }

    var indexScope: IndexScope {
        switch self {
        case .photostream, .smart, .customSmart, .places, .duplicates, .tags, .aiQueue, .analytics: return .all
        case .notInAlbum: return .notInAlbum
        case let .album(id): return .album(id)
        }
    }
}

struct Banner: Identifiable {
    enum Kind { case info, success, failure }
    let id = UUID()
    var kind: Kind
    var message: String
}

@MainActor
@Observable
final class AppModel {
    private static let visionSettingsKey = "flickrino.visionSettings.v1"
    private static let savedSmartViewsKey = "flickrino.savedSmartViews.v1"
    private static let localPageSize = 200

    // MARK: Credentials

    var app = FlickrAppCredentials(key: "", secret: "")
    var token: FlickrAccessToken?
    var permission: FlickrPermission = .read
    var anthropicKey = ""
    var geminiKey = ""
    var googleOAuthClientID = ""
    var googleOAuthClientSecret = ""
    var googleOAuthToken: GoogleOAuthToken?
    var visionSettings: VisionSettings {
        didSet {
            if let data = try? JSONEncoder().encode(visionSettings) {
                UserDefaults.standard.set(data, forKey: Self.visionSettingsKey)
            }
        }
    }
    /// The record as last read or written, so a partial save can't drop fields.
    private var stored = StoredCredentials()
    /// True until the keychain has been read. Kept separate from "not configured"
    /// so the UI doesn't flash the setup prompt at every launch.
    var isLoadingCredentials = true

    // MARK: Library

    var albums: [Album] = []
    var photos: [Photo] = []
    var source: PhotoSource = .photostream
    /// Remembers the last photo-browsing view when switching into Analytics or AI Queue.
    var lastLibrarySource: PhotoSource = .photostream
    var selection: Set<String> = []
    var searchText = ""
    var filter = PhotoFilter()
    var savedSmartViews: [SavedSmartView] {
        didSet {
            if let data = try? JSONEncoder().encode(savedSmartViews) {
                UserDefaults.standard.set(data, forKey: Self.savedSmartViewsKey)
            }
        }
    }
    var availableTags: [String] = []
    var tagCounts: [TagCount] = []
    var dismissedTagVariantGroupIDs: Set<String> = []

    // MARK: Places Map Workspace

    var mapPhotos: [Photo] = []
    var ungeotaggedMapPhotos: [Photo] = []
    var placeCounts: [PlaceCount] = []
    var isLoadingMapPhotos = false
    /// When set (e.g. by clicking the Inspector mini-map), Places centers & selects this photo.
    var mapFocusPhotoID: String?
    var mapFocusRequestID = UUID()

    // MARK: Duplicate & Burst Finder

    var duplicateGroups: [DuplicateGroup] = []
    var dismissedDuplicateGroupIDs: Set<String> = []
    var duplicateAlbumMemberships: [String: [Album]] = [:]
    var isScanningDuplicates = false
    var duplicateScanLabel: String?
    var duplicateScanProgress: Double?
    private var duplicateScanTask: Task<Void, Never>?

    // MARK: Reverse Geocoding

    var isGeocodingPlaces = false
    var geocodeStatusLabel: String?
    var geocodeProgress: Double?
    private let placeGeocoder = PlaceGeocoder()
    private var geocodeTask: Task<Void, Never>?
    private var singlePlaceTask: Task<Void, Never>?

    var page = 1
    var totalPages = 1
    var totalPhotos = 0
    var isLoadingPhotos = false
    var isLoadingMore = false
    var photoLoadError: String?

    // MARK: Local SQLite FTS5 Index

    let libraryIndex = LibraryIndex()
    var indexStats = IndexStats()
    var isSyncingIndex = false
    var syncStatusLabel: String?
    var syncFraction: Double?
    var lastSearchDurationMs: Double?

    var isLocalIndexReady: Bool {
        indexStats.isPopulated && (indexStats.userID == nil || indexStats.userID == token?.userID)
    }

    // MARK: Per-photo detail

    var exifEntries: [ExifEntry] = []
    var isLoadingExif = false
    var selectedPhotoAlbums: [Album] = []
    var selectedPhotoPlace: PlaceInfo?
    var visionResults: [String: VisionResult] = [:]

    // MARK: Chrome

    var lightboxPhotoID: String?
    /// Optional explicit photo strip for Lightbox (e.g. a map cluster or Places map).
    var lightboxPhotoContext: [Photo]?
    /// When set, Lightbox opens directly in 2-up Side-by-Side Compare mode against this second photo.
    var lightboxComparePhotoID: String?
    var banner: Banner?
    var busyMessage: String?
    var progress: Double?

    let exifCache = ExifCache()
    let visionQueue = VisionQueue()

    // In-flight task tracking to cancel stale requests when navigating or typing rapidly.
    private var photoLoadTask: Task<Void, Never>?
    private var photoLoadGeneration = 0
    private var exifLoadTask: Task<Void, Never>?
    private var searchDebounceTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.visionSettingsKey),
           let decoded = try? JSONDecoder().decode(VisionSettings.self, from: data) {
            visionSettings = decoded
        } else {
            visionSettings = VisionSettings()
        }
        if let data = UserDefaults.standard.data(forKey: Self.savedSmartViewsKey),
           let decoded = try? JSONDecoder().decode([SavedSmartView].self, from: data) {
            savedSmartViews = decoded
        } else {
            savedSmartViews = []
        }
    }

    var isConfigured: Bool { app.isFilled }
    var isConnected: Bool { token != nil }

    var client: FlickrClient? {
        guard app.isFilled else { return nil }
        return FlickrClient(app: app, token: token, permission: permission)
    }

    /// The key to actually send, falling back to the environment.
    var effectiveAnthropicKey: String {
        CredentialStore.anthropicKey(from: stored.with(anthropicKey: anthropicKey)) ?? ""
    }

    var hasAnthropicKey: Bool { !effectiveAnthropicKey.isEmpty }

    var effectiveGeminiKey: String {
        CredentialStore.geminiKey(from: stored.with(geminiKey: geminiKey)) ?? ""
    }

    var hasGeminiKey: Bool { !effectiveGeminiKey.isEmpty }

    var canRunVision: Bool {
        switch visionSettings.provider {
        case .appleOnDevice:
            return true
        case .applePrivateCloud:
            return AppleVisionAnalyzer.status().privateCloudAvailable
        case .gemini:
            switch visionSettings.geminiAuthMode {
            case .apiKey: return hasGeminiKey && !visionSettings.geminiModel.trimmingCharacters(in: .whitespaces).isEmpty
            case .googleOAuth: return googleOAuthToken != nil && !visionSettings.geminiModel.trimmingCharacters(in: .whitespaces).isEmpty
            }
        case .claude:
            return hasAnthropicKey
        case .localServer:
            return !visionSettings.localServerURL.trimmingCharacters(in: .whitespaces).isEmpty
                && !visionSettings.localServerModel.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    var visionUnavailableReason: String? {
        switch visionSettings.provider {
        case .appleOnDevice:
            return nil
        case .applePrivateCloud:
            let status = AppleVisionAnalyzer.status()
            return status.privateCloudAvailable ? nil : status.privateCloudSummary
        case .gemini:
            switch visionSettings.geminiAuthMode {
            case .apiKey:
                return hasGeminiKey ? nil : "Add a Gemini API key in Settings → AI (Google AI Studio has a free tier), or switch to Apple On-Device."
            case .googleOAuth:
                return googleOAuthToken != nil ? nil : "Sign in with your Google Cloud OAuth client in Settings → AI, or switch to API Key mode."
            }
        case .claude:
            return hasAnthropicKey ? nil : "Add an Anthropic API key in Settings → AI, or switch to Apple On-Device."
        case .localServer:
            return canRunVision ? nil : "Configure a local server URL and open-weight model (such as gemma3:12b) in Settings → AI."
        }
    }

    /// Resolves a fresh Gemini credential (automatically refreshing Google OAuth tokens when expired).
    func resolveGeminiCredential() async throws -> GeminiCredential {
        switch visionSettings.geminiAuthMode {
        case .apiKey:
            let key = effectiveGeminiKey
            guard !key.isEmpty else {
                throw VisionError.providerUnavailable("Add a Gemini API key in Settings → AI.")
            }
            return .apiKey(key)
        case .googleOAuth:
            guard let existing = googleOAuthToken else {
                throw VisionError.providerUnavailable("Sign in with Google Cloud OAuth in Settings → AI.")
            }
            if !existing.isExpired {
                return .bearerToken(existing.accessToken)
            }
            let refreshed = try await GoogleOAuthService.refresh(
                clientID: googleOAuthClientID,
                clientSecret: googleOAuthClientSecret,
                token: existing
            )
            adoptGoogleOAuthToken(refreshed)
            return .bearerToken(refreshed.accessToken)
        }
    }

    func makeVisionExecutionContext() async -> VisionExecutionContext {
        let geminiCred: GeminiCredential?
        if visionSettings.provider == .gemini {
            geminiCred = try? await resolveGeminiCredential()
        } else {
            geminiCred = nil
        }
        return VisionExecutionContext(
            anthropicKey: effectiveAnthropicKey,
            geminiCredential: geminiCred,
            settings: visionSettings
        )
    }

    var canWrite: Bool { permission == .write || permission == .delete }
    var canDelete: Bool { permission == .delete }

    var selectedPhotos: [Photo] {
        if source == .places {
            let fromMap = mapPhotos.filter { selection.contains($0.id) }
            if !fromMap.isEmpty { return fromMap }
            let fromUngeo = ungeotaggedMapPhotos.filter { selection.contains($0.id) }
            if !fromUngeo.isEmpty { return fromUngeo }
        }
        let fromGrid = photos.filter { selection.contains($0.id) }
        if !fromGrid.isEmpty { return fromGrid }
        let fromMap = mapPhotos.filter { selection.contains($0.id) }
        if !fromMap.isEmpty { return fromMap }
        return ungeotaggedMapPhotos.filter { selection.contains($0.id) }
    }

    var singleSelectedPhoto: Photo? {
        guard selection.count == 1, let id = selection.first else { return nil }
        if source == .places {
            if let mapHit = mapPhotos.first(where: { $0.id == id }) { return mapHit }
            if let ungeoHit = ungeotaggedMapPhotos.first(where: { $0.id == id }) { return ungeoHit }
        }
        return photos.first(where: { $0.id == id })
            ?? mapPhotos.first(where: { $0.id == id })
            ?? ungeotaggedMapPhotos.first(where: { $0.id == id })
            ?? duplicateGroups.lazy.flatMap(\.photos).first(where: { $0.id == id })
            ?? lightboxPhotoContext?.first(where: { $0.id == id })
            ?? visionQueue.items.first(where: { $0.id == id })?.photo
    }

    var lightboxPhotos: [Photo] {
        if let context = lightboxPhotoContext, !context.isEmpty {
            return context
        }
        if source == .places, !mapPhotos.isEmpty {
            return mapPhotos
        }
        return photos
    }

    func savedSmartView(for id: UUID) -> SavedSmartView? {
        savedSmartViews.first { $0.id == id }
    }

    var activeSavedSmartView: SavedSmartView? {
        guard case let .customSmart(id) = source else { return nil }
        return savedSmartView(for: id)
    }

    func effectiveFilter(for activeSource: PhotoSource, base: PhotoFilter) -> PhotoFilter {
        switch activeSource {
        case let .smart(smartView):
            return smartView.applying(to: base)
        case let .customSmart(id):
            if let saved = savedSmartView(for: id) {
                return saved.applying(to: base)
            }
            return base
        default:
            return base
        }
    }

    func title(for photoSource: PhotoSource) -> String {
        switch photoSource {
        case let .album(id):
            return albums.first(where: { $0.id == id })?.title ?? "Album"
        case let .customSmart(id):
            return savedSmartView(for: id)?.name ?? "Smart View"
        default:
            return photoSource.title
        }
    }

    var albumForCurrentSource: Album? {
        guard case let .album(id) = source else { return nil }
        return albums.first { $0.id == id }
    }

    var sourceTitle: String {
        title(for: source)
    }

    /// The Flickr method the current view would call if hitting the network directly.
    var currentMethod: PhotoFilter.Method { source.method }

    /// Filters this view cannot honor. Empty once the local SQLite index is populated!
    var ignoredFilters: [String] {
        isLocalIndexReady ? [] : filter.unsupported(by: currentMethod)
    }

    /// True only when falling back to partial Flickr pages that can't be sorted server-side.
    var sortIsClientSide: Bool {
        !isLocalIndexReady && !filter.sortIsServerSide(for: currentMethod)
    }

    func webURL(for photo: Photo) -> URL? {
        photo.webURL(fallbackOwner: token?.userID)
    }

    // MARK: - Messaging

    func report(_ message: String, kind: Banner.Kind = .info) {
        banner = Banner(kind: kind, message: message)
    }

    func report(_ error: Error) {
        if error is CancellationError { return }
        if case let FlickrError.api(code, _) = error, code == 98 {
            banner = Banner(
                kind: .failure,
                message: "Your Flickr session has expired or been revoked. Reconnect your account in Settings."
            )
            return
        }
        banner = Banner(kind: .failure, message: error.localizedDescription)
    }

    /// Wraps a unit of work with a status message and uniform error reporting.
    func run(_ label: String, _ work: @escaping () async throws -> Void) async {
        busyMessage = label
        defer {
            busyMessage = nil
            progress = nil
        }
        do {
            try await work()
        } catch {
            report(error)
        }
    }

    // MARK: - Credentials

    /// Reads the keychain off the main thread.
    func loadCredentials() async {
        let loaded = await Task.detached(priority: .userInitiated) {
            CredentialStore.load()
        }.value

        stored = loaded
        app = loaded.app
        token = loaded.token
        permission = loaded.permission
        anthropicKey = loaded.anthropicKey
        geminiKey = loaded.geminiKey
        googleOAuthClientID = loaded.googleOAuthClientID
        googleOAuthClientSecret = loaded.googleOAuthClientSecret
        googleOAuthToken = loaded.googleOAuthToken
        isLoadingCredentials = false
    }

    private func persist() throws {
        stored.apiKey = app.key
        stored.apiSecret = app.secret
        stored.anthropicKey = anthropicKey
        stored.geminiKey = geminiKey
        stored.googleOAuthClientID = googleOAuthClientID
        stored.googleOAuthClientSecret = googleOAuthClientSecret
        stored.googleOAuthToken = googleOAuthToken
        if let token {
            stored.adopt(token: token, permission: permission)
        } else {
            stored.clearToken()
        }
        try CredentialStore.save(stored)
    }

    func adoptGoogleOAuthToken(_ token: GoogleOAuthToken) {
        googleOAuthToken = token
        do {
            try persist()
            let label = token.email.isEmpty ? "Google Cloud OAuth" : token.email
            report("Connected Google Gemini as \(label).", kind: .success)
        } catch {
            report(error)
        }
    }

    func signOutGoogle() {
        googleOAuthToken = nil
        do {
            try persist()
            report("Signed out of Google OAuth.")
        } catch {
            report(error)
        }
    }

    func saveCredentials() {
        do {
            try persist()
            report("Saved.", kind: .success)
        } catch {
            report(error)
        }
    }

    func signOut() {
        photoLoadTask?.cancel()
        exifLoadTask?.cancel()
        searchDebounceTask?.cancel()
        syncTask?.cancel()
        geocodeTask?.cancel()
        singlePlaceTask?.cancel()
        duplicateScanTask?.cancel()
        visionQueue.clearAll()
        lightboxPhotoID = nil
        lightboxPhotoContext = nil
        token = nil
        permission = .read
        photos = []
        mapPhotos = []
        ungeotaggedMapPhotos = []
        placeCounts = []
        duplicateGroups = []
        dismissedDuplicateGroupIDs = []
        duplicateAlbumMemberships = [:]
        isScanningDuplicates = false
        duplicateScanLabel = nil
        duplicateScanProgress = nil
        selectedPhotoPlace = nil
        isGeocodingPlaces = false
        geocodeStatusLabel = nil
        geocodeProgress = nil
        albums = []
        selection = []
        availableTags = []
        tagCounts = []
        dismissedTagVariantGroupIDs = []
        exifEntries = []
        selectedPhotoAlbums = []
        visionResults = [:]
        photoLoadError = nil
        indexStats = IndexStats()
        syncStatusLabel = nil
        syncFraction = nil

        Task { try? await libraryIndex.clear() }
        do {
            try persist()
            report("Signed out of Flickr.")
        } catch {
            report(error)
        }
    }

    func adopt(token: FlickrAccessToken, permission: FlickrPermission) {
        self.token = token
        self.permission = permission
        do {
            try persist()
            report("Connected as \(token.username.isEmpty ? token.userID : token.username).", kind: .success)
        } catch {
            report(error)
        }
    }

    // MARK: - Boot & Local Index Sync

    /// Cold-start entry point: renders immediately from SQLite if indexed, then syncs in the background.
    func refreshAll() async {
        guard client != nil else { return }

        if let stats = try? await libraryIndex.stats(),
           stats.isPopulated,
           stats.userID == token?.userID {
            indexStats = stats
            await hydrateFromLocalIndex()
            // Kick off a quiet incremental sync in the background.
            startIndexSync(forceFull: false)
        } else {
            // No local index yet — run full sync, painting page 1 as soon as it arrives!
            startIndexSync(forceFull: true)
        }
    }

    private func hydrateFromLocalIndex() async {
        if let cachedAlbums = try? await libraryIndex.loadAlbums() {
            albums = cachedAlbums
        }
        if let counts = try? await libraryIndex.tagCounts() {
            tagCounts = counts
            availableTags = counts.map(\.tag)
        }
        if let savedVision = try? await libraryIndex.loadVisionResults() {
            visionResults = savedVision
        }
        if let places = try? await libraryIndex.placeCounts() {
            placeCounts = places
        }
        await loadPhotos(reset: true)
    }

    func startIndexSync(forceFull: Bool = false) {
        guard let client else { return }
        syncTask?.cancel()
        isSyncingIndex = true
        syncStatusLabel = forceFull ? "Indexing library…" : "Checking for updates…"
        syncFraction = nil

        syncTask = Task {
            defer {
                isSyncingIndex = false
                syncStatusLabel = nil
                syncFraction = nil
            }
            do {
                let stats = try await LibrarySyncer.sync(
                    client: client,
                    index: libraryIndex,
                    exifCache: exifCache,
                    forceFull: forceFull
                ) {
                    // First page of 500 photos just landed — render immediately!
                    let updatedStats = try? await self.libraryIndex.stats()
                    let loadedAlbums = try? await self.libraryIndex.loadAlbums()
                    await MainActor.run {
                        if let updatedStats { self.indexStats = updatedStats }
                        if let loadedAlbums { self.albums = loadedAlbums }
                        self.schedulePhotoLoad(reset: true)
                    }
                } onProgress: { progress in
                    Task { @MainActor in
                        self.syncStatusLabel = progress.label
                        self.syncFraction = progress.fraction
                    }
                }

                guard !Task.isCancelled else { return }
                indexStats = stats
                await hydrateFromLocalIndex()
                if forceFull {
                    report("Indexed \(stats.photoCount.formatted()) photos and \(stats.albumCount) albums.", kind: .success)
                }
            } catch is CancellationError {
                return
            } catch {
                report(error)
                // If full sync failed before indexing anything, fall back to live Flickr loading.
                if !isLocalIndexReady {
                    async let photosTask: Void = loadPhotos(reset: true)
                    async let albumsTask: Void = loadAlbums()
                    async let tagsTask: Void = loadTags()
                    _ = await (photosTask, albumsTask, tagsTask)
                }
            }
        }
    }

    func rebuildIndex() {
        Task {
            try? await libraryIndex.clear()
            indexStats = IndexStats()
            startIndexSync(forceFull: true)
        }
    }

    func refreshIndexStats() async {
        if let stats = try? await libraryIndex.stats() {
            indexStats = stats
        }
    }

    // MARK: - Loading & Instant Search

    func loadAlbums() async {
        guard let client else { return }
        do {
            let fetched = try await client.albums()
            albums = fetched
            try? await libraryIndex.replaceAlbums(fetched)
        } catch {
            report(error)
        }
    }

    func select(source newSource: PhotoSource) {
        if !newSource.isWorkspace {
            lastLibrarySource = newSource
        }
        source = newSource
        if !newSource.isWorkspace {
            selection = []
            schedulePhotoLoad(reset: true)
        }
    }

    /// Queries every photo in `targetSource` (with optional structured query token like
    /// `is:untagged`, `is:no-description`, or `-is:analyzed`) directly from SQLite — no chunk cap.
    func photosInScope(_ targetSource: PhotoSource, extraToken: String? = nil) async -> [Photo] {
        let querySource = targetSource.isWorkspace ? lastLibrarySource : targetSource
        if isLocalIndexReady {
            var q = effectiveFilter(for: querySource, base: PhotoFilter())
            if let extraToken, !extraToken.isEmpty {
                q.text = q.text.isEmpty ? extraToken : "\(extraToken) \(q.text)"
            }
            if let result = try? await libraryIndex.search(
                scope: querySource.indexScope,
                filter: q,
                limit: 100_000,
                offset: 0
            ) {
                return result.photos
            }
        }
        if let extraToken {
            switch extraToken {
            case "is:untagged": return photos.filter { $0.tags.isEmpty }
            case "is:no-description": return photos.filter { $0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            case "-is:analyzed": return photos.filter { visionResults[$0.id]?.analysis == nil }
            default: break
            }
        }
        return photos
    }

    func applyPhotoUpdateFromQueue(_ updated: Photo) {
        if let idx = photos.firstIndex(where: { $0.id == updated.id }) {
            photos[idx] = updated
        }
        if let idx = mapPhotos.firstIndex(where: { $0.id == updated.id }) {
            mapPhotos[idx] = updated
        }
        if var ctx = lightboxPhotoContext, let idx = ctx.firstIndex(where: { $0.id == updated.id }) {
            ctx[idx] = updated
            lightboxPhotoContext = ctx
        }
        Task { try? await libraryIndex.upsertPhotos([updated]) }
    }

    func refreshLocalTagCountsPublic() async {
        await refreshLocalTagCounts()
    }

    func enqueueSelectionInAIQueue(autoStart: Bool = false) {
        let targets = selectedPhotos
        if !targets.isEmpty {
            visionQueue.enqueue(targets, existingResults: visionResults)
            if autoStart {
                visionQueue.start(using: self)
            }
        }
        source = .aiQueue
    }

    /// Fetches newly uploaded Flickr photos by ID, indexes them into SQLite, enqueues them
    /// in the AI Vision queue, and optionally enables auto-apply for tags and descriptions.
    func enqueueUploadedPhotosInAIQueue(
        photoIDs: [String],
        autoTagAndDescribe: Bool,
        autoStart: Bool
    ) async {
        guard let client, !photoIDs.isEmpty else { return }

        let fetched = await runConcurrent(photoIDs, maxConcurrent: 3) { id -> Photo? in
            try? await client.photo(for: id)
        } onResult: { _, _, _ in }
        .compactMap { $0 }

        guard !fetched.isEmpty else {
            report("Uploads succeeded, but Flickr hasn't indexed them for AI analysis yet.", kind: .info)
            return
        }

        try? await libraryIndex.upsertPhotos(fetched)
        await refreshIndexStats()

        if autoTagAndDescribe && canWrite {
            visionQueue.autoApply.mergeTags = true
            visionQueue.autoApply.fillEmptyDescription = true
        }
        visionQueue.enqueue(fetched, existingResults: visionResults)
        source = .aiQueue
        if autoStart && canRunVision {
            visionQueue.start(using: self)
        }
    }

    // MARK: - Places Map Workspace

    func loadGeotaggedPhotos(filter mapFilter: PhotoFilter = PhotoFilter()) async {
        isLoadingMapPhotos = true
        defer { isLoadingMapPhotos = false }

        if isLocalIndexReady {
            if let results = try? await libraryIndex.geotaggedPhotos(filter: mapFilter) {
                mapPhotos = results
                if let places = try? await libraryIndex.placeCounts() {
                    placeCounts = places
                }
                return
            }
        }
        mapPhotos = photos.filter(\.hasLocation)
    }

    func loadUngeotaggedPhotos(query: String = "") async {
        if isLocalIndexReady {
            var f = PhotoFilter()
            f.text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if let results = try? await libraryIndex.ungeotaggedPhotos(filter: f, limit: 400) {
                ungeotaggedMapPhotos = results
                return
            }
        }
        ungeotaggedMapPhotos = photos.filter { !$0.hasLocation }
    }

    func refreshPlaceCounts() async {
        if let places = try? await libraryIndex.placeCounts() {
            placeCounts = places
        }
    }

    /// Resolves and caches the human-readable place name (city/country) for a single selected photo.
    func loadPlaceInfo(for photo: Photo) async {
        singlePlaceTask?.cancel()
        guard let lat = photo.latitude, let lon = photo.longitude else {
            selectedPhotoPlace = nil
            return
        }

        if let cached = try? await libraryIndex.placeInfo(for: photo.id), !cached.isEmpty {
            selectedPhotoPlace = cached
            await placeGeocoder.seedCache(latitude: lat, longitude: lon, info: cached)
            return
        }

        selectedPhotoPlace = nil
        let photoID = photo.id
        singlePlaceTask = Task {
            if let info = await placeGeocoder.reverseGeocode(latitude: lat, longitude: lon) {
                guard !Task.isCancelled else { return }
                try? await libraryIndex.updatePlaces([photoID: info])
                if singleSelectedPhoto?.id == photoID {
                    selectedPhotoPlace = info
                }
                await refreshPlaceCounts()
                await refreshIndexStats()
            }
        }
    }

    /// Background batch reverse-geocoder that deduplicates geotagged photos by ~1 km cells
    /// and writes city/region/country into SQLite so `place:`, `city:`, and `country:` searches work.
    func startReverseGeocodingPlaces() {
        guard !isGeocodingPlaces, isLocalIndexReady else { return }
        geocodeTask?.cancel()
        isGeocodingPlaces = true
        geocodeStatusLabel = "Scanning geotagged photos…"
        geocodeProgress = 0

        geocodeTask = Task {
            defer {
                isGeocodingPlaces = false
                geocodeStatusLabel = nil
                geocodeProgress = nil
                geocodeTask = nil
            }

            guard let pending = try? await libraryIndex.photosNeedingReverseGeocode(limit: 10_000),
                  !pending.isEmpty else {
                report("All geotagged photos already have place names.", kind: .success)
                await refreshPlaceCounts()
                return
            }

            // Group photos into ~1 km cells so 500 photos from 10 cities take only 10 lookups.
            var cells: [String: (lat: Double, lon: Double, photoIDs: [String])] = [:]
            for photo in pending {
                guard let lat = photo.latitude, let lon = photo.longitude else { continue }
                let key = PlaceGeocoder.cellKey(latitude: lat, longitude: lon)
                if var existing = cells[key] {
                    existing.photoIDs.append(photo.id)
                    cells[key] = existing
                } else {
                    cells[key] = (lat, lon, [photo.id])
                }
            }

            let orderedCells = cells.values.sorted { $0.photoIDs.count > $1.photoIDs.count }
            let totalCells = orderedCells.count
            var resolvedPhotos = 0

            for (index, cell) in orderedCells.enumerated() {
                if Task.isCancelled { break }
                geocodeProgress = Double(index) / Double(max(1, totalCells))
                geocodeStatusLabel = "Resolving area \(index + 1) of \(totalCells)…"

                if let info = await placeGeocoder.reverseGeocode(latitude: cell.lat, longitude: cell.lon) {
                    var updates: [String: PlaceInfo] = [:]
                    for id in cell.photoIDs { updates[id] = info }
                    try? await libraryIndex.updatePlaces(updates)
                    resolvedPhotos += cell.photoIDs.count
                    await refreshPlaceCounts()
                    await refreshIndexStats()
                }
            }

            if !Task.isCancelled {
                await refreshPlaceCounts()
                await refreshIndexStats()
                if resolvedPhotos > 0 {
                    report("Resolved place names for \(resolvedPhotos.formatted()) photo\(resolvedPhotos == 1 ? "" : "s").", kind: .success)
                } else {
                    report("Couldn't resolve place names right now (check network or try again shortly).", kind: .info)
                }
            }
        }
    }

    func stopReverseGeocodingPlaces() {
        geocodeTask?.cancel()
    }

    /// Jumps to the Places workspace centered and selected on `photo`.
    func focusOnMap(photo: Photo) {
        guard photo.hasLocation else { return }
        if !mapPhotos.contains(where: { $0.id == photo.id }) {
            mapPhotos.append(photo)
        }
        selection = [photo.id]
        mapFocusPhotoID = photo.id
        mapFocusRequestID = UUID()
        source = .places
    }

    // MARK: - Duplicate & Burst Finder

    /// Runs an instant metadata + cached-embedding duplicate/burst scan, and optionally extracts
    /// missing Apple Vision `VNFeaturePrintObservation` embeddings on-device with live progress.
    func startDuplicateScan(
        in targetPhotos: [Photo],
        runVisualExtraction: Bool,
        options: DuplicateFinder.Options
    ) {
        duplicateScanTask?.cancel()
        isScanningDuplicates = true
        duplicateScanProgress = nil
        duplicateScanLabel = runVisualExtraction
            ? "Preparing visual similarity scan…"
            : "Scanning \(targetPhotos.count.formatted()) photos…"

        duplicateScanTask = Task {
            defer {
                isScanningDuplicates = false
                duplicateScanLabel = nil
                duplicateScanProgress = nil
                duplicateScanTask = nil
            }

            let targetIDs = Set(targetPhotos.map(\.id))
            let albumCounts = (try? await libraryIndex.photoAlbumCounts()) ?? [:]
            var embeddings = (try? await libraryIndex.loadEmbeddings(for: targetIDs)) ?? [:]

            // Phase 1: Instant clustering with metadata + already-cached embeddings
            let initialEmbeddings = embeddings
            let initialGroups = await Task.detached(priority: .userInitiated) {
                DuplicateFinder.findGroups(
                    photos: targetPhotos,
                    embeddings: initialEmbeddings,
                    albumCounts: albumCounts,
                    options: options
                )
            }.value
            guard !Task.isCancelled else { return }
            await adoptDuplicateGroups(initialGroups)

            // Phase 2: Optional on-device Apple Vision feature-print extraction for missing photos
            if runVisualExtraction {
                let missing = targetPhotos.filter { embeddings[$0.id] == nil }
                if !missing.isEmpty {
                    var pendingSave: [String: VisualFeatureExtractor.Embedding] = [:]
                    let total = missing.count
                    duplicateScanProgress = 0
                    duplicateScanLabel = "Analyzing visual fingerprints (0/\(total.formatted()))…"

                    _ = await runConcurrent(missing, maxConcurrent: 4) { photo -> (String, VisualFeatureExtractor.Embedding?) in
                        guard let url = photo.url(size: .small) ?? photo.url(size: .thumbnail) else {
                            return (photo.id, nil)
                        }
                        do {
                            let data = try await ImageStore.shared.data(for: url)
                            let emb = try VisualFeatureExtractor.extract(from: data)
                            return (photo.id, emb)
                        } catch {
                            return (photo.id, nil)
                        }
                    } onResult: { outcome, done, totalCount in
                        self.duplicateScanProgress = Double(done) / Double(max(1, totalCount))
                        self.duplicateScanLabel = "Analyzing visual fingerprints (\(done.formatted())/\(totalCount.formatted()))…"
                        if let emb = outcome.1 {
                            embeddings[outcome.0] = emb.vector
                            pendingSave[outcome.0] = emb
                        }
                        if pendingSave.count >= 25 {
                            let batch = pendingSave
                            pendingSave.removeAll(keepingCapacity: true)
                            try? await self.libraryIndex.saveEmbeddings(batch)
                        }
                    }

                    if !pendingSave.isEmpty {
                        try? await libraryIndex.saveEmbeddings(pendingSave)
                    }
                    await refreshIndexStats()

                    // Re-cluster using all extracted embeddings (even if stopped early)
                    duplicateScanLabel = "Clustering visual matches…"
                    let finalEmbeddings = embeddings
                    let finalGroups = await Task.detached(priority: .userInitiated) {
                        DuplicateFinder.findGroups(
                            photos: targetPhotos,
                            embeddings: finalEmbeddings,
                            albumCounts: albumCounts,
                            options: options
                        )
                    }.value
                    await adoptDuplicateGroups(finalGroups)
                }
            }
        }
    }

    func stopDuplicateScan() {
        duplicateScanTask?.cancel()
    }

    func dismissDuplicateGroup(_ group: DuplicateGroup) {
        dismissedDuplicateGroupIDs.insert(group.id)
        duplicateGroups.removeAll { $0.id == group.id }
    }

    private func adoptDuplicateGroups(_ raw: [DuplicateGroup]) async {
        let filtered = raw.filter { !dismissedDuplicateGroupIDs.contains($0.id) }
        duplicateGroups = filtered

        // Hydrate album memberships for every photo in the detected groups for side-by-side comparison.
        var memberships: [String: [Album]] = [:]
        let allIDs = Set(filtered.flatMap { $0.photos.map(\.id) })
        for id in allIDs {
            if let list = try? await libraryIndex.albumsContaining(photoID: id) {
                memberships[id] = list
            }
        }
        duplicateAlbumMemberships = memberships
    }

    /// Resolves a duplicate group by optionally consolidating tags & album memberships onto
    /// `keeper`, then either permanently deleting `others` or tagging them with `flagTag`.
    func resolveDuplicateGroup(
        _ group: DuplicateGroup,
        keeper: Photo,
        others: [Photo],
        mergeTags: Bool,
        mergeAlbums: Bool,
        deleteOthers: Bool,
        flagTag: String? = nil
    ) async {
        guard let client, !others.isEmpty else { return }
        if deleteOthers && !canDelete { return }
        if !deleteOthers && !canWrite { return }

        let actionLabel = deleteOthers
            ? "Keeping best & deleting \(others.count) duplicate\(others.count == 1 ? "" : "s")…"
            : "Consolidating & flagging \(others.count) duplicate\(others.count == 1 ? "" : "s")…"

        await run(actionLabel) {
            var currentKeeper = self.photos.first(where: { $0.id == keeper.id }) ?? keeper

            // 1. Merge tags from removed copies into the keeper
            if mergeTags && self.canWrite {
                let extraTags = others.flatMap(\.tags)
                if let merged = BulkMetadata.updatedTags(
                    existing: currentKeeper.tags,
                    adding: extraTags,
                    removing: []
                ) {
                    try await client.setTags(photoID: currentKeeper.id, tags: merged)
                    currentKeeper.tags = merged
                    self.updateLocalPhoto(currentKeeper.id) { $0.tags = merged }
                }
            }

            // 2. Copy album memberships from removed copies onto the keeper
            if mergeAlbums && self.canWrite {
                let keeperAlbumIDs = Set(((try? await self.libraryIndex.albumsContaining(photoID: currentKeeper.id)) ?? []).map(\.id))
                var albumsToJoin: [Album] = []
                var seenAlbumIDs = keeperAlbumIDs
                for other in others {
                    let otherAlbums = (try? await self.libraryIndex.albumsContaining(photoID: other.id))
                        ?? self.duplicateAlbumMemberships[other.id]
                        ?? []
                    for album in otherAlbums where seenAlbumIDs.insert(album.id).inserted {
                        albumsToJoin.append(album)
                    }
                }
                for album in albumsToJoin {
                    do {
                        try await client.addPhoto(currentKeeper.id, toAlbum: album.id)
                        try? await self.libraryIndex.addPhoto(currentKeeper.id, toAlbum: album.id)
                    } catch let FlickrError.api(code, _) where code == 3 {
                        try? await self.libraryIndex.addPhoto(currentKeeper.id, toAlbum: album.id)
                    }
                }
                if !albumsToJoin.isEmpty {
                    await self.loadAlbums()
                }
            }

            // 3. Delete or flag the non-keeper duplicates
            if deleteOthers {
                var deletedIDs: [String] = []
                var failed = 0
                for (index, photo) in others.enumerated() {
                    self.progress = Double(index) / Double(others.count)
                    do {
                        try await client.delete(photoID: photo.id)
                        self.photos.removeAll { $0.id == photo.id }
                        self.mapPhotos.removeAll { $0.id == photo.id }
                        self.ungeotaggedMapPhotos.removeAll { $0.id == photo.id }
                        self.selection.remove(photo.id)
                        deletedIDs.append(photo.id)
                    } catch {
                        failed += 1
                    }
                }
                if !deletedIDs.isEmpty {
                    try? await self.libraryIndex.deletePhotos(deletedIDs)
                    self.totalPhotos = max(0, self.totalPhotos - deletedIDs.count)
                    await self.refreshIndexStats()
                    await self.refreshLocalTagCounts()
                }
                let deletedSet = Set(deletedIDs)
                self.duplicateGroups.removeAll { $0.id == group.id }
                self.duplicateGroups = self.duplicateGroups.compactMap { remaining in
                    var updated = remaining
                    updated.photos.removeAll { deletedSet.contains($0.id) }
                    return updated.photos.count >= 2 ? updated : nil
                }
                if failed == 0 {
                    self.report("Kept \u{201C}\(currentKeeper.title.isEmpty ? "Untitled" : currentKeeper.title)\u{201D} and deleted \(deletedIDs.count) duplicate\(deletedIDs.count == 1 ? "" : "s").", kind: .success)
                } else {
                    self.report("Deleted \(deletedIDs.count); \(failed) failed.", kind: .failure)
                }
            } else if let flagTag, !flagTag.isEmpty {
                var flagged = 0
                var failed = 0
                for (index, photo) in others.enumerated() {
                    self.progress = Double(index) / Double(others.count)
                    guard let nextTags = BulkMetadata.updatedTags(
                        existing: photo.tags,
                        adding: [flagTag],
                        removing: []
                    ) else {
                        flagged += 1
                        continue
                    }
                    do {
                        try await client.setTags(photoID: photo.id, tags: nextTags)
                        self.updateLocalPhoto(photo.id) { $0.tags = nextTags }
                        flagged += 1
                    } catch {
                        failed += 1
                    }
                }
                await self.refreshLocalTagCounts()
                self.duplicateGroups.removeAll { $0.id == group.id }
                if failed == 0 {
                    self.report("Flagged \(flagged) photo\(flagged == 1 ? "" : "s") with tag \u{201C}\(flagTag)\u{201D}.", kind: .success)
                } else {
                    self.report("Flagged \(flagged); \(failed) failed.", kind: .failure)
                }
            }
        }
    }

    /// Pre-upload duplicate check: reads local EXIF capture timestamps & pixel dimensions and
    /// checks SQLite for already-uploaded matches.
    func checkUploadDuplicates(for urls: [URL]) async -> [URL: [UploadDuplicateMatch]] {
        guard isLocalIndexReady, !urls.isEmpty else { return [:] }
        let fingerprints = await Task.detached(priority: .utility) {
            urls.map { UploadDuplicateChecker.fingerprint(for: $0) }
        }.value
        return (try? await libraryIndex.findPotentialUploadDuplicates(for: fingerprints)) ?? [:]
    }

    // MARK: - Saved Smart Views

    @discardableResult
    func saveSmartView(name: String, icon: String, filter viewFilter: PhotoFilter, switchToIt: Bool = true) -> SavedSmartView {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? SavedSmartView.suggestedName(for: viewFilter) : trimmed
        let view = SavedSmartView(name: finalName, icon: icon, filter: viewFilter)
        savedSmartViews.append(view)
        if switchToIt {
            searchDebounceTask?.cancel()
            filter.reset()
            searchText = ""
            select(source: .customSmart(view.id))
        }
        report("Saved Smart View \u{201C}\(finalName)\u{201D}.", kind: .success)
        return view
    }

    func updateSavedSmartView(_ updated: SavedSmartView) {
        guard let idx = savedSmartViews.firstIndex(where: { $0.id == updated.id }) else { return }
        savedSmartViews[idx] = updated
        if case let .customSmart(id) = source, id == updated.id {
            schedulePhotoLoad(reset: true)
        }
        report("Updated Smart View \u{201C}\(updated.name)\u{201D}.", kind: .success)
    }

    func deleteSavedSmartView(id: UUID) {
        guard let idx = savedSmartViews.firstIndex(where: { $0.id == id }) else { return }
        let removed = savedSmartViews.remove(at: idx)
        if case let .customSmart(activeID) = source, activeID == id {
            select(source: .photostream)
        }
        report("Deleted Smart View \u{201C}\(removed.name)\u{201D}.")
    }

    func duplicateSavedSmartView(_ view: SavedSmartView) {
        let copy = SavedSmartView(
            name: "\(view.name) Copy",
            icon: view.icon,
            filter: view.filter
        )
        savedSmartViews.append(copy)
        report("Duplicated Smart View \u{201C}\(view.name)\u{201D}.", kind: .success)
    }

    func schedulePhotoLoad(reset: Bool) {
        if reset {
            photoLoadTask?.cancel()
        }
        photoLoadTask = Task {
            await loadPhotos(reset: reset)
        }
    }

    /// Live debounced search as the user types in the toolbar search box.
    func searchTextChanged() {
        guard isLocalIndexReady else { return }
        searchDebounceTask?.cancel()
        searchDebounceTask = Task {
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled else { return }
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if filter.text != trimmed {
                filter.text = trimmed
                selection = []
                await loadPhotos(reset: true)
            }
        }
    }

    func loadPhotos(reset: Bool) async {
        guard !source.isWorkspace else { return }
        if isLocalIndexReady {
            await loadPhotosLocally(reset: reset)
            return
        }
        await loadPhotosFromFlickr(reset: reset)
    }

    private func loadPhotosLocally(reset: Bool) async {
        if reset {
            photoLoadGeneration += 1
            page = 1
            photoLoadError = nil
        } else {
            guard photos.count < totalPhotos, !isLoadingMore else { return }
            isLoadingMore = true
        }

        let generation = photoLoadGeneration
        let activeSource = source
        let effectiveFilter = effectiveFilter(for: activeSource, base: filter)
        let offset = reset ? 0 : photos.count

        defer {
            if generation == photoLoadGeneration {
                isLoadingPhotos = false
                isLoadingMore = false
            }
        }

        do {
            let result = try await libraryIndex.search(
                scope: activeSource.indexScope,
                filter: effectiveFilter,
                limit: Self.localPageSize,
                offset: offset
            )
            guard !Task.isCancelled, generation == photoLoadGeneration else { return }

            if reset {
                photos = result.photos
            } else {
                let known = Set(photos.map(\.id))
                photos.append(contentsOf: result.photos.filter { !known.contains($0.id) })
            }
            totalPhotos = result.total
            page = max(1, (photos.count + Self.localPageSize - 1) / Self.localPageSize)
            totalPages = max(1, (result.total + Self.localPageSize - 1) / Self.localPageSize)
            lastSearchDurationMs = result.durationMs
            photoLoadError = nil

            let prefetchURLs = result.photos.prefix(48).compactMap { $0.url(size: .thumbnail) }
            ImageStore.shared.prefetch(urls: prefetchURLs, maxPixelSize: 320)
        } catch is CancellationError {
            return
        } catch {
            guard generation == photoLoadGeneration else { return }
            photoLoadError = error.localizedDescription
            report(error)
        }
    }

    private func loadPhotosFromFlickr(reset: Bool) async {
        guard let client else { return }

        if reset {
            photoLoadGeneration += 1
            page = 1
            photoLoadError = nil
            isLoadingPhotos = true
            isLoadingMore = false
        } else {
            guard page < totalPages, !isLoadingMore, !isLoadingPhotos else { return }
            isLoadingMore = true
        }

        let generation = photoLoadGeneration
        let activeSource = source
        let activeFilter = filter
        let requested = reset ? 1 : page + 1

        defer {
            if generation == photoLoadGeneration {
                isLoadingPhotos = false
                isLoadingMore = false
            }
        }

        do {
            let result: PhotoPage
            switch activeSource {
            case .photostream, .smart, .customSmart, .places, .duplicates, .tags, .aiQueue, .analytics:
                let queryFilter = effectiveFilter(for: activeSource, base: activeFilter)
                result = queryFilter.isActive
                    ? try await client.searchMyPhotos(filter: queryFilter, page: requested)
                    : try await client.myPhotos(page: requested)
            case .notInAlbum:
                result = try await client.photosNotInAnySet(filter: activeFilter, page: requested)
            case let .album(id):
                result = try await client.photos(inAlbum: id, filter: activeFilter, page: requested)
            }

            guard !Task.isCancelled, generation == photoLoadGeneration else { return }

            let newlyAdded: [Photo]
            if reset {
                photos = result.photos
                newlyAdded = result.photos
            } else {
                let known = Set(photos.map(\.id))
                let fresh = result.photos.filter { !known.contains($0.id) }
                photos.append(contentsOf: fresh)
                newlyAdded = fresh
            }
            if sortIsClientSide {
                photos = photos.sorted(by: activeFilter.sort)
            }
            page = result.page
            totalPages = result.pages
            totalPhotos = result.total
            lastSearchDurationMs = nil
            photoLoadError = nil

            let prefetchURLs = newlyAdded.prefix(48).compactMap { $0.url(size: .thumbnail) }
            ImageStore.shared.prefetch(urls: prefetchURLs, maxPixelSize: 320)
        } catch is CancellationError {
            return
        } catch {
            guard generation == photoLoadGeneration else { return }
            if reset {
                photoLoadError = error.localizedDescription
            }
            report(error)
        }
    }

    func prefetchAdjacentPreviews(around photoID: String) {
        guard let index = photos.firstIndex(where: { $0.id == photoID }) else { return }
        let neighbors = [index - 1, index + 1, index + 2]
            .filter { photos.indices.contains($0) }
            .compactMap { photos[$0].url(size: .medium) }
        ImageStore.shared.prefetch(urls: neighbors, maxPixelSize: 1280)
    }

    func openLightbox(for photoID: String? = nil, in contextPhotos: [Photo]? = nil) {
        lightboxPhotoContext = contextPhotos
        lightboxComparePhotoID = nil
        let pool = contextPhotos ?? (source == .places ? mapPhotos : photos)
        if let photoID {
            selection = [photoID]
            lightboxPhotoID = photoID
        } else if let target = singleSelectedPhoto ?? selectedPhotos.first ?? pool.first {
            selection = [target.id]
            lightboxPhotoID = target.id
        }
    }

    /// Opens the Lightbox directly in 2-up Side-by-Side Compare mode with `primaryID` on the left
    /// and `secondaryID` on the right.
    func openLightboxCompare(primaryID: String, secondaryID: String, in contextPhotos: [Photo]? = nil) {
        lightboxPhotoContext = contextPhotos
        selection = [primaryID]
        lightboxPhotoID = primaryID
        lightboxComparePhotoID = secondaryID
    }

    func closeLightbox() {
        lightboxPhotoID = nil
        lightboxPhotoContext = nil
        lightboxComparePhotoID = nil
    }

    /// Preloads full-size (`.large`) neighbors while browsing inside the Lightbox so
    /// stepping left/right feels instantaneous.
    func prefetchLightboxNeighbors(around photoID: String) {
        let pool = lightboxPhotos
        guard let index = pool.firstIndex(where: { $0.id == photoID }) else { return }
        let neighbors = [index - 1, index + 1, index + 2]
            .filter { pool.indices.contains($0) }
            .compactMap { pool[$0].url(size: .large) ?? pool[$0].url(size: .medium) }
        ImageStore.shared.prefetch(urls: neighbors, maxPixelSize: 2048)
    }

    /// Any filter change reloads from page one — instantaneous when backed by SQLite.
    /// Loads every photo in the current view from the local SQLite index (up to 100k)
    /// so Analytics covers the entire view without requiring manual scrolling.
    func allPhotosInCurrentView() async -> [Photo] {
        guard isLocalIndexReady else { return photos }
        let effectiveFilter = effectiveFilter(for: source, base: filter)
        if let result = try? await libraryIndex.search(
            scope: source.indexScope,
            filter: effectiveFilter,
            limit: 100_000,
            offset: 0
        ) {
            return result.photos
        }
        return photos
    }

    /// Finds untagged photos in the current view for one-click AI Vision batching.
    func untaggedPhotosInCurrentView(limit: Int = 25) async -> [Photo] {
        if isLocalIndexReady {
            var untaggedFilter = effectiveFilter(for: source, base: filter)
            untaggedFilter.text = untaggedFilter.text.isEmpty
                ? "is:untagged"
                : "is:untagged \(untaggedFilter.text)"
            if let result = try? await libraryIndex.search(
                scope: source.indexScope,
                filter: untaggedFilter,
                limit: limit,
                offset: 0
            ) {
                return result.photos
            }
        }
        return Array(photos.filter { $0.tags.isEmpty }.prefix(limit))
    }

    /// Replaces any active search with a clean single-token filter (used when clicking charts/tiles in Analyze).
    func focusSearchToken(_ token: String) {
        if source.isWorkspace {
            source = lastLibrarySource
        }
        searchDebounceTask?.cancel()
        searchText = token
        filter.text = token
        applyFilter()
    }

    func filterByTag(_ tag: String) {
        if source.isWorkspace {
            source = lastLibrarySource
        }
        if !filter.tags.contains(tag) {
            filter.tags.append(tag)
        }
        applyFilter()
    }

    /// Jumps from the Tag Manager to a clean grid filtered to a single tag.
    func openTagInGrid(_ tag: String) {
        searchDebounceTask?.cancel()
        filter.reset()
        searchText = ""
        filter.tags = [tag]
        source = .photostream
        lastLibrarySource = .photostream
        applyFilter()
    }

    // MARK: - Global Tag Manager Actions

    func photosWithAnyTag(_ tags: [String], limit: Int = 100_000) async -> [Photo] {
        guard !tags.isEmpty else { return [] }
        if isLocalIndexReady, let indexed = try? await libraryIndex.photos(withAnyTag: tags, limit: limit) {
            return indexed
        }
        let lower = Set(tags.map { $0.lowercased() })
        return photos.filter { photo in
            photo.tags.contains { lower.contains($0.lowercased()) }
        }
    }

    /// Renames a single tag or merges multiple variant tags into one canonical tag across
    /// every affected photo in Flickr and the local SQLite index.
    func globalMergeTags(sources: [String], into canonical: String) async {
        guard let client, canWrite else { return }
        let trimmedCanonical = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCanonical.isEmpty, !sources.isEmpty else { return }

        let affected = await photosWithAnyTag(sources)
        let plan = TagTaxonomy.planMerge(sourceTags: sources, into: trimmedCanonical, photos: affected)
        guard !plan.isEmpty else {
            report("No photos needed tag updates.")
            return
        }

        let isSingleRename = sources.count == 1
        let verb = isSingleRename
            ? "Renaming \u{201C}\(sources[0])\u{201D} → \u{201C}\(trimmedCanonical)\u{201D}"
            : "Merging \(sources.count) tags into \u{201C}\(trimmedCanonical)\u{201D}"

        await run("\(verb) (\(plan.count) photo\(plan.count == 1 ? "" : "s"))…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (Photo, [String], Bool) in
                do {
                    try await client.setTags(photoID: item.photo.id, tags: item.newTags)
                    var updated = item.photo
                    updated.tags = item.newTags
                    return (updated, item.newTags, true)
                } catch {
                    return (item.photo, item.newTags, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.2 {
                    updatedPhotos.append(outcome.0)
                    self.applyTagsInMemory(photoID: outcome.0.id, tags: outcome.1)
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
                await self.refreshLocalTagCounts()
            }

            if failed == 0 {
                let doneVerb = isSingleRename
                    ? "Renamed \u{201C}\(sources[0])\u{201D} to \u{201C}\(trimmedCanonical)\u{201D}"
                    : "Merged \(sources.count) tags into \u{201C}\(trimmedCanonical)\u{201D}"
                self.report("\(doneVerb) across \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Updated \(updatedPhotos.count) photos; \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Deletes one or more tags globally across every photo carrying them.
    func globalDeleteTags(_ tags: [String]) async {
        guard let client, canWrite, !tags.isEmpty else { return }

        let affected = await photosWithAnyTag(tags)
        let plan = TagTaxonomy.planDelete(tags: tags, photos: affected)
        guard !plan.isEmpty else {
            report("No photos carry the selected tag\(tags.count == 1 ? "" : "s").")
            return
        }

        let label = tags.count == 1 ? "\u{201C}\(tags[0])\u{201D}" : "\(tags.count) tags"
        await run("Deleting \(label) from \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (Photo, [String], Bool) in
                do {
                    try await client.setTags(photoID: item.photo.id, tags: item.newTags)
                    var updated = item.photo
                    updated.tags = item.newTags
                    return (updated, item.newTags, true)
                } catch {
                    return (item.photo, item.newTags, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.2 {
                    updatedPhotos.append(outcome.0)
                    self.applyTagsInMemory(photoID: outcome.0.id, tags: outcome.1)
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
                await self.refreshLocalTagCounts()
            }

            if failed == 0 {
                self.report("Deleted \(label) from \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Updated \(updatedPhotos.count) photos; \(failed) failed.", kind: .failure)
            }
        }
    }

    private func applyTagsInMemory(photoID: String, tags: [String]) {
        if let idx = photos.firstIndex(where: { $0.id == photoID }) {
            photos[idx].tags = tags
        }
        if let idx = mapPhotos.firstIndex(where: { $0.id == photoID }) {
            mapPhotos[idx].tags = tags
        }
        if let idx = ungeotaggedMapPhotos.firstIndex(where: { $0.id == photoID }) {
            ungeotaggedMapPhotos[idx].tags = tags
        }
        if var ctx = lightboxPhotoContext, let idx = ctx.firstIndex(where: { $0.id == photoID }) {
            ctx[idx].tags = tags
            lightboxPhotoContext = ctx
        }
        if let idx = visionQueue.items.firstIndex(where: { $0.id == photoID }) {
            visionQueue.items[idx].photo.tags = tags
        }
    }

    func applyFilter() {
        selection = []
        schedulePhotoLoad(reset: true)
    }

    func runSearch() {
        searchDebounceTask?.cancel()
        filter.text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        applyFilter()
    }

    func clearFilter() {
        searchDebounceTask?.cancel()
        filter.reset()
        searchText = ""
        applyFilter()
    }

    func appendSearchToken(_ token: String) {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        searchText = trimmed.isEmpty ? token : "\(trimmed) \(token)"
        runSearch()
    }

    func loadTags() async {
        guard let client else { return }
        availableTags = (try? await client.myTags())?.sorted() ?? []
    }

    func loadExif(for photo: Photo) async {
        guard let client else { return }
        exifLoadTask?.cancel()

        let photoID = photo.id
        isLoadingExif = true

        let task = Task {
            if isLocalIndexReady, let memberAlbums = try? await libraryIndex.albumsContaining(photoID: photoID) {
                if !Task.isCancelled { selectedPhotoAlbums = memberAlbums }
            } else {
                selectedPhotoAlbums = []
            }

            if let cached = await exifCache.cached(photoID) {
                guard !Task.isCancelled else { return }
                exifEntries = cached
                isLoadingExif = false
                if !cached.isEmpty {
                    try? await libraryIndex.updateExif([photoID: cached])
                }
                return
            }
            do {
                let entries = try await client.exif(for: photoID)
                guard !Task.isCancelled else { return }
                await exifCache.store(entries, for: photoID)
                await exifCache.save()
                try? await libraryIndex.updateExif([photoID: entries])
                exifEntries = entries
            } catch is CancellationError {
                return
            } catch let FlickrError.api(code, _) where code == 1 || code == 2 {
                guard !Task.isCancelled else { return }
                await exifCache.store([], for: photoID)
                await exifCache.save()
                exifEntries = []
            } catch {
                guard !Task.isCancelled else { return }
                exifEntries = []
            }
            isLoadingExif = false
        }

        exifLoadTask = task
        await task.value
    }

    /// Persists an AI Vision result in memory AND indexes it into SQLite FTS5.
    func recordVisionResult(_ result: VisionResult) {
        visionResults[result.photo.id] = result
        if result.analysis != nil {
            Task {
                try? await libraryIndex.saveVisionResult(result)
                await refreshIndexStats()
            }
        }
    }

    /// Syncs newly fetched bulk EXIF entries into SQLite FTS5 so camera/lens/ISO search works immediately.
    func indexExifEntries(_ entriesByPhotoID: [String: [ExifEntry]]) async {
        try? await libraryIndex.updateExif(entriesByPhotoID)
        await refreshIndexStats()
    }

    // MARK: - Mutations (Write-Through to Local Index)

    func updateLocalPhoto(_ id: String, _ transform: (inout Photo) -> Void) {
        var updated: Photo?
        if let index = photos.firstIndex(where: { $0.id == id }) {
            transform(&photos[index])
            updated = photos[index]
        }
        if let mapIndex = mapPhotos.firstIndex(where: { $0.id == id }) {
            transform(&mapPhotos[mapIndex])
            if updated == nil { updated = mapPhotos[mapIndex] }
        }
        if var ctx = lightboxPhotoContext, let ctxIndex = ctx.firstIndex(where: { $0.id == id }) {
            transform(&ctx[ctxIndex])
            lightboxPhotoContext = ctx
            if updated == nil { updated = ctx[ctxIndex] }
        }
        if let qIndex = visionQueue.items.firstIndex(where: { $0.id == id }) {
            transform(&visionQueue.items[qIndex].photo)
            if updated == nil { updated = visionQueue.items[qIndex].photo }
        }
        if let updated {
            Task { try? await libraryIndex.upsertPhotos([updated]) }
        }
    }

    private func refreshLocalTagCounts() async {
        if let counts = try? await libraryIndex.tagCounts() {
            tagCounts = counts
            availableTags = counts.map(\.tag)
        }
    }

    func saveMeta(photoID: String, title: String, description: String) async {
        guard let client else { return }
        await run("Saving…") {
            try await client.setMeta(photoID: photoID, title: title, description: description)
            self.updateLocalPhoto(photoID) {
                $0.title = title
                $0.description = description
            }
            self.report("Saved.", kind: .success)
        }
    }

    func saveTags(photoID: String, tags: [String]) async {
        guard let client else { return }
        await run("Saving tags…") {
            try await client.setTags(photoID: photoID, tags: tags)
            self.updateLocalPhoto(photoID) { $0.tags = tags }
            await self.refreshLocalTagCounts()
            self.report("Tags saved.", kind: .success)
        }
    }

    func saveMetadataAndTags(
        photoID: String,
        title: String?,
        description: String?,
        tags: [String]?
    ) async {
        guard let client else { return }
        await run("Saving…") {
            if let title, let description {
                try await client.setMeta(photoID: photoID, title: title, description: description)
                self.updateLocalPhoto(photoID) {
                    $0.title = title
                    $0.description = description
                }
            }
            if let tags {
                try await client.setTags(photoID: photoID, tags: tags)
                self.updateLocalPhoto(photoID) { $0.tags = tags }
                await self.refreshLocalTagCounts()
            }
            self.report("Saved.", kind: .success)
        }
    }

    func setVisibility(photoID: String, visibility: PhotoVisibility) async {
        guard let client else { return }
        await run("Updating visibility…") {
            try await client.setPerms(
                photoID: photoID,
                isPublic: visibility.isPublic,
                isFriend: visibility.isFriend,
                isFamily: visibility.isFamily
            )
            self.updateLocalPhoto(photoID) {
                $0.isPublic = visibility.isPublic
                $0.isFriend = visibility.isFriend
                $0.isFamily = visibility.isFamily
            }
            self.report("Visibility set to \(visibility.label).", kind: .success)
        }
    }

    func bulkSetLicense(_ license: FlickrLicense, for targets: [Photo]) async {
        guard let client, canWrite else { return }
        let toUpdate = targets.filter { $0.license != license.rawValue }
        guard !toUpdate.isEmpty else {
            report("All selected photos already have \(license.shortLabel).")
            return
        }

        let skipped = targets.count - toUpdate.count
        await run("Setting license on \(toUpdate.count) photo\(toUpdate.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(toUpdate, maxConcurrent: 3) { photo -> (Photo, Bool) in
                do {
                    try await client.setLicense(photoID: photo.id, license: license)
                    var updated = photo
                    updated.license = license.rawValue
                    return (updated, true)
                } catch {
                    return (photo, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.1 {
                    updatedPhotos.append(outcome.0)
                    let id = outcome.0.id
                    if let idx = self.photos.firstIndex(where: { $0.id == id }) {
                        self.photos[idx].license = license.rawValue
                    }
                    if let mapIdx = self.mapPhotos.firstIndex(where: { $0.id == id }) {
                        self.mapPhotos[mapIdx].license = license.rawValue
                    }
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) unchanged)" : ""
                self.report("Set license to \(license.shortLabel) on \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s")\(extra).", kind: .success)
            } else {
                self.report("Updated license on \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    func bulkSetContentType(_ contentType: FlickrContentType, for targets: [Photo]) async {
        guard let client, canWrite, !targets.isEmpty else { return }

        await run("Setting content type on \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0

            _ = await runConcurrent(targets, maxConcurrent: 3) { photo -> Bool in
                do {
                    try await client.setContentType(photoID: photo.id, contentType: contentType)
                    return true
                } catch {
                    return false
                }
            } onResult: { ok, done, total in
                self.progress = Double(done) / Double(total)
                if ok { succeeded += 1 } else { failed += 1 }
            }

            if failed == 0 {
                self.report("Set content type to \(contentType.label) on \(succeeded) photo\(succeeded == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Updated content type on \(succeeded); \(failed) failed.", kind: .failure)
            }
        }
    }

    func bulkSetSafetyLevel(
        _ safetyLevel: FlickrSafetyLevel,
        hidden: Bool?,
        for targets: [Photo]
    ) async {
        guard let client, canWrite, !targets.isEmpty else { return }

        await run("Setting safety level on \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0

            _ = await runConcurrent(targets, maxConcurrent: 3) { photo -> Bool in
                do {
                    try await client.setSafetyLevel(
                        photoID: photo.id,
                        safetyLevel: safetyLevel,
                        hidden: hidden
                    )
                    return true
                } catch {
                    return false
                }
            } onResult: { ok, done, total in
                self.progress = Double(done) / Double(total)
                if ok { succeeded += 1 } else { failed += 1 }
            }

            if failed == 0 {
                self.report("Set safety level to \(safetyLevel.label) on \(succeeded) photo\(succeeded == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Updated safety level on \(succeeded); \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Computes suggested auto-grouped shoots for unfiled photos in "Not in an album".
    func suggestedUnfiledShoots(options: ShootClusterer.Options = ShootClusterer.Options()) async -> [PhotoShoot] {
        let unfiled: [Photo]
        if isLocalIndexReady {
            unfiled = await photosInScope(.notInAlbum)
        } else {
            unfiled = photos
        }
        guard unfiled.count >= options.minPhotosPerShoot else { return [] }
        let labels = (try? await libraryIndex.placeLabels(for: Set(unfiled.map(\.id)))) ?? [:]
        return await Task.detached(priority: .userInitiated) {
            ShootClusterer.group(photos: unfiled, placeLabels: labels, options: options)
        }.value
    }

    func bulkSetVisibility(_ visibility: PhotoVisibility, for targets: [Photo]) async {
        guard let client, canWrite else { return }
        let toUpdate = targets.filter { $0.visibility != visibility }
        guard !toUpdate.isEmpty else {
            report("All selected photos are already \(visibility.label.lowercased()).")
            return
        }

        let skipped = targets.count - toUpdate.count
        await run("Setting visibility on \(toUpdate.count) photo\(toUpdate.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(toUpdate, maxConcurrent: 3) { photo -> (Photo, Bool) in
                do {
                    try await client.setPerms(
                        photoID: photo.id,
                        isPublic: visibility.isPublic,
                        isFriend: visibility.isFriend,
                        isFamily: visibility.isFamily
                    )
                    var updated = photo
                    updated.isPublic = visibility.isPublic
                    updated.isFriend = visibility.isFriend
                    updated.isFamily = visibility.isFamily
                    return (updated, true)
                } catch {
                    return (photo, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.1 {
                    updatedPhotos.append(outcome.0)
                    if let idx = self.photos.firstIndex(where: { $0.id == outcome.0.id }) {
                        self.photos[idx].isPublic = visibility.isPublic
                        self.photos[idx].isFriend = visibility.isFriend
                        self.photos[idx].isFamily = visibility.isFamily
                    }
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) unchanged)" : ""
                self.report("Set \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s") to \(visibility.label)\(extra).", kind: .success)
            } else {
                self.report("Updated \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    func bulkEditTags(adding: [String], removing: [String], for targets: [Photo]) async {
        guard let client, canWrite else { return }
        let plan: [(photo: Photo, newTags: [String])] = targets.compactMap { photo in
            guard let updated = BulkMetadata.updatedTags(
                existing: photo.tags,
                adding: adding,
                removing: removing
            ) else { return nil }
            return (photo, updated)
        }
        guard !plan.isEmpty else {
            report("No tag changes needed for the selected photos.")
            return
        }

        let skipped = targets.count - plan.count
        await run("Updating tags on \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (Photo, [String], Bool) in
                do {
                    try await client.setTags(photoID: item.photo.id, tags: item.newTags)
                    var updated = item.photo
                    updated.tags = item.newTags
                    return (updated, item.newTags, true)
                } catch {
                    return (item.photo, item.newTags, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.2 {
                    updatedPhotos.append(outcome.0)
                    if let idx = self.photos.firstIndex(where: { $0.id == outcome.0.id }) {
                        self.photos[idx].tags = outcome.1
                    }
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
                await self.refreshLocalTagCounts()
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) unchanged)" : ""
                self.report("Updated tags on \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s")\(extra).", kind: .success)
            } else {
                self.report("Updated tags on \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    func bulkEditDescription(
        mode: BulkMetadata.DescriptionMode,
        text: String,
        for targets: [Photo]
    ) async {
        guard let client, canWrite else { return }
        let plan: [(photo: Photo, newDescription: String)] = targets.compactMap { photo in
            guard let updated = BulkMetadata.updatedDescription(
                existing: photo.description,
                mode: mode,
                text: text
            ) else { return nil }
            return (photo, updated)
        }
        guard !plan.isEmpty else {
            report("No description changes needed for the selected photos.")
            return
        }

        let skipped = targets.count - plan.count
        await run("Updating descriptions on \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (Photo, String, Bool) in
                do {
                    try await client.setMeta(
                        photoID: item.photo.id,
                        title: item.photo.title,
                        description: item.newDescription
                    )
                    var updated = item.photo
                    updated.description = item.newDescription
                    return (updated, item.newDescription, true)
                } catch {
                    return (item.photo, item.newDescription, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.2 {
                    updatedPhotos.append(outcome.0)
                    if let idx = self.photos.firstIndex(where: { $0.id == outcome.0.id }) {
                        self.photos[idx].description = outcome.1
                    }
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) skipped)" : ""
                self.report("Updated descriptions on \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s")\(extra).", kind: .success)
            } else {
                self.report("Updated descriptions on \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Shifts `dateTaken` by `shift` across `targets` via `flickr.photos.setDates`
    /// and writes the updated timestamps through to memory and SQLite.
    func bulkShiftCaptureDate(_ shift: BulkMetadata.DateShift, for targets: [Photo]) async {
        guard let client, canWrite else { return }
        let plan = BulkMetadata.dateShiftPlan(for: targets, shift: shift)
        guard !plan.isEmpty else {
            report(shift.isZero
                ? "Enter a non-zero offset to shift capture dates."
                : "None of the selected photos have a capture date to shift.")
            return
        }

        let skipped = targets.count - plan.count
        await run("Shifting capture dates (\(shift.summary)) on \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(plan, maxConcurrent: 3) { entry -> (Photo, Date, Bool) in
                do {
                    try await client.setDates(
                        photoID: entry.photo.id,
                        dateTaken: entry.newDate,
                        dateTakenGranularity: 0
                    )
                    var updated = entry.photo
                    updated.dateTaken = entry.newDate
                    return (updated, entry.newDate, true)
                } catch {
                    return (entry.photo, entry.newDate, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.2 {
                    updatedPhotos.append(outcome.0)
                    let id = outcome.0.id
                    let newDate = outcome.1
                    if let idx = self.photos.firstIndex(where: { $0.id == id }) {
                        self.photos[idx].dateTaken = newDate
                    }
                    if let mapIdx = self.mapPhotos.firstIndex(where: { $0.id == id }) {
                        self.mapPhotos[mapIdx].dateTaken = newDate
                    }
                    if var ctx = self.lightboxPhotoContext, let ctxIdx = ctx.firstIndex(where: { $0.id == id }) {
                        ctx[ctxIdx].dateTaken = newDate
                        self.lightboxPhotoContext = ctx
                    }
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) without capture date skipped)" : ""
                self.report(
                    "Shifted \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s") by \(shift.summary)\(extra).",
                    kind: .success
                )
            } else {
                self.report("Shifted \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Assigns a single GPS coordinate (and optional resolved `PlaceInfo`) to one or more photos
    /// via `flickr.photos.geo.setLocation`, updating memory and SQLite immediately.
    func bulkSetLocation(
        latitude: Double,
        longitude: Double,
        place: PlaceInfo? = nil,
        for targets: [Photo]
    ) async {
        guard let client, canWrite, !targets.isEmpty else { return }

        await run("Setting location on \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(targets, maxConcurrent: 3) { photo -> (Photo, Bool) in
                do {
                    try await client.setLocation(photoID: photo.id, latitude: latitude, longitude: longitude)
                    var updated = photo
                    updated.latitude = latitude
                    updated.longitude = longitude
                    return (updated, true)
                } catch {
                    return (photo, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.1 {
                    let updated = outcome.0
                    updatedPhotos.append(updated)
                    self.applyLocationInMemory(photo: updated)
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
                let resolvedPlace: PlaceInfo?
                if let place, !place.isEmpty {
                    resolvedPlace = place
                    await self.placeGeocoder.seedCache(latitude: latitude, longitude: longitude, info: place)
                } else {
                    resolvedPlace = await self.placeGeocoder.reverseGeocode(latitude: latitude, longitude: longitude)
                }
                if let resolvedPlace, !resolvedPlace.isEmpty {
                    var updates: [String: PlaceInfo] = [:]
                    for p in updatedPhotos { updates[p.id] = resolvedPlace }
                    try? await self.libraryIndex.updatePlaces(updates)
                    if let selID = self.singleSelectedPhoto?.id, updates[selID] != nil {
                        self.selectedPhotoPlace = resolvedPlace
                    }
                }
                await self.refreshIndexStats()
                await self.refreshPlaceCounts()
            }

            let placeSuffix = (place?.displayLabel).flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            if failed == 0 {
                self.report(
                    "Set location on \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s")\(placeSuffix).",
                    kind: .success
                )
            } else {
                self.report("Geotagged \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Removes GPS coordinates from `targets` via `flickr.photos.geo.removeLocation`.
    func bulkRemoveLocation(for targets: [Photo]) async {
        guard let client, canWrite else { return }
        let geotagged = targets.filter(\.hasLocation)
        guard !geotagged.isEmpty else {
            report("None of the selected photos have location data.")
            return
        }

        await run("Removing location from \(geotagged.count) photo\(geotagged.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(geotagged, maxConcurrent: 3) { photo -> (Photo, Bool) in
                do {
                    try await client.removeLocation(photoID: photo.id)
                    var updated = photo
                    updated.latitude = nil
                    updated.longitude = nil
                    return (updated, true)
                } catch {
                    return (photo, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.1 {
                    let updated = outcome.0
                    updatedPhotos.append(updated)
                    self.applyLocationInMemory(photo: updated)
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
                if let selID = self.singleSelectedPhoto?.id,
                   updatedPhotos.contains(where: { $0.id == selID }) {
                    self.selectedPhotoPlace = nil
                }
                await self.refreshIndexStats()
                await self.refreshPlaceCounts()
            }

            if failed == 0 {
                self.report("Removed location from \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Removed location from \(updatedPhotos.count); \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Applies per-photo GPX-interpolated coordinates via `flickr.photos.geo.setLocation`.
    func applyGPXMatches(_ matches: [GPXPhotoMatch]) async {
        guard let client, canWrite, !matches.isEmpty else { return }

        await run("Applying GPX coordinates to \(matches.count) photo\(matches.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0

            _ = await runConcurrent(matches, maxConcurrent: 3) { match -> (Photo, Bool) in
                do {
                    try await client.setLocation(
                        photoID: match.photo.id,
                        latitude: match.coordinate.latitude,
                        longitude: match.coordinate.longitude
                    )
                    var updated = match.photo
                    updated.latitude = match.coordinate.latitude
                    updated.longitude = match.coordinate.longitude
                    return (updated, true)
                } catch {
                    return (match.photo, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.1 {
                    let updated = outcome.0
                    updatedPhotos.append(updated)
                    self.applyLocationInMemory(photo: updated)
                } else {
                    failed += 1
                }
            }

            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
                await self.refreshIndexStats()
                await self.refreshPlaceCounts()
            }

            if failed == 0 {
                self.report("Geotagged \(updatedPhotos.count) photo\(updatedPhotos.count == 1 ? "" : "s") from GPX track.", kind: .success)
            } else {
                self.report("Geotagged \(updatedPhotos.count) from GPX; \(failed) failed.", kind: .failure)
            }
        }
    }

    private func applyLocationInMemory(photo updated: Photo) {
        if let idx = photos.firstIndex(where: { $0.id == updated.id }) {
            photos[idx].latitude = updated.latitude
            photos[idx].longitude = updated.longitude
        }
        if var ctx = lightboxPhotoContext, let idx = ctx.firstIndex(where: { $0.id == updated.id }) {
            ctx[idx].latitude = updated.latitude
            ctx[idx].longitude = updated.longitude
            lightboxPhotoContext = ctx
        }
        if let qIdx = visionQueue.items.firstIndex(where: { $0.id == updated.id }) {
            visionQueue.items[qIdx].photo.latitude = updated.latitude
            visionQueue.items[qIdx].photo.longitude = updated.longitude
        }
        if updated.hasLocation {
            if let mapIdx = mapPhotos.firstIndex(where: { $0.id == updated.id }) {
                mapPhotos[mapIdx] = updated
            } else {
                mapPhotos.insert(updated, at: 0)
            }
            ungeotaggedMapPhotos.removeAll { $0.id == updated.id }
        } else {
            mapPhotos.removeAll { $0.id == updated.id }
            if !ungeotaggedMapPhotos.contains(where: { $0.id == updated.id }) {
                ungeotaggedMapPhotos.insert(updated, at: 0)
            }
        }
    }

    func applyVisionTitles(from results: [VisionResult]) async {
        guard let client else { return }
        let updates = results.compactMap { result -> (photoID: String, title: String)? in
            guard let title = result.analysis?.suggestedTitle, !title.isEmpty else { return nil }
            return (result.photo.id, title)
        }
        guard !updates.isEmpty else { return }

        await run("Applying \(updates.count) title\(updates.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0
            for (index, item) in updates.enumerated() {
                self.progress = Double(index) / Double(updates.count)
                let liveDescription = self.photos.first(where: { $0.id == item.photoID })?.description ?? ""
                do {
                    try await client.setMeta(photoID: item.photoID, title: item.title, description: liveDescription)
                    self.updateLocalPhoto(item.photoID) { $0.title = item.title }
                    succeeded += 1
                } catch {
                    failed += 1
                }
            }
            if failed == 0 {
                self.report("Applied \(succeeded) suggested title\(succeeded == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Applied \(succeeded) titles; \(failed) failed.", kind: .failure)
            }
        }
    }

    func applyVisionDescriptions(from results: [VisionResult], overwriteExisting: Bool) async {
        guard let client, canWrite else { return }
        let updates = results.compactMap { result -> (photo: Photo, summary: String)? in
            guard let summary = result.analysis?.summary, !summary.isEmpty else { return nil }
            let live = photos.first(where: { $0.id == result.photo.id }) ?? result.photo
            if !overwriteExisting && !live.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
            return (live, summary)
        }
        guard !updates.isEmpty else {
            report(overwriteExisting ? "No AI descriptions available to apply." : "All analyzed photos already have descriptions.")
            return
        }

        await run("Applying \(updates.count) description\(updates.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var failed = 0
            _ = await runConcurrent(updates, maxConcurrent: 3) { item -> (Photo, String, Bool) in
                do {
                    try await client.setMeta(photoID: item.photo.id, title: item.photo.title, description: item.summary)
                    var updated = item.photo
                    updated.description = item.summary
                    return (updated, item.summary, true)
                } catch {
                    return (item.photo, item.summary, false)
                }
            } onResult: { outcome, done, total in
                self.progress = Double(done) / Double(total)
                if outcome.2 {
                    updatedPhotos.append(outcome.0)
                    if let idx = self.photos.firstIndex(where: { $0.id == outcome.0.id }) {
                        self.photos[idx].description = outcome.1
                    }
                } else {
                    failed += 1
                }
            }
            if !updatedPhotos.isEmpty {
                try? await self.libraryIndex.upsertPhotos(updatedPhotos)
            }
            if failed == 0 {
                self.report("Applied \(updatedPhotos.count) AI description\(updatedPhotos.count == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Applied \(updatedPhotos.count) descriptions; \(failed) failed.", kind: .failure)
            }
        }
    }

    func mergeVisionTags(from results: [VisionResult]) async {
        guard let client else { return }
        let updates = results.compactMap { result -> (photoID: String, tags: [String])? in
            guard let suggested = result.analysis?.suggestedTags, !suggested.isEmpty else { return nil }
            let liveTags = photos.first(where: { $0.id == result.photo.id })?.tags ?? result.photo.tags
            let merged = Array(Set(liveTags).union(suggested)).sorted()
            return (result.photo.id, merged)
        }
        guard !updates.isEmpty else { return }

        await run("Merging tags for \(updates.count) photo\(updates.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0
            for (index, item) in updates.enumerated() {
                self.progress = Double(index) / Double(updates.count)
                do {
                    try await client.setTags(photoID: item.photoID, tags: item.tags)
                    self.updateLocalPhoto(item.photoID) { $0.tags = item.tags }
                    succeeded += 1
                } catch {
                    failed += 1
                }
            }
            await self.refreshLocalTagCounts()
            if failed == 0 {
                self.report("Merged tags for \(succeeded) photo\(succeeded == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Merged tags for \(succeeded) photos; \(failed) failed.", kind: .failure)
            }
        }
    }

    func deleteSelected() async {
        guard let client, canDelete else { return }
        let targets = selectedPhotos
        guard !targets.isEmpty else { return }

        await run("Deleting \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var deletedIDs: [String] = []
            var failures: [String] = []
            for (index, photo) in targets.enumerated() {
                self.progress = Double(index) / Double(targets.count)
                do {
                    try await client.delete(photoID: photo.id)
                    self.photos.removeAll { $0.id == photo.id }
                    self.mapPhotos.removeAll { $0.id == photo.id }
                    self.selection.remove(photo.id)
                    deletedIDs.append(photo.id)
                } catch {
                    failures.append(photo.title.isEmpty ? photo.id : photo.title)
                }
            }
            if !deletedIDs.isEmpty {
                try? await self.libraryIndex.deletePhotos(deletedIDs)
                self.totalPhotos = max(0, self.totalPhotos - deletedIDs.count)
                await self.refreshIndexStats()
                await self.refreshLocalTagCounts()
            }
            if failures.isEmpty {
                self.report("Deleted \(targets.count) photo\(targets.count == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Deleted \(targets.count - failures.count); failed on: \(failures.joined(separator: ", "))", kind: .failure)
            }
        }
    }

    // MARK: - Drag & Drop Payload

    private static let dragPrefix = "flickrino-photos:"

    static func encodeDragPayload(_ photoIDs: [String]) -> String {
        dragPrefix + photoIDs.joined(separator: ",")
    }

    static func decodeDragPayload(_ raw: String) -> [String]? {
        guard raw.hasPrefix(dragPrefix) else { return nil }
        let ids = raw.dropFirst(dragPrefix.count)
            .split(separator: ",")
            .map(String.init)
            .filter { !$0.isEmpty }
        return ids.isEmpty ? nil : ids
    }

    // MARK: - Albums

    func createAlbum(title: String, description: String, from photoIDs: [String]) async {
        guard let client, let cover = photoIDs.first else { return }
        await run("Creating album \u{201C}\(title)\u{201D}…") {
            let album = try await client.createAlbum(
                title: title, description: description, primaryPhotoID: cover
            )
            let rest = Array(photoIDs.dropFirst())
            for (index, photoID) in rest.enumerated() {
                self.progress = Double(index + 1) / Double(max(1, photoIDs.count))
                try? await client.addPhoto(photoID, toAlbum: album.id)
            }
            await self.loadAlbums()
            try? await self.libraryIndex.replaceAlbumMembership(albumID: album.id, photoIDs: photoIDs)
            if self.source == .notInAlbum {
                let filed = Set(photoIDs)
                self.photos.removeAll { filed.contains($0.id) }
                self.selection.subtract(filed)
                self.totalPhotos = max(0, self.totalPhotos - filed.count)
            }
            self.report("Created \u{201C}\(title)\u{201D} with \(photoIDs.count) photo\(photoIDs.count == 1 ? "" : "s").", kind: .success)
        }
    }

    func addSelectedToAlbum(_ album: Album) async {
        await addPhotoIDs(selectedPhotos.map(\.id), toAlbum: album)
    }

    func addPhotoIDs(_ photoIDs: [String], toAlbum album: Album) async {
        guard let client, canWrite, !photoIDs.isEmpty else { return }
        await run("Adding \(photoIDs.count) photo\(photoIDs.count == 1 ? "" : "s") to \(album.title)…") {
            var added = 0
            var alreadyThere = 0
            for (index, photoID) in photoIDs.enumerated() {
                self.progress = Double(index) / Double(photoIDs.count)
                do {
                    try await client.addPhoto(photoID, toAlbum: album.id)
                    try? await self.libraryIndex.addPhoto(photoID, toAlbum: album.id)
                    added += 1
                } catch let FlickrError.api(code, _) where code == 3 {
                    try? await self.libraryIndex.addPhoto(photoID, toAlbum: album.id)
                    alreadyThere += 1
                }
            }
            await self.loadAlbums()
            var message = "Added \(added) to \(album.title)."
            if alreadyThere > 0 { message += " \(alreadyThere) already there." }
            self.report(message, kind: .success)
        }
    }

    /// Reorders photos inside the currently viewed album, updating the grid optimistically
    /// and persisting the complete album order to Flickr + SQLite.
    func reorderCurrentAlbum(moving photoIDs: [String], before targetPhotoID: String) async {
        guard let client, canWrite, filter.sort == nil,
              case let .album(albumID) = source else { return }

        let visibleIDs = photos.map(\.id)
        let indexedIDs = (try? await libraryIndex.photoIDs(inAlbum: albumID)) ?? []
        // Ensure we send the complete album order to Flickr even if only the first page is loaded.
        var fullIDs = visibleIDs
        if !indexedIDs.isEmpty {
            let visibleSet = Set(visibleIDs)
            fullIDs.append(contentsOf: indexedIDs.filter { !visibleSet.contains($0) })
        }

        guard let newOrder = AlbumOrdering.reordered(
            allIDs: fullIDs,
            moving: photoIDs,
            before: targetPhotoID
        ) else { return }

        // Optimistically reorder visible grid cells immediately.
        let photoByID = Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0) })
        let previousPhotos = photos
        photos = newOrder.compactMap { photoByID[$0] }

        do {
            try await client.reorderPhotos(newOrder, inAlbum: albumID)
            try? await libraryIndex.replaceAlbumMembership(albumID: albumID, photoIDs: newOrder)
            report("Album order saved.", kind: .success)
        } catch {
            photos = previousPhotos
            report(error)
        }
    }

    /// Builds a `BackupExporter` plan for selected photos, a single album, or the entire library.
    func buildBackupPlan(
        album: Album? = nil,
        fullLibrary: Bool = false,
        organizeIntoAlbumFolders: Bool = true
    ) async -> [BackupPlanItem] {
        if fullLibrary {
            var allPhotos = await photosInScope(.photostream)
            if !isLocalIndexReady, let client {
                var fetched: [Photo] = []
                var currentPage = 1
                var totalPages = 1
                repeat {
                    guard let pageResult = try? await client.myPhotos(page: currentPage) else { break }
                    fetched.append(contentsOf: pageResult.photos)
                    totalPages = pageResult.pages
                    currentPage += 1
                } while currentPage <= totalPages && !Task.isCancelled
                if !fetched.isEmpty { allPhotos = fetched }
            }
            let memberships = (try? await libraryIndex.allAlbumMemberships()) ?? [:]
            return BackupExporter.buildPlan(
                photos: allPhotos,
                albums: albums,
                albumMemberships: memberships,
                organizeIntoAlbumFolders: organizeIntoAlbumFolders
            )
        }
        if let album {
            var albumPhotos: [Photo]
            if isLocalIndexReady {
                albumPhotos = await photosInScope(.album(album.id))
            } else if let client {
                var fetched: [Photo] = []
                var currentPage = 1
                var totalPages = 1
                repeat {
                    guard let pageResult = try? await client.photos(inAlbum: album.id, page: currentPage) else { break }
                    fetched.append(contentsOf: pageResult.photos)
                    totalPages = pageResult.pages
                    currentPage += 1
                } while currentPage <= totalPages && !Task.isCancelled
                albumPhotos = fetched
            } else {
                albumPhotos = photos
            }
            let memberships = [album.id: albumPhotos.map(\.id)]
            return BackupExporter.buildPlan(
                photos: albumPhotos,
                albums: [album],
                albumMemberships: memberships,
                organizeIntoAlbumFolders: organizeIntoAlbumFolders
            )
        }
        return BackupExporter.buildPlan(
            photos: selectedPhotos,
            organizeIntoAlbumFolders: false
        )
    }

    func removeSelectedFromCurrentAlbum() async {
        guard let client, let album = albumForCurrentSource else { return }
        let ids = Array(selection)
        await run("Removing from \(album.title)…") {
            try await client.removePhotos(ids, fromAlbum: album.id)
            try? await self.libraryIndex.removePhotos(ids, fromAlbum: album.id)
            self.photos.removeAll { ids.contains($0.id) }
            self.totalPhotos = max(0, self.totalPhotos - ids.count)
            self.selection = []
            await self.loadAlbums()
            self.report("Removed \(ids.count) from \(album.title).", kind: .success)
        }
    }

    func renameAlbum(_ album: Album, title: String, description: String) async {
        guard let client else { return }
        await run("Renaming album…") {
            try await client.editAlbumMeta(albumID: album.id, title: title, description: description)
            await self.loadAlbums()
            self.report("Album updated.", kind: .success)
        }
    }

    func setAlbumCover(_ album: Album, photoID: String) async {
        guard let client else { return }
        await run("Setting cover…") {
            try await client.setAlbumCover(albumID: album.id, photoID: photoID)
            await self.loadAlbums()
            self.report("Cover updated.", kind: .success)
        }
    }

    func deleteAlbum(_ album: Album) async {
        guard let client else { return }
        await run("Deleting album…") {
            try await client.deleteAlbum(album.id)
            if case let .album(id) = self.source, id == album.id {
                self.source = .photostream
            }
            await self.loadAlbums()
            await self.loadPhotos(reset: true)
            self.report("Deleted album \u{201C}\(album.title)\u{201D}. The photos are still in your photostream.", kind: .success)
        }
    }
}
