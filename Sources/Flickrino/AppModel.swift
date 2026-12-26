import AppKit
import FlickrKit
import Observation
import Security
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

/// Frees a large value away from the main thread, where releasing the strings of 100,000 photos
/// drops frames. It holds the value for a moment first: views let go of theirs on their next update,
/// and whichever reference goes last does the work.
func releaseInBackground<Value: Sendable>(_ value: Value) {
    Task.detached(priority: .utility) {
        try? await Task.sleep(for: .seconds(1))
        withExtendedLifetime(value) {}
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
    private static let localPageSize = 200
    private static let visionBatchFlushThreshold = 20
    private static let uiBatchFlushInterval: CFAbsoluteTime = 0.1

    // MARK: Extracted Observable Sub-Stores

    let activity = ActivityProgressStore()
    let syncStatus = SyncStatusStore()
    @ObservationIgnored let transfers = TransferActivity()
    let mutationCoordinator = PhotoMutationCoordinator()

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
            scheduleVisionSettingsSave()
        }
    }

    /// Cached runtime availability of Apple's built-in macOS models, populated off-main so
    /// SwiftUI `body` evaluation never instantiates `PrivateCloudComputeLanguageModel()`.
    private(set) var cachedAppleVisionStatus = AppleModelStatus(
        onDeviceAvailable: false,
        onDeviceHasVision: false,
        onDeviceSummary: "Checking Apple model availability…",
        privateCloudAvailable: false,
        privateCloudHasVision: false,
        privateCloudSummary: "Checking Private Cloud Compute availability…"
    )

    /// The record as last read or written, so a partial save can't drop fields.
    @ObservationIgnored
    private var stored = StoredCredentials()
    /// True until the keychain has been read. Kept separate from "not configured"
    /// so the UI doesn't flash the setup prompt at every launch.
    var isLoadingCredentials = true
    /// Non-nil if Keychain read failed (e.g. user clicked Deny or Keychain locked);
    /// blocks subsequent saves from overwriting existing secrets with empty defaults.
    private(set) var credentialLoadError: OSStatus? = nil

    // MARK: Library

    var albums: [Album] = []
    var photos: [Photo] = [] {
        didSet {
            cachedSelectedPhotos = nil
            if !isUpdatingPhotoElementsInPlace {
                rebuildPhotoIndex()
            }
        }
    }
    var source: PhotoSource = .photostream {
        didSet {
            cachedSelectedPhotos = nil
        }
    }
    /// Remembers the last photo-browsing view when switching into Analytics or AI Queue.
    var lastLibrarySource: PhotoSource = .photostream
    var selection: Set<String> = [] {
        didSet {
            cachedSelectedPhotos = nil
            if hasSelection == selection.isEmpty { hasSelection = !selection.isEmpty }
        }
    }
    /// For views that only care whether anything is selected, such as the toolbar, so they do not
    /// update each time the selection moves.
    private(set) var hasSelection = false
    var searchText = ""
    var filter = PhotoFilter()
    var savedSmartViews: [SavedSmartView] = [] {
        didSet {
            guard !isSuppressingSmartViewPersist else { return }
            persistSavedSmartViewsForCurrentAccount()
        }
    }
    var availableTags: [String] = []
    var tagCounts: [TagCount] = []
    var dismissedTagVariantGroupIDs: Set<String> = []

    // MARK: Places Map Workspace

    var mapPhotos: [Photo] = [] {
        didSet {
            cachedSelectedPhotos = nil
            if !isUpdatingMapElementsInPlace {
                rebuildMapPhotoIndex()
            }
        }
    }
    var ungeotaggedMapPhotos: [Photo] = [] {
        didSet {
            cachedSelectedPhotos = nil
        }
    }
    var placeCounts: [PlaceCount] = []
    var isLoadingMapPhotos = false
    /// When set (e.g. by clicking the Inspector mini-map), Places centers & selects this photo.
    var mapFocusPhotoID: String?
    var mapFocusRequestID = UUID()

    // MARK: Duplicate & Burst Finder

    var duplicateGroups: [DuplicateGroup] = []
    var dismissedDuplicateGroupIDs: Set<String> = []
    var duplicateAlbumMemberships: [String: [Album]] = [:]

    var isScanningDuplicates: Bool {
        get { activity.isScanningDuplicates }
        set { activity.isScanningDuplicates = newValue }
    }
    var duplicateScanLabel: String? {
        get { activity.duplicateScanLabel }
        set { activity.duplicateScanLabel = newValue }
    }
    var duplicateScanProgress: Double? {
        get { activity.duplicateScanProgress }
        set { activity.duplicateScanProgress = newValue }
    }

    // MARK: Reverse Geocoding

    var isGeocodingPlaces: Bool {
        get { activity.isGeocodingPlaces }
        set { activity.isGeocodingPlaces = newValue }
    }
    var geocodeStatusLabel: String? {
        get { activity.geocodeStatusLabel }
        set { activity.geocodeStatusLabel = newValue }
    }
    var geocodeProgress: Double? {
        get { activity.geocodeProgress }
        set { activity.geocodeProgress = newValue }
    }

    @ObservationIgnored
    private let placeGeocoder = PlaceGeocoder()

    var page = 1
    var totalPages = 1
    var totalPhotos = 0
    var isLoadingPhotos = false
    var isLoadingMore = false
    var photoLoadError: String?

    // MARK: Local SQLite FTS5 Index

    let libraryIndex: LibraryIndex
    var indexStats = IndexStats()
    var lastSearchDurationMs: Double?

    var isSyncingIndex: Bool {
        get { syncStatus.isSyncingIndex }
        set { syncStatus.isSyncingIndex = newValue }
    }
    var syncStatusLabel: String? {
        get { syncStatus.syncStatusLabel }
        set { syncStatus.syncStatusLabel = newValue }
    }
    var syncFraction: Double? {
        get { syncStatus.syncFraction }
        set { syncStatus.syncFraction = newValue }
    }

    var isLocalIndexReady: Bool {
        indexStats.isPopulated && (indexStats.userID == nil || indexStats.userID == token?.userID)
    }

    /// True only once a full sync has finished. `isLocalIndexReady` turns true after the first page so
    /// the grid can paint early; anything that claims to cover the whole library must check this instead.
    var isLocalIndexComplete: Bool {
        isLocalIndexReady && indexStats.lastFullSync != nil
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

    var busyMessage: String? {
        get { activity.busyMessage }
        set { activity.busyMessage = newValue }
    }
    var progress: Double? {
        get { activity.progress }
        set { activity.progress = newValue }
    }

    let exifCache: ExifCache
    let visionQueue = VisionQueue()

    // MARK: Internal Indexing, Caches & Task Lifecycle

    @ObservationIgnored private var photoIndexByID: [String: Int] = [:]
    @ObservationIgnored private var mapPhotoIndexByID: [String: Int] = [:]
    @ObservationIgnored private var isUpdatingPhotoElementsInPlace = false
    @ObservationIgnored private var isUpdatingMapElementsInPlace = false
    @ObservationIgnored private var cachedSelectedPhotos: [Photo]?
    @ObservationIgnored private var isSuppressingSmartViewPersist = false
    @ObservationIgnored private var isReorderingAlbum = false

    @ObservationIgnored private var credentialLoadTask: Task<Void, Never>?
    @ObservationIgnored private var keychainSaveTask: Task<Void, Never>?
    @ObservationIgnored private var googleRefreshTask: Task<GoogleOAuthToken, Error>?
    @ObservationIgnored private var appleVisionStatusTask: Task<Void, Never>?
    @ObservationIgnored private var visionSettingsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var pendingVisionPersistence: [String: VisionResult] = [:]
    @ObservationIgnored private var hasReportedVisionSaveFailure = false
    @ObservationIgnored private var visionBatchFlushTask: Task<Void, Never>?
    @ObservationIgnored private var activeVisionWriteTask: Task<Void, Never>?
    @ObservationIgnored private var indexStatsThrottleTask: Task<Void, Never>?
    @ObservationIgnored private var lastIndexStatsRefreshTime: CFAbsoluteTime = 0
    @ObservationIgnored private var signOutCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var trackedMutationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingQueueSQLiteWritesByPhotoID: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    @ObservationIgnored private var photoLoadTask: Task<Void, Never>?
    @ObservationIgnored private var photoLoadGeneration = 0
    @ObservationIgnored private var exifLoadTask: Task<Void, Never>?
    @ObservationIgnored private var activeExifPhotoID: String?
    @ObservationIgnored private var exifLoadGeneration = 0
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isFullSyncRunning = false
    @ObservationIgnored private var geocodeTask: Task<Void, Never>?
    @ObservationIgnored private var singlePlaceTask: Task<Void, Never>?
    @ObservationIgnored private var duplicateScanTask: Task<Void, Never>?
    @ObservationIgnored private var duplicateScanGeneration = 0
    @ObservationIgnored private var isVisualDuplicateScanRunning = false
    /// Scope and options chosen while a visual scan was running, applied when it ends.
    @ObservationIgnored private var deferredDuplicateScan: (photos: [Photo], options: DuplicateFinder.Options)?

    /// Carries Flickr calls when supplied by a test; `nil` uses the app's hardened sessions.
    @ObservationIgnored private let flickrSession: URLSession?

    init(libraryIndex: LibraryIndex = LibraryIndex(), flickrSession: URLSession? = nil) {
        self.libraryIndex = libraryIndex
        self.exifCache = ExifCache(libraryIndex: libraryIndex)
        self.flickrSession = flickrSession

        if let data = UserDefaults.standard.data(forKey: Self.visionSettingsKey),
           let decoded = try? JSONDecoder().decode(VisionSettings.self, from: data) {
            self.visionSettings = decoded
        } else {
            self.visionSettings = VisionSettings()
        }

        // Account-scoped Smart Views are loaded once credentials establish the signed-in userID.
        self.savedSmartViews = []

        refreshAppleVisionStatus()
    }

    // MARK: - Index Lookups & Memory Management

    /// O(1) verified lookup of a photo's index in `photos`.
    func photoIndex(for id: String) -> Int? {
        if let idx = photoIndexByID[id], photos.indices.contains(idx), photos[idx].id == id {
            return idx
        }
        return nil
    }

    private func rebuildPhotoIndex() {
        var index: [String: Int] = [:]
        index.reserveCapacity(photos.count)
        for (i, photo) in photos.enumerated() {
            index[photo.id] = i
        }
        photoIndexByID = index
    }

    private func rebuildMapPhotoIndex() {
        var index: [String: Int] = [:]
        index.reserveCapacity(mapPhotos.count)
        for (i, photo) in mapPhotos.enumerated() {
            index[photo.id] = i
        }
        mapPhotoIndexByID = index
    }

    private func inMemoryPhoto(for photoID: String) -> Photo? {
        if let idx = photoIndex(for: photoID) {
            return photos[idx]
        }
        if let mapIdx = mapPhotoIndexByID[photoID],
           mapPhotos.indices.contains(mapIdx),
           mapPhotos[mapIdx].id == photoID {
            return mapPhotos[mapIdx]
        }
        if let ungeoHit = ungeotaggedMapPhotos.first(where: { $0.id == photoID }) {
            return ungeoHit
        }
        return nil
    }

    /// Resolves the most authoritative local snapshot for `photoID`:
    /// SQLite `libraryIndex.photo(id:)` first, then in-memory `photos`/`mapPhotos`/`ungeotaggedMapPhotos`,
    /// and finally `fallback`.
    func authoritativePhoto(for photoID: String, fallback: Photo) async -> Photo {
        if let pendingWrite = pendingQueueSQLiteWritesByPhotoID[photoID]?.task {
            await pendingWrite.value
        }
        if let indexed = try? await libraryIndex.photo(id: photoID) {
            return indexed
        }
        if let inMemory = inMemoryPhoto(for: photoID) {
            return inMemory
        }
        return fallback
    }

    /// Off-main authoritative resolution for remote mutations: checks SQLite first (draining any
    /// queued write for this photo), then in-memory collections, then `client.photo(for:)` if absent
    /// locally, before `fallback`.
    nonisolated private func resolveAuthoritativePhotoOffMain(
        for photoID: String,
        client: FlickrClient,
        fallback: Photo
    ) async -> Photo {
        if let pendingWrite = await MainActor.run(body: { self.pendingQueueSQLiteWritesByPhotoID[photoID]?.task }) {
            await pendingWrite.value
        }
        if let indexed = try? await libraryIndex.photo(id: photoID) {
            return indexed
        }
        if let inMemory = await MainActor.run(body: { self.inMemoryPhoto(for: photoID) }) {
            return inMemory
        }
        if let remote = try? await client.photo(for: photoID) {
            return remote
        }
        return fallback
    }

    /// Resolves a photo for `flickr.photos.setMeta`, which replaces title and description together.
    /// The field that is not being edited has to come from Flickr: the local index only knows about
    /// web edits up to the last sync, and resending a stale value would silently revert them.
    nonisolated func resolvePhotoForMetaWrite(
        for photoID: String,
        client: FlickrClient,
        fallback: Photo
    ) async throws -> Photo {
        var photo = await resolveAuthoritativePhotoOffMain(for: photoID, client: client, fallback: fallback)
        let live = try await client.photo(for: photoID)
        photo.title = live.title
        photo.description = live.description
        return photo
    }

    /// Releases heavy workspace arrays when switching away from `Places` or `Duplicates`,
    /// preserving `mapPhotos` whenever Lightbox is currently open (e.g. opened from Places).
    func releaseWorkspaceMemory(except activeSource: PhotoSource) {
        if activeSource != .places && lightboxPhotoID == nil && !isLoadingMapPhotos {
            if !mapPhotos.isEmpty {
                releaseInBackground(mapPhotos)
                mapPhotos = []
            }
            if !ungeotaggedMapPhotos.isEmpty {
                ungeotaggedMapPhotos = []
            }
        }
        if activeSource != .duplicates && !activity.isScanningDuplicates && lightboxPhotoID == nil {
            if !duplicateGroups.isEmpty {
                releaseInBackground(duplicateGroups)
                duplicateGroups = []
            }
            if !duplicateAlbumMemberships.isEmpty {
                releaseInBackground(duplicateAlbumMemberships)
                duplicateAlbumMemberships = [:]
            }
        }
    }

    /// Tracks an asynchronous write-through or mutation task so `signOut()` can cancel it cleanly.
    @discardableResult
    private func trackMutationTask(
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.trackedMutationTasks.removeValue(forKey: id) }
            await operation()
        }
        trackedMutationTasks[id] = task
        return task
    }

    private func waitForPendingSignOutCleanup() async {
        if let cleanup = signOutCleanupTask {
            await cleanup.value
            if signOutCleanupTask == cleanup {
                signOutCleanupTask = nil
            }
        }
    }

    // MARK: - Vision Settings & Apple Model Status

    func refreshAppleVisionStatus() {
        appleVisionStatusTask?.cancel()
        appleVisionStatusTask = Task {
            let status = await Task.detached(priority: .utility) {
                AppleVisionAnalyzer.status()
            }.value
            guard !Task.isCancelled else { return }
            self.cachedAppleVisionStatus = status
        }
    }

    private func scheduleVisionSettingsSave() {
        visionSettingsSaveTask?.cancel()
        let snapshot = visionSettings
        visionSettingsSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self.persistVisionSettingsNow(snapshot)
        }
    }

    func flushVisionSettingsPersistence() {
        guard visionSettingsSaveTask != nil else { return }
        visionSettingsSaveTask?.cancel()
        visionSettingsSaveTask = nil
        persistVisionSettingsNow(visionSettings)
    }

    private func persistVisionSettingsNow(_ snapshot: VisionSettings) {
        visionSettingsSaveTask = nil
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.visionSettingsKey)
        }
    }

    // MARK: - Account-Scoped Smart Views

    private func loadSavedSmartViews(forUserID userID: String?) {
        isSuppressingSmartViewPersist = true
        defer { isSuppressingSmartViewPersist = false }

        guard let userID, !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            savedSmartViews = []
            return
        }

        let defaults = UserDefaults.standard
        let scopedKey = SavedSmartView.defaultsKey(forUserID: userID)
        if let data = defaults.data(forKey: scopedKey),
           let decoded = try? JSONDecoder().decode([SavedSmartView].self, from: data) {
            savedSmartViews = decoded
            return
        }

        // One-time migration from the legacy unscoped UserDefaults key into this account's key.
        if let legacyData = defaults.data(forKey: SavedSmartView.legacyDefaultsKey),
           let decoded = try? JSONDecoder().decode([SavedSmartView].self, from: legacyData) {
            defaults.set(legacyData, forKey: scopedKey)
            defaults.removeObject(forKey: SavedSmartView.legacyDefaultsKey)
            savedSmartViews = decoded
            return
        }

        savedSmartViews = []
    }

    private func persistSavedSmartViewsForCurrentAccount() {
        guard let userID = token?.userID,
              !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let key = SavedSmartView.defaultsKey(forUserID: userID)
        if let data = try? JSONEncoder().encode(savedSmartViews) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    // MARK: - Derived State

    var isConfigured: Bool { app.isFilled }
    var isConnected: Bool { token != nil }

    var client: FlickrClient? {
        guard app.isFilled else { return nil }
        return FlickrClient(app: app, token: token, permission: permission, session: flickrSession)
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
            return cachedAppleVisionStatus.privateCloudAvailable
        case .gemini:
            switch visionSettings.geminiAuthMode {
            case .apiKey: return hasGeminiKey && !visionSettings.geminiModel.trimmingCharacters(in: .whitespaces).isEmpty
            case .googleOAuth: return googleOAuthToken != nil && !visionSettings.geminiModel.trimmingCharacters(in: .whitespaces).isEmpty
            }
        case .claude:
            return hasAnthropicKey
        case .localServer:
            let validation = URLValidator.validateLocalServerURL(
                visionSettings.localServerURL,
                allowRemoteHTTPS: visionSettings.allowRemoteLocalServerHTTPS
            )
            return validation.url != nil
                && !visionSettings.localServerModel.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    var visionUnavailableReason: String? {
        switch visionSettings.provider {
        case .appleOnDevice:
            return nil
        case .applePrivateCloud:
            return cachedAppleVisionStatus.privateCloudAvailable ? nil : cachedAppleVisionStatus.privateCloudSummary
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
            let validation = URLValidator.validateLocalServerURL(
                visionSettings.localServerURL,
                allowRemoteHTTPS: visionSettings.allowRemoteLocalServerHTTPS
            )
            if case let .invalid(reason) = validation {
                return reason
            }
            return visionSettings.localServerModel.trimmingCharacters(in: .whitespaces).isEmpty
                ? "Configure an open-weight model (such as gemma3:12b) in Settings → AI."
                : nil
        }
    }

    /// Resolves a fresh Gemini credential, coalescing concurrent Google OAuth token refreshes
    /// so parallel Vision workers share one refresh request without spamming UI banners.
    func resolveGeminiCredential(mode: GeminiAuthMode? = nil) async throws -> GeminiCredential {
        switch mode ?? visionSettings.geminiAuthMode {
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
            if let inFlight = googleRefreshTask {
                let refreshed = try await inFlight.value
                return .bearerToken(refreshed.accessToken)
            }

            let clientID = googleOAuthClientID
            let clientSecret = googleOAuthClientSecret
            let refreshTask = Task<GoogleOAuthToken, Error> {
                try await GoogleOAuthService.refresh(
                    clientID: clientID,
                    clientSecret: clientSecret,
                    token: existing
                )
            }
            googleRefreshTask = refreshTask
            defer {
                if googleRefreshTask == refreshTask {
                    googleRefreshTask = nil
                }
            }

            let refreshed = try await refreshTask.value
            // Persist silently without replacing user-visible banners on background refreshes.
            if googleOAuthToken != nil {
                googleOAuthToken = refreshed
                try? await persistAsync()
            }
            return .bearerToken(refreshed.accessToken)
        }
    }

    /// Credentials for `settings`, which a queue run fixes when it starts.
    func makeVisionExecutionContext(for settings: VisionSettings) async -> VisionExecutionContext {
        var context = VisionExecutionContext(anthropicKey: effectiveAnthropicKey, settings: settings)
        if settings.provider == .gemini {
            do {
                context.geminiCredential = try await resolveGeminiCredential(mode: settings.geminiAuthMode)
            } catch {
                context.geminiCredentialError = HardenedSession.redactSensitiveText(error.localizedDescription)
            }
        }
        return context
    }

    var canWrite: Bool { permission == .write || permission == .delete }
    var canDelete: Bool { permission == .delete }

    /// Selected photos in display order, cached and computed in `O(|selection| log |selection|)`
    /// via `photoIndexByID`/`mapPhotoIndexByID` rather than scanning every loaded photo per render.
    var selectedPhotos: [Photo] {
        // Touch observed properties in O(1) so SwiftUI registers exact observation dependencies.
        let currentSelection = selection
        guard !currentSelection.isEmpty else { return [] }
        let currentSource = source
        let currentPhotos = photos
        let currentMapPhotos = mapPhotos
        let currentUngeo = ungeotaggedMapPhotos

        if let cached = cachedSelectedPhotos {
            return cached
        }

        let resolved: [Photo]
        if currentSource == .places {
            let fromMap = resolveSelection(currentSelection, in: currentMapPhotos, indexMap: mapPhotoIndexByID)
            if !fromMap.isEmpty {
                resolved = fromMap
            } else {
                resolved = currentUngeo.filter { currentSelection.contains($0.id) }
            }
        } else {
            let fromGrid = resolveSelection(currentSelection, in: currentPhotos, indexMap: photoIndexByID)
            if !fromGrid.isEmpty {
                resolved = fromGrid
            } else {
                let fromMap = resolveSelection(currentSelection, in: currentMapPhotos, indexMap: mapPhotoIndexByID)
                if !fromMap.isEmpty {
                    resolved = fromMap
                } else {
                    resolved = currentUngeo.filter { currentSelection.contains($0.id) }
                }
            }
        }

        cachedSelectedPhotos = resolved
        return resolved
    }

    private func resolveSelection(
        _ ids: Set<String>,
        in list: [Photo],
        indexMap: [String: Int]
    ) -> [Photo] {
        guard !list.isEmpty else { return [] }
        if ids.count < list.count / 4 {
            var matchedIndices: [Int] = []
            matchedIndices.reserveCapacity(ids.count)
            for id in ids {
                if let idx = indexMap[id], list.indices.contains(idx), list[idx].id == id {
                    matchedIndices.append(idx)
                }
            }
            guard !matchedIndices.isEmpty else { return [] }
            if matchedIndices.count > 1 {
                matchedIndices.sort()
            }
            return matchedIndices.map { list[$0] }
        }
        return list.filter { ids.contains($0.id) }
    }

    var singleSelectedPhoto: Photo? {
        guard selection.count == 1, let id = selection.first else { return nil }
        if source == .places {
            if let mapIdx = mapPhotoIndexByID[id],
               mapPhotos.indices.contains(mapIdx),
               mapPhotos[mapIdx].id == id {
                return mapPhotos[mapIdx]
            }
            if let ungeoHit = ungeotaggedMapPhotos.first(where: { $0.id == id }) { return ungeoHit }
        }
        if let idx = photoIndex(for: id) { return photos[idx] }
        if let mapIdx = mapPhotoIndexByID[id],
           mapPhotos.indices.contains(mapIdx),
           mapPhotos[mapIdx].id == id {
            return mapPhotos[mapIdx]
        }
        return ungeotaggedMapPhotos.first(where: { $0.id == id })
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
        let owner = !photo.ownerID.isEmpty ? photo.ownerID : (token?.userID ?? "")
        if !owner.isEmpty {
            return URLValidator.buildFlickrPhotoWebURL(owner: owner, photoID: photo.id)
        }
        return photo.webURL(fallbackOwner: nil)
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
        banner = Banner(
            kind: .failure,
            message: HardenedSession.redactSensitiveText(error.localizedDescription)
        )
    }

    /// Wraps a unit of work with overlapping-run status accounting, uniform redacted error
    /// reporting, and task registration so `signOut()` cancels in-flight mutations cleanly.
    func run(_ label: String, _ work: @MainActor @escaping () async throws -> Void) async {
        let runID = activity.beginRun(label: label)
        let taskID = UUID()
        let task = Task<Void, Never> {
            do {
                try await work()
            } catch {
                self.report(error)
            }
        }
        trackedMutationTasks[taskID] = task
        defer {
            trackedMutationTasks.removeValue(forKey: taskID)
            activity.endRun(id: runID)
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Credentials

    /// Reads the keychain off the main thread, coalescing overlapping boot reads and preserving
    /// any Keychain error so failed reads never cause later saves to wipe stored secrets.
    func loadCredentials() async {
        if let existing = credentialLoadTask {
            await existing.value
            return
        }

        let task = Task<Void, Never> {
            let result = await Task.detached(priority: .userInitiated) {
                CredentialStore.loadChecked()
            }.value

            if let loadError = result.loadError {
                self.credentialLoadError = loadError
                self.isLoadingCredentials = false
                let reason = KeychainError(status: loadError).localizedDescription
                self.report(
                    "Could not read credentials from Keychain (\(reason)). Credential saving is disabled until Keychain access succeeds.",
                    kind: .failure
                )
                return
            }

            let loaded = result.credentials
            self.credentialLoadError = nil
            self.stored = loaded
            self.app = loaded.app
            self.token = loaded.token
            self.permission = loaded.permission
            self.anthropicKey = loaded.anthropicKey
            self.geminiKey = loaded.geminiKey
            self.googleOAuthClientID = loaded.googleOAuthClientID
            self.googleOAuthClientSecret = loaded.googleOAuthClientSecret
            self.googleOAuthToken = loaded.googleOAuthToken
            self.isLoadingCredentials = false
            self.loadSavedSmartViews(forUserID: loaded.token?.userID)
        }

        credentialLoadTask = task
        await task.value
        if credentialLoadTask == task {
            credentialLoadTask = nil
        }
    }

    private func buildCredentialsSnapshot() throws -> StoredCredentials {
        guard !isLoadingCredentials else { throw FlickrError.notConfigured }
        if let credentialLoadError {
            throw KeychainError(status: credentialLoadError)
        }
        var next = stored
        next.apiKey = app.key
        next.apiSecret = app.secret
        next.anthropicKey = anthropicKey
        next.geminiKey = geminiKey
        next.googleOAuthClientID = googleOAuthClientID
        next.googleOAuthClientSecret = googleOAuthClientSecret
        next.googleOAuthToken = googleOAuthToken
        if let token {
            next.adopt(token: token, permission: permission)
        } else {
            next.clearToken()
        }
        stored = next
        return next
    }

    /// Persists the consolidated Keychain blob off `@MainActor`, serialized across consecutive writes.
    private func persistAsync() async throws {
        let snapshot = try buildCredentialsSnapshot()
        let previous = keychainSaveTask
        let writeTask = Task<Void, Error> {
            if let previous { await previous.value }
            try await Task.detached(priority: .userInitiated) {
                try CredentialStore.save(snapshot)
            }.value
        }
        keychainSaveTask = Task { _ = try? await writeTask.value }
        try await writeTask.value
    }

    private func enqueuePersist(
        onSuccess: (@MainActor () -> Void)? = nil
    ) {
        let snapshot: StoredCredentials
        do {
            snapshot = try buildCredentialsSnapshot()
        } catch {
            report(error)
            return
        }
        let previous = keychainSaveTask
        keychainSaveTask = Task {
            if let previous { await previous.value }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try CredentialStore.save(snapshot)
                }.value
                onSuccess?()
            } catch {
                self.report(error)
            }
        }
    }

    func adoptGoogleOAuthToken(_ token: GoogleOAuthToken, silent: Bool = false) {
        googleOAuthToken = token
        enqueuePersist {
            guard !silent else { return }
            let label = token.email.isEmpty ? "Google Cloud OAuth" : token.email
            self.report("Connected Google Gemini as \(label).", kind: .success)
        }
    }

    func signOutGoogle() {
        googleRefreshTask?.cancel()
        googleRefreshTask = nil
        googleOAuthToken = nil
        enqueuePersist {
            self.report("Signed out of Google OAuth.")
        }
    }

    func saveCredentials() {
        flushVisionSettingsPersistence()
        enqueuePersist {
            self.report("Saved.", kind: .success)
        }
    }

    func signOut() {
        let signedOutUserID = token?.userID
        tearDownAccount()

        // Scrub persisted Smart View queries for this account.
        if let signedOutUserID, !signedOutUserID.isEmpty {
            UserDefaults.standard.removeObject(forKey: SavedSmartView.defaultsKey(forUserID: signedOutUserID))
        }
        UserDefaults.standard.removeObject(forKey: SavedSmartView.legacyDefaultsKey)

        enqueuePersist {
            self.report("Signed out of Flickr.")
        }
    }

    /// Stops all work for the current account and clears its data from memory, SQLite, and disk caches.
    private func tearDownAccount() {
        // Clear auth state immediately so any tear-down callbacks (e.g. VisionQueue.stop())
        // see `isConnected == false` and skip touching SQLite/stats during cleanup.
        token = nil
        permission = .read
        transfers.stopAll()

        // Cancel every in-flight mutation, write-through SQLite task, sync, refresh, and background job.
        let previousTracked = Array(trackedMutationTasks.values)
        for task in previousTracked { task.cancel() }
        trackedMutationTasks.removeAll()
        pendingQueueSQLiteWritesByPhotoID.removeAll()

        let previousSync = syncTask
        let previousVisionWrite = activeVisionWriteTask
        let previousCleanup = signOutCleanupTask

        googleRefreshTask?.cancel(); googleRefreshTask = nil
        visionSettingsSaveTask?.cancel(); visionSettingsSaveTask = nil
        visionBatchFlushTask?.cancel(); visionBatchFlushTask = nil
        activeVisionWriteTask?.cancel(); activeVisionWriteTask = nil
        indexStatsThrottleTask?.cancel(); indexStatsThrottleTask = nil
        photoLoadTask?.cancel(); photoLoadTask = nil
        exifLoadTask?.cancel(); exifLoadTask = nil
        activeExifPhotoID = nil
        searchDebounceTask?.cancel(); searchDebounceTask = nil
        syncTask?.cancel(); syncTask = nil
        isFullSyncRunning = false
        syncStatus.cancelSync()
        geocodeTask?.cancel(); geocodeTask = nil
        singlePlaceTask?.cancel(); singlePlaceTask = nil
        duplicateScanTask?.cancel(); duplicateScanTask = nil
        duplicateScanGeneration += 1
        isVisualDuplicateScanRunning = false
        deferredDuplicateScan = nil

        pendingVisionPersistence.removeAll()
        visionQueue.clearAll()

        lightboxPhotoID = nil
        lightboxPhotoContext = nil
        lightboxComparePhotoID = nil
        mapFocusPhotoID = nil
        searchText = ""
        filter = PhotoFilter()
        source = .photostream
        lastLibrarySource = .photostream

        photos = []
        photoIndexByID = [:]
        mapPhotos = []
        mapPhotoIndexByID = [:]
        ungeotaggedMapPhotos = []
        placeCounts = []
        duplicateGroups = []
        dismissedDuplicateGroupIDs = []
        duplicateAlbumMemberships = [:]
        activity.resetWorkspaceActivities()
        selectedPhotoPlace = nil
        albums = []
        selection = []
        cachedSelectedPhotos = nil
        availableTags = []
        tagCounts = []
        dismissedTagVariantGroupIDs = []
        exifEntries = []
        isLoadingExif = false
        selectedPhotoAlbums = []
        visionResults = [:]
        photoLoadError = nil
        page = 1
        totalPages = 1
        totalPhotos = 0
        lastSearchDurationMs = nil
        indexStats = IndexStats()

        // Clear account-scoped Smart Views in memory only.
        isSuppressingSmartViewPersist = true
        savedSmartViews = []
        isSuppressingSmartViewPersist = false

        // Drain canceled background tasks before wiping SQLite, EXIF, and thumbnail disk caches
        // so a late task cannot re-populate cleared storage and subsequent sign-ins await completion.
        let cleanup = Task {
            if let previousCleanup { await previousCleanup.value }
            if let previousSync { await previousSync.value }
            if let previousVisionWrite { await previousVisionWrite.value }
            for task in previousTracked { await task.value }
            try? await self.libraryIndex.clear()
            await self.exifCache.clear()
            await ImageStore.shared.clearDisk()
        }
        signOutCleanupTask = cleanup
    }

    func adopt(token: FlickrAccessToken, permission: FlickrPermission) {
        let previousUserID = self.token?.userID
        if let previousUserID, previousUserID != token.userID {
            // Switching accounts without signing out first: the old account's AI queue would
            // otherwise keep sending its private photos to the provider.
            tearDownAccount()
        }
        self.token = token
        self.permission = permission
        if previousUserID != token.userID {
            loadSavedSmartViews(forUserID: token.userID)
        }
        enqueuePersist {
            self.report("Connected as \(token.username.isEmpty ? token.userID : token.username).", kind: .success)
        }
    }

    // MARK: - Boot & Local Index Sync

    /// Cold-start entry point: renders immediately from SQLite if indexed, then syncs in the background.
    func refreshAll() async {
        guard client != nil else { return }
        await waitForPendingSignOutCleanup()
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

    /// - Parameter preservingPosition: reloads as many photos as are already shown and keeps the
    ///   selection, so a background sync does not throw the user back to the top of the grid.
    private func hydrateFromLocalIndex(preservingPosition: Bool = false) async {
        if let cachedAlbums = try? await libraryIndex.loadAlbums() {
            albums = cachedAlbums
        }
        if let counts = try? await libraryIndex.tagCounts() {
            tagCounts = counts
            availableTags = counts.map(\.tag)
        }
        if let savedVision = try? await libraryIndex.loadVisionResults() {
            // Memory is at least as fresh as SQLite: recent results wait up to two seconds to be written.
            visionResults = savedVision.merging(visionResults.filter { $0.value.analysis != nil }) { _, recent in recent }
        }
        if let places = try? await libraryIndex.placeCounts() {
            placeCounts = places
        }
        if preservingPosition, !source.isWorkspace, isLocalIndexReady {
            await loadPhotosLocally(reset: true, minimumCount: photos.count)
        } else {
            await loadPhotos(reset: true)
        }
    }

    func startIndexSync(forceFull: Bool = false) {
        guard let client else { return }
        // This sync replaces the running one. If that was a rebuild, this has to be one too, or a
        // refresh or an upload would quietly end the rebuild early.
        let forceFull = forceFull || isFullSyncRunning
        isFullSyncRunning = forceFull
        let previousSync = syncTask
        previousSync?.cancel()
        let generation = syncStatus.beginSync(
            label: forceFull ? "Indexing library…" : "Checking for updates…"
        )

        syncTask = Task {
            defer {
                if self.syncStatus.syncGeneration == generation { self.isFullSyncRunning = false }
                self.syncStatus.endSync(generation: generation)
            }
            await self.waitForPendingSignOutCleanup()
            if let previousSync { await previousSync.value }
            guard !Task.isCancelled, self.syncStatus.syncGeneration == generation else { return }

            let wasIndexReady = self.isLocalIndexReady
            do {
                let stats = try await LibrarySyncer.sync(
                    client: client,
                    index: self.libraryIndex,
                    exifCache: self.exifCache,
                    forceFull: forceFull
                ) {
                    // First page of 500 photos just landed — render immediately!
                    let updatedStats = try? await self.libraryIndex.stats()
                    let loadedAlbums = try? await self.libraryIndex.loadAlbums()
                    await MainActor.run {
                        guard self.syncStatus.syncGeneration == generation else { return }
                        if let updatedStats { self.indexStats = updatedStats }
                        if let loadedAlbums { self.albums = loadedAlbums }
                        // During a rebuild the grid is already showing the existing index.
                        if !wasIndexReady { self.schedulePhotoLoad(reset: true) }
                    }
                } onProgress: { progress in
                    Task { @MainActor in
                        self.syncStatus.updateProgress(
                            generation: generation,
                            label: progress.label,
                            fraction: progress.fraction
                        )
                    }
                }

                guard !Task.isCancelled, self.syncStatus.syncGeneration == generation else { return }
                self.indexStats = stats
                if stats.lastSyncHadChanges || !wasIndexReady {
                    await self.hydrateFromLocalIndex(preservingPosition: wasIndexReady)
                }
                if forceFull {
                    self.report("Indexed \(stats.photoCount.formatted()) photo\(stats.photoCount == 1 ? "" : "s") and \(stats.albumCount) album\(stats.albumCount == 1 ? "" : "s").", kind: .success)
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.syncStatus.syncGeneration == generation else { return }
                self.report(error)
                // If full sync failed before indexing anything, fall back to live Flickr loading.
                if !self.isLocalIndexReady {
                    async let photosTask: Void = self.loadPhotos(reset: true)
                    async let albumsTask: Void = self.loadAlbums()
                    async let tagsTask: Void = self.loadTags()
                    _ = await (photosTask, albumsTask, tagsTask)
                }
            }
        }
    }

    /// Refetches every photo and album, then prunes what is gone. It deliberately does not clear the
    /// index first: EXIF, AI analyses, and visual fingerprints live there too, and recreating them
    /// takes hours of rate-limited calls or paid requests.
    func rebuildIndex() {
        startIndexSync(forceFull: true)
    }

    func refreshIndexStats() async {
        guard isConnected else {
            indexStats = IndexStats()
            return
        }
        if let stats = try? await libraryIndex.stats() {
            guard isConnected else { return }
            indexStats = stats
        }
    }

    private func scheduleThrottledIndexStatsRefresh() {
        guard indexStatsThrottleTask == nil else { return }
        let elapsed = CFAbsoluteTimeGetCurrent() - lastIndexStatsRefreshTime
        if elapsed >= 2.0 {
            lastIndexStatsRefreshTime = CFAbsoluteTimeGetCurrent()
            indexStatsThrottleTask = Task {
                defer { self.indexStatsThrottleTask = nil }
                await self.refreshIndexStats()
                self.lastIndexStatsRefreshTime = CFAbsoluteTimeGetCurrent()
            }
        } else {
            let waitMs = max(50, Int(((2.0 - elapsed) * 1000).rounded()))
            indexStatsThrottleTask = Task {
                defer { self.indexStatsThrottleTask = nil }
                try? await Task.sleep(for: .milliseconds(waitMs))
                guard !Task.isCancelled else { return }
                await self.refreshIndexStats()
                self.lastIndexStatsRefreshTime = CFAbsoluteTimeGetCurrent()
            }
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
        releaseWorkspaceMemory(except: newSource)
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
                limit: .max,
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

    /// Applies field-level updates from `VisionQueue` into in-memory collections (via O(1) lookup)
    /// and writes only the changed columns to SQLite instead of a full-row `upsertPhotos`.
    func applyPhotoUpdateFromQueue(
        _ updated: Photo,
        changedMeta: Bool = true,
        changedTags: Bool = true
    ) {
        guard isConnected, changedMeta || changedTags else { return }

        applyInMemoryBatch([updated.id: updated]) { photo, src in
            if changedMeta {
                photo.title = src.title
                photo.description = src.description
            }
            if changedTags {
                photo.tags = src.tags
            }
        }

        let photoID = updated.id
        let title = updated.title
        let description = updated.description
        let tags = updated.tags
        let index = libraryIndex
        let previousWrite = pendingQueueSQLiteWritesByPhotoID[photoID]?.task
        let writeID = UUID()
        let writeTask = trackMutationTask {
            defer {
                if self.pendingQueueSQLiteWritesByPhotoID[photoID]?.id == writeID {
                    self.pendingQueueSQLiteWritesByPhotoID.removeValue(forKey: photoID)
                }
            }
            if let previousWrite { await previousWrite.value }
            guard !Task.isCancelled, self.isConnected else { return }
            if changedMeta {
                try? await index.updatePhotoMeta(photoID: photoID, title: title, description: description)
            }
            if changedTags {
                try? await index.updatePhotoTags(photoID: photoID, tags: tags)
            }
        }
        pendingQueueSQLiteWritesByPhotoID[photoID] = (id: writeID, task: writeTask)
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
        releaseWorkspaceMemory(except: .aiQueue)
    }

    /// Fetches newly uploaded Flickr photos by ID, indexes them into SQLite, enqueues them
    /// in the AI Vision queue with a per-item auto-apply override (never mutating global queue toggles).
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

        // The upload sheet's choice covers these photos either way, so the queue's own switches don't apply.
        let applies = autoTagAndDescribe && canWrite
        let override = VisionAutoApplyOptions(
            applyTitle: false,
            fillEmptyDescription: applies,
            mergeTags: applies
        )
        // Starting would also run whatever else is waiting, possibly on a paid provider.
        let queue = visionQueue
        let hasOtherWork = queue.isRunning || queue.queuedCount > 0
        queue.enqueue(fetched, existingResults: visionResults, autoApplyOverride: override)
        source = .aiQueue
        releaseWorkspaceMemory(except: .aiQueue)
        if fetched.count < photoIDs.count {
            let missing = photoIDs.count - fetched.count
            report("\(missing) uploaded photo\(missing == 1 ? "" : "s") couldn't be added to the AI queue yet. Add \(missing == 1 ? "it" : "them") from your library later.", kind: .info)
        }
        if autoStart && canRunVision {
            if !hasOtherWork {
                queue.start(using: self)
            } else if !queue.isRunning || queue.isPaused {
                queue.setActionStatus(
                    "Added your uploads. The queue has other photos waiting, so start it when you're ready.",
                    isError: false
                )
            }
        }
    }

    // MARK: - Places Map Workspace

    func loadGeotaggedPhotos(filter mapFilter: PhotoFilter = PhotoFilter()) async {
        isLoadingMapPhotos = true
        defer { isLoadingMapPhotos = false }

        if isLocalIndexReady {
            if let results = try? await libraryIndex.geotaggedPhotos(filter: mapFilter) {
                // A newer filter replaced this load; don't let its results land last.
                guard !Task.isCancelled else { return }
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
        guard !activity.isGeocodingPlaces, isLocalIndexReady else { return }
        geocodeTask?.cancel()
        activity.isGeocodingPlaces = true
        activity.setGeocodeProgressThrottled(0, label: "Scanning geotagged photos…", force: true)

        geocodeTask = Task {
            defer {
                self.activity.isGeocodingPlaces = false
                self.activity.geocodeStatusLabel = nil
                self.activity.geocodeProgress = nil
                self.geocodeTask = nil
            }

            guard let pending = try? await self.libraryIndex.photosNeedingReverseGeocode(limit: 10_000),
                  !pending.isEmpty else {
                self.report("All geotagged photos already have place names.", kind: .success)
                await self.refreshPlaceCounts()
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
            var resolvedCellsSinceRefresh = 0

            for (index, cell) in orderedCells.enumerated() {
                if Task.isCancelled { break }
                self.activity.setGeocodeProgressThrottled(
                    Double(index) / Double(max(1, totalCells)),
                    label: "Resolving area \(index + 1) of \(totalCells)…",
                    force: index == 0
                )

                if let info = await self.placeGeocoder.reverseGeocode(latitude: cell.lat, longitude: cell.lon) {
                    guard !Task.isCancelled else { break }
                    var updates: [String: PlaceInfo] = [:]
                    updates.reserveCapacity(cell.photoIDs.count)
                    for id in cell.photoIDs { updates[id] = info }
                    try? await self.libraryIndex.updatePlaces(updates)
                    resolvedPhotos += cell.photoIDs.count
                    resolvedCellsSinceRefresh += 1
                    if resolvedCellsSinceRefresh >= 5 {
                        resolvedCellsSinceRefresh = 0
                        await self.refreshPlaceCounts()
                        self.scheduleThrottledIndexStatsRefresh()
                    }
                }
            }

            if !Task.isCancelled {
                self.activity.setGeocodeProgressThrottled(1.0, force: true)
                await self.refreshPlaceCounts()
                await self.refreshIndexStats()
                if resolvedPhotos > 0 {
                    self.report("Resolved place names for \(resolvedPhotos.formatted()) photo\(resolvedPhotos == 1 ? "" : "s").", kind: .success)
                } else {
                    self.report("Couldn't resolve place names right now (check network or try again shortly).", kind: .info)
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
        if mapPhotoIndexByID[photo.id] == nil {
            mapPhotos.append(photo)
        }
        selection = [photo.id]
        mapFocusPhotoID = photo.id
        mapFocusRequestID = UUID()
        source = .places
        releaseWorkspaceMemory(except: .places)
    }

    // MARK: - Duplicate & Burst Finder

    /// Runs an instant metadata + cached-embedding duplicate/burst scan, and optionally extracts
    /// missing Apple Vision `VNFeaturePrintObservation` embeddings on-device with live progress.
    func startDuplicateScan(
        in targetPhotos: [Photo],
        runVisualExtraction: Bool,
        options: DuplicateFinder.Options
    ) {
        if !runVisualExtraction, isVisualDuplicateScanRunning {
            // A visual scan can take hours. Reopening the workspace or changing the sensitivity
            // must not throw it away; re-cluster with the new settings once it ends.
            deferredDuplicateScan = (targetPhotos, options)
            return
        }

        duplicateScanTask?.cancel()
        duplicateScanGeneration += 1
        let generation = duplicateScanGeneration
        isVisualDuplicateScanRunning = runVisualExtraction
        deferredDuplicateScan = nil
        activity.isScanningDuplicates = true
        activity.setDuplicateScanProgressThrottled(
            nil,
            label: runVisualExtraction
                ? "Preparing visual similarity scan…"
                : "Scanning \(targetPhotos.count.formatted()) photos…",
            force: true
        )

        duplicateScanTask = Task {
            defer {
                // A newer scan owns this state once it has started.
                if self.duplicateScanGeneration == generation {
                    self.activity.isScanningDuplicates = false
                    self.activity.duplicateScanLabel = nil
                    self.activity.duplicateScanProgress = nil
                    self.duplicateScanTask = nil
                    self.isVisualDuplicateScanRunning = false
                    if let next = self.deferredDuplicateScan {
                        self.startDuplicateScan(in: next.photos, runVisualExtraction: false, options: next.options)
                    }
                }
            }

            let targetIDs = await Task.detached(priority: .userInitiated) {
                Set(targetPhotos.map(\.id))
            }.value
            let albumCounts = (try? await self.libraryIndex.photoAlbumCounts()) ?? [:]
            var embeddings = (try? await self.libraryIndex.loadEmbeddings(for: targetIDs)) ?? [:]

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
            await self.adoptDuplicateGroups(initialGroups)

            // Phase 2: Optional on-device Apple Vision feature-print extraction for missing photos
            if runVisualExtraction {
                let missing = targetPhotos.filter { embeddings[$0.id] == nil }
                if !missing.isEmpty {
                    var pendingSave: [String: VisualFeatureExtractor.Embedding] = [:]
                    let total = missing.count
                    self.activity.setDuplicateScanProgressThrottled(
                        0,
                        label: "Analyzing visual fingerprints (0/\(total.formatted()))…",
                        force: true
                    )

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
                        guard !Task.isCancelled else { return }
                        self.activity.setDuplicateScanProgressThrottled(
                            Double(done) / Double(max(1, totalCount)),
                            label: "Analyzing visual fingerprints (\(done.formatted())/\(totalCount.formatted()))…",
                            force: done == totalCount
                        )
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

                    // Stop keeps what was extracted so far; signing out or a newer scan does not.
                    guard self.duplicateScanGeneration == generation, self.isConnected else { return }
                    if !pendingSave.isEmpty {
                        try? await self.libraryIndex.saveEmbeddings(pendingSave)
                    }
                    await self.refreshIndexStats()
                    guard self.deferredDuplicateScan == nil else { return }

                    // Re-cluster using all extracted embeddings (even if stopped early)
                    self.activity.duplicateScanLabel = "Clustering visual matches…"
                    let finalEmbeddings = embeddings
                    let finalGroups = await Task.detached(priority: .userInitiated) {
                        DuplicateFinder.findGroups(
                            photos: targetPhotos,
                            embeddings: finalEmbeddings,
                            albumCounts: albumCounts,
                            options: options
                        )
                    }.value
                    guard self.duplicateScanGeneration == generation, self.isConnected else { return }
                    await self.adoptDuplicateGroups(finalGroups)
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

        // Single batched SQLite lookup across all photo IDs in the detected groups (no N+1 loop).
        let allIDs = Set(filtered.flatMap { $0.photos.map(\.id) })
        if allIDs.isEmpty {
            duplicateAlbumMemberships = [:]
        } else {
            duplicateAlbumMemberships = (try? await libraryIndex.albumsContaining(photoIDs: allIDs)) ?? [:]
        }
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

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run(actionLabel) {
            var currentKeeper = self.inMemoryPhoto(for: keeper.id) ?? keeper

            // 1. Merge tags from removed copies into the keeper (serialized & authoritative)
            if mergeTags && self.canWrite {
                var extraTags: [String] = []
                for other in others {
                    // Read tags live: the copy may be deleted next, and only Flickr has their raw spelling.
                    do {
                        extraTags.append(contentsOf: try await client.photo(for: other.id).tags)
                    } catch let FlickrError.api(code, _) where code == 1 {
                        continue // Already deleted on Flickr, so it has no tags left to keep.
                    }
                }
                let collectedExtraTags = extraTags
                let keeperSnapshot = currentKeeper
                let mergedTags: [String]? = try await coordinator.serialized(for: keeper.id) {
                    let authoritativeKeeper = await self.resolveAuthoritativePhotoOffMain(
                        for: keeper.id,
                        client: client,
                        fallback: keeperSnapshot
                    )
                    guard let merged = BulkMetadata.updatedTags(
                        existing: authoritativeKeeper.tags,
                        adding: collectedExtraTags,
                        removing: []
                    ) else { return nil }
                    try await client.addTags(photoID: keeper.id, tags: collectedExtraTags)
                    try? await index.updatePhotoTags(photoID: keeper.id, tags: merged)
                    return merged
                }
                if let mergedTags {
                    currentKeeper.tags = mergedTags
                    self.applyInMemoryBatch([keeper.id: mergedTags]) { photo, nextTags in
                        photo.tags = nextTags
                    }
                }
            }

            guard !Task.isCancelled else { return }

            // 2. Copy album memberships from removed copies onto the keeper (batched lookup)
            if mergeAlbums && self.canWrite {
                let lookupIDs = Set([currentKeeper.id] + others.map(\.id))
                let memberships = (try? await index.albumsContaining(photoIDs: lookupIDs)) ?? [:]
                let keeperAlbumIDs = Set((memberships[currentKeeper.id] ?? []).map(\.id))
                var albumsToJoin: [Album] = []
                var seenAlbumIDs = keeperAlbumIDs
                for other in others {
                    let otherAlbums = memberships[other.id]
                        ?? self.duplicateAlbumMemberships[other.id]
                        ?? []
                    for album in otherAlbums where seenAlbumIDs.insert(album.id).inserted {
                        albumsToJoin.append(album)
                    }
                }
                for album in albumsToJoin {
                    try Task.checkCancellation()
                    do {
                        try await client.addPhoto(currentKeeper.id, toAlbum: album.id)
                        try? await index.addPhoto(currentKeeper.id, toAlbum: album.id)
                    } catch let FlickrError.api(code, _) where code == 3 {
                        try? await index.addPhoto(currentKeeper.id, toAlbum: album.id)
                    }
                }
                if !albumsToJoin.isEmpty {
                    await self.loadAlbums()
                }
            }

            guard !Task.isCancelled else { return }

            // 3. Delete or flag the non-keeper duplicates
            if deleteOthers {
                // The keeper may have been deleted on flickr.com since the last sync. Deleting the
                // others would then destroy the last copy.
                do {
                    _ = try await client.info(for: keeper.id)
                } catch is CancellationError {
                    return
                } catch {
                    let reason = HardenedSession.redactSensitiveText(error.localizedDescription)
                    self.report(
                        "Nothing was deleted: couldn\u{2019}t confirm that the photo you\u{2019}re keeping is still on Flickr. \(reason)",
                        kind: .failure
                    )
                    return
                }
                var deletedIDs: [String] = []
                var failed = 0
                for (i, photo) in others.enumerated() {
                    if Task.isCancelled { break }
                    self.activity.setProgressThrottled(Double(i) / Double(others.count), force: i == 0)
                    do {
                        try await coordinator.serialized(for: photo.id) {
                            try await client.delete(photoID: photo.id)
                        }
                        deletedIDs.append(photo.id)
                    } catch is CancellationError {
                        break
                    } catch {
                        failed += 1
                    }
                }
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(1.0, force: true)

                if !deletedIDs.isEmpty {
                    let deletedSet = Set(deletedIDs)
                    self.purgeDeletedPhotosFromMemory(deletedSet)
                    try? await index.deletePhotos(deletedIDs)
                    await self.refreshIndexStats()
                    await self.refreshLocalTagCounts()
                }
                self.duplicateGroups.removeAll { $0.id == group.id }
                if failed == 0 {
                    self.report("Kept \u{201C}\(currentKeeper.title.isEmpty ? "Untitled" : currentKeeper.title)\u{201D} and deleted \(deletedIDs.count) duplicate\(deletedIDs.count == 1 ? "" : "s").", kind: .success)
                } else {
                    self.report("Deleted \(deletedIDs.count); \(failed) failed.", kind: .failure)
                }
            } else if let flagTag, !flagTag.isEmpty {
                var flagged = 0
                var failed = 0
                var pendingUIUpdates: [String: [String]] = [:]
                var lastUIFlush = CFAbsoluteTimeGetCurrent()

                for (i, photo) in others.enumerated() {
                    if Task.isCancelled { break }
                    self.activity.setProgressThrottled(Double(i) / Double(others.count), force: i == 0)
                    do {
                        let appliedTags: [String]? = try await coordinator.serialized(for: photo.id) {
                            let authoritative = await self.resolveAuthoritativePhotoOffMain(
                                for: photo.id,
                                client: client,
                                fallback: photo
                            )
                            guard let nextTags = BulkMetadata.updatedTags(
                                existing: authoritative.tags,
                                adding: [flagTag],
                                removing: []
                            ) else { return nil }
                            try await client.addTags(photoID: photo.id, tags: [flagTag])
                            try? await index.updatePhotoTags(photoID: photo.id, tags: nextTags)
                            return nextTags
                        }
                        if let appliedTags {
                            pendingUIUpdates[photo.id] = appliedTags
                            let now = CFAbsoluteTimeGetCurrent()
                            if now - lastUIFlush >= Self.uiBatchFlushInterval {
                                self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
                                pendingUIUpdates.removeAll(keepingCapacity: true)
                                lastUIFlush = now
                            }
                        }
                        flagged += 1
                    } catch is CancellationError {
                        break
                    } catch {
                        failed += 1
                    }
                }
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(1.0, force: true)
                if !pendingUIUpdates.isEmpty {
                    self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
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
                if !source.isWorkspace {
                    selection = []
                    schedulePhotoLoad(reset: true)
                }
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

    private func loadPhotosLocally(reset: Bool, minimumCount: Int = 0) async {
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
                limit: reset ? max(Self.localPageSize, minimumCount) : Self.localPageSize,
                offset: offset
            )
            guard !Task.isCancelled, generation == photoLoadGeneration else { return }

            if reset {
                photos = result.photos
                if minimumCount > 0 {
                    // Never leave photos selected that bulk actions can no longer see.
                    let remaining = selection.filter { photoIndexByID[$0] != nil }
                    if remaining.count != selection.count { selection = remaining }
                }
            } else {
                let fresh = result.photos.filter { photoIndexByID[$0.id] == nil }
                if !fresh.isEmpty {
                    photos.append(contentsOf: fresh)
                }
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
            photoLoadError = HardenedSession.redactSensitiveText(error.localizedDescription)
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
                let fresh = result.photos.filter { photoIndexByID[$0.id] == nil }
                if !fresh.isEmpty {
                    photos.append(contentsOf: fresh)
                }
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
                photoLoadError = HardenedSession.redactSensitiveText(error.localizedDescription)
            }
            report(error)
        }
    }

    func prefetchAdjacentPreviews(around photoID: String) {
        guard let index = photoIndex(for: photoID) else { return }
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
        releaseWorkspaceMemory(except: source)
    }

    /// Preloads full-size (`.large`) neighbors while browsing inside the Lightbox so
    /// stepping left/right feels instantaneous.
    func prefetchLightboxNeighbors(around photoID: String) {
        let pool = lightboxPhotos
        let index: Int?
        if lightboxPhotoContext == nil && source != .places {
            index = photoIndex(for: photoID)
        } else {
            index = pool.firstIndex(where: { $0.id == photoID })
        }
        guard let index else { return }
        let neighbors = [index - 1, index + 1, index + 2]
            .filter { pool.indices.contains($0) }
            .compactMap { pool[$0].url(size: .large) ?? pool[$0].url(size: .medium) }
        ImageStore.shared.prefetch(urls: neighbors, maxPixelSize: 2048)
    }

    /// Loads every photo in the current view from the local SQLite index
    /// so Analytics covers the entire view without requiring manual scrolling.
    func allPhotosInCurrentView() async -> [Photo] {
        guard isLocalIndexReady else { return photos }
        let effectiveFilter = effectiveFilter(for: source, base: filter)
        if let result = try? await libraryIndex.search(
            scope: source.indexScope,
            filter: effectiveFilter,
            limit: .max,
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
            releaseWorkspaceMemory(except: source)
        }
        searchDebounceTask?.cancel()
        searchText = token
        filter.text = token
        applyFilter()
    }

    func filterByTag(_ tag: String) {
        if source.isWorkspace {
            source = lastLibrarySource
            releaseWorkspaceMemory(except: source)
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
        releaseWorkspaceMemory(except: .photostream)
        applyFilter()
    }

    // MARK: - Global Tag Manager Actions

    func photosWithAnyTag(_ tags: [String], limit: Int = .max) async -> [Photo] {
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

        guard isLocalIndexComplete else {
            report("Tags can be changed library-wide once indexing finishes.", kind: .info)
            return
        }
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

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("\(verb) (\(plan.count) photo\(plan.count == 1 ? "" : "s"))…") {
            var updatedCount = 0
            var failed = 0
            var pendingUIUpdates: [String: [String]] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (String, [String]?, Bool) in
                do {
                    let applied: [String]? = try await coordinator.serialized(for: item.photo.id) {
                        let authoritative = await self.resolveAuthoritativePhotoOffMain(
                            for: item.photo.id,
                            client: client,
                            fallback: item.photo
                        )
                        guard let nextTags = TagTaxonomy.planMerge(
                            sourceTags: sources,
                            into: trimmedCanonical,
                            photos: [authoritative]
                        ).first?.newTags else { return nil }
                        try await client.updateTags(
                            photoID: item.photo.id,
                            adding: [trimmedCanonical],
                            removing: sources
                        )
                        try? await index.updatePhotoTags(photoID: item.photo.id, tags: nextTags)
                        return nextTags
                    }
                    return (item.photo.id, applied, true)
                } catch {
                    return (item.photo.id, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    if let newTags = outcome.1 {
                        updatedCount += 1
                        pendingUIUpdates[outcome.0] = newTags
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                            self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
                            pendingUIUpdates.removeAll(keepingCapacity: true)
                            lastUIFlush = now
                        }
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
            }
            if updatedCount > 0 {
                await self.refreshLocalTagCounts()
            }

            if failed == 0 {
                let doneVerb = isSingleRename
                    ? "Renamed \u{201C}\(sources[0])\u{201D} to \u{201C}\(trimmedCanonical)\u{201D}"
                    : "Merged \(sources.count) tags into \u{201C}\(trimmedCanonical)\u{201D}"
                self.report("\(doneVerb) across \(updatedCount) photo\(updatedCount == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Updated \(updatedCount) photos; \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Deletes one or more tags globally across every photo carrying them.
    func globalDeleteTags(_ tags: [String]) async {
        guard let client, canWrite, !tags.isEmpty else { return }

        guard isLocalIndexComplete else {
            report("Tags can be changed library-wide once indexing finishes.", kind: .info)
            return
        }
        let affected = await photosWithAnyTag(tags)
        let plan = TagTaxonomy.planDelete(tags: tags, photos: affected)
        guard !plan.isEmpty else {
            report("No photos carry the selected tag\(tags.count == 1 ? "" : "s").")
            return
        }

        let label = tags.count == 1 ? "\u{201C}\(tags[0])\u{201D}" : "\(tags.count) tags"
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Deleting \(label) from \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var failed = 0
            var pendingUIUpdates: [String: [String]] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (String, [String]?, Bool) in
                do {
                    let applied: [String]? = try await coordinator.serialized(for: item.photo.id) {
                        let authoritative = await self.resolveAuthoritativePhotoOffMain(
                            for: item.photo.id,
                            client: client,
                            fallback: item.photo
                        )
                        guard let nextTags = TagTaxonomy.planDelete(
                            tags: tags,
                            photos: [authoritative]
                        ).first?.newTags else { return nil }
                        try await client.updateTags(photoID: item.photo.id, adding: [], removing: tags)
                        try? await index.updatePhotoTags(photoID: item.photo.id, tags: nextTags)
                        return nextTags
                    }
                    return (item.photo.id, applied, true)
                } catch {
                    return (item.photo.id, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    if let newTags = outcome.1 {
                        updatedCount += 1
                        pendingUIUpdates[outcome.0] = newTags
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                            self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
                            pendingUIUpdates.removeAll(keepingCapacity: true)
                            lastUIFlush = now
                        }
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
            }
            if updatedCount > 0 {
                await self.refreshLocalTagCounts()
            }

            if failed == 0 {
                self.report("Deleted \(label) from \(updatedCount) photo\(updatedCount == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Updated \(updatedCount) photos; \(failed) failed.", kind: .failure)
            }
        }
    }

    func applyFilter() {
        guard !source.isWorkspace else { return }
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
        let photoID = photo.id

        // Avoid cancelling a duplicate in-flight EXIF load for the exact same photo.
        if activeExifPhotoID == photoID, let existing = exifLoadTask {
            await existing.value
            return
        }

        exifLoadTask?.cancel()
        exifLoadGeneration += 1
        let generation = exifLoadGeneration
        activeExifPhotoID = photoID
        isLoadingExif = true

        let task = Task {
            defer {
                if self.exifLoadGeneration == generation {
                    self.isLoadingExif = false
                    self.activeExifPhotoID = nil
                }
            }

            if self.isLocalIndexReady,
               let memberAlbums = try? await self.libraryIndex.albumsContaining(photoID: photoID) {
                if !Task.isCancelled && self.exifLoadGeneration == generation {
                    self.selectedPhotoAlbums = memberAlbums
                }
            } else if !Task.isCancelled && self.exifLoadGeneration == generation {
                self.selectedPhotoAlbums = []
            }

            if let cached = await self.exifCache.cached(photoID) {
                guard !Task.isCancelled && self.exifLoadGeneration == generation else { return }
                self.exifEntries = cached
                return
            }

            do {
                let entries = try await client.exif(for: photoID)
                guard !Task.isCancelled && self.exifLoadGeneration == generation else { return }
                // SQLite-backed ExifCache persists raw EXIF + updates `photos` EXIF columns & FTS5 atomically.
                await self.exifCache.store(entries, for: photoID)
                self.exifEntries = entries
            } catch is CancellationError {
                return
            } catch let FlickrError.api(code, _) where code == 1 || code == 2 {
                guard !Task.isCancelled && self.exifLoadGeneration == generation else { return }
                await self.exifCache.store([], for: photoID)
                self.exifEntries = []
            } catch {
                guard !Task.isCancelled && self.exifLoadGeneration == generation else { return }
                self.exifEntries = []
            }
        }

        exifLoadTask = task
        await task.value
    }

    /// Persists an AI Vision result in memory immediately, buffers SQLite persistence in batches
    /// (flushing every 20 items or 2 seconds), and throttles `refreshIndexStats()` to ≤ 0.5 Hz.
    ///
    /// A failed re-analysis never replaces an earlier successful one.
    func recordVisionResult(_ result: VisionResult) {
        if result.analysis == nil, visionResults[result.photo.id]?.analysis != nil { return }
        visionResults[result.photo.id] = result
        guard result.analysis != nil else { return }

        pendingVisionPersistence[result.photo.id] = result

        if pendingVisionPersistence.count >= Self.visionBatchFlushThreshold {
            visionBatchFlushTask?.cancel()
            visionBatchFlushTask = nil
            enqueuePendingVisionBatchWrite(refreshStatsImmediately: false)
        } else if visionBatchFlushTask == nil {
            visionBatchFlushTask = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self.visionBatchFlushTask = nil
                self.enqueuePendingVisionBatchWrite(refreshStatsImmediately: false)
            }
        }
    }

    /// Flushes any buffered SQLite AI Vision results and refreshes `indexStats` immediately.
    func flushPendingVisionPersistence() async {
        visionBatchFlushTask?.cancel()
        visionBatchFlushTask = nil
        indexStatsThrottleTask?.cancel()
        indexStatsThrottleTask = nil

        guard isConnected else {
            pendingVisionPersistence.removeAll()
            return
        }

        if let previousWrite = activeVisionWriteTask {
            await previousWrite.value
        }
        guard isConnected else { return }
        // Save even if the caller was canceled: these results may have cost money.
        await saveVisionBatch(drainPendingVisionPersistence())
        guard !Task.isCancelled, isConnected else { return }
        await refreshIndexStats()
        lastIndexStatsRefreshTime = CFAbsoluteTimeGetCurrent()
    }

    /// Saves analyses to the index. If that fails, keeps them for the next attempt and says so once.
    private func saveVisionBatch(_ batch: [VisionResult]) async {
        guard !batch.isEmpty else { return }
        do {
            try await libraryIndex.saveVisionResults(batch)
            hasReportedVisionSaveFailure = false
        } catch is CancellationError {
            return
        } catch {
            guard isConnected else { return }
            for result in batch where pendingVisionPersistence[result.photo.id] == nil {
                pendingVisionPersistence[result.photo.id] = result
            }
            guard !hasReportedVisionSaveFailure else { return }
            hasReportedVisionSaveFailure = true
            report("AI results couldn't be saved on this Mac: \(error.localizedDescription)", kind: .failure)
        }
    }

    private func drainPendingVisionPersistence() -> [VisionResult] {
        guard !pendingVisionPersistence.isEmpty else { return [] }
        let batch = Array(pendingVisionPersistence.values)
        pendingVisionPersistence.removeAll(keepingCapacity: true)
        return batch
    }

    private func enqueuePendingVisionBatchWrite(refreshStatsImmediately: Bool) {
        let batch = drainPendingVisionPersistence()
        guard !batch.isEmpty else { return }
        let previousWrite = activeVisionWriteTask
        let writeTask = trackMutationTask {
            if let previousWrite { await previousWrite.value }
            guard !Task.isCancelled else { return }
            await self.saveVisionBatch(batch)
            guard !Task.isCancelled else { return }
            if refreshStatsImmediately {
                await self.refreshIndexStats()
                self.lastIndexStatsRefreshTime = CFAbsoluteTimeGetCurrent()
            } else {
                self.scheduleThrottledIndexStatsRefresh()
            }
        }
        activeVisionWriteTask = writeTask
    }

    // MARK: - In-Memory Batch Mutators & Cleanup Helpers

    /// Applies a batch of in-memory photo mutations across `photos`, `mapPhotos`,
    /// `ungeotaggedMapPhotos`, `lightboxPhotoContext`, `visionQueue.items`, and `duplicateGroups`
    /// in one CoW pass per collection using O(1) index lookups.
    private func applyInMemoryBatch<Value>(
        _ updatesByID: [String: Value],
        mutate: (inout Photo, Value) -> Void
    ) {
        guard !updatesByID.isEmpty else { return }

        if !photos.isEmpty {
            var touchedPhotos = false
            var nextPhotos = photos
            for (id, value) in updatesByID {
                if let idx = photoIndex(for: id), nextPhotos.indices.contains(idx) {
                    mutate(&nextPhotos[idx], value)
                    touchedPhotos = true
                }
            }
            if touchedPhotos {
                isUpdatingPhotoElementsInPlace = true
                photos = nextPhotos
                isUpdatingPhotoElementsInPlace = false
            }
        }

        if !mapPhotos.isEmpty {
            var touchedMap = false
            var nextMap = mapPhotos
            for (id, value) in updatesByID {
                if let idx = mapPhotoIndexByID[id],
                   nextMap.indices.contains(idx),
                   nextMap[idx].id == id {
                    mutate(&nextMap[idx], value)
                    touchedMap = true
                }
            }
            if touchedMap {
                isUpdatingMapElementsInPlace = true
                mapPhotos = nextMap
                isUpdatingMapElementsInPlace = false
            }
        }

        if !ungeotaggedMapPhotos.isEmpty {
            var touchedUngeo = false
            var nextUngeo = ungeotaggedMapPhotos
            for idx in nextUngeo.indices {
                if let value = updatesByID[nextUngeo[idx].id] {
                    mutate(&nextUngeo[idx], value)
                    touchedUngeo = true
                }
            }
            if touchedUngeo {
                ungeotaggedMapPhotos = nextUngeo
            }
        }

        if var ctx = lightboxPhotoContext {
            var touchedCtx = false
            for idx in ctx.indices {
                if let value = updatesByID[ctx[idx].id] {
                    mutate(&ctx[idx], value)
                    touchedCtx = true
                }
            }
            if touchedCtx {
                lightboxPhotoContext = ctx
            }
        }

        if !visionQueue.items.isEmpty {
            for idx in visionQueue.items.indices {
                if let value = updatesByID[visionQueue.items[idx].id] {
                    mutate(&visionQueue.items[idx].photo, value)
                }
            }
        }

        if !duplicateGroups.isEmpty {
            var touchedDups = false
            var nextGroups = duplicateGroups
            for gIdx in nextGroups.indices {
                for pIdx in nextGroups[gIdx].photos.indices {
                    if let value = updatesByID[nextGroups[gIdx].photos[pIdx].id] {
                        mutate(&nextGroups[gIdx].photos[pIdx], value)
                        touchedDups = true
                    }
                }
            }
            if touchedDups {
                duplicateGroups = nextGroups
            }
        }

        if updatesByID.keys.contains(where: { selection.contains($0) }) {
            cachedSelectedPhotos = nil
        }
    }

    private func applyLocationsInMemoryBatch(_ updatedPhotos: [Photo]) {
        guard !updatedPhotos.isEmpty else { return }
        var byID: [String: Photo] = [:]
        byID.reserveCapacity(updatedPhotos.count)
        for photo in updatedPhotos {
            byID[photo.id] = photo
        }

        // Update coordinates on existing grid / lightbox / queue / duplicate snapshots in one pass.
        if !photos.isEmpty {
            var touchedPhotos = false
            var nextPhotos = photos
            for (id, updated) in byID {
                if let idx = photoIndex(for: id), nextPhotos.indices.contains(idx) {
                    nextPhotos[idx].latitude = updated.latitude
                    nextPhotos[idx].longitude = updated.longitude
                    touchedPhotos = true
                }
            }
            if touchedPhotos {
                isUpdatingPhotoElementsInPlace = true
                photos = nextPhotos
                isUpdatingPhotoElementsInPlace = false
            }
        }

        if var ctx = lightboxPhotoContext {
            var touchedCtx = false
            for idx in ctx.indices {
                if let updated = byID[ctx[idx].id] {
                    ctx[idx].latitude = updated.latitude
                    ctx[idx].longitude = updated.longitude
                    touchedCtx = true
                }
            }
            if touchedCtx {
                lightboxPhotoContext = ctx
            }
        }

        if !visionQueue.items.isEmpty {
            for idx in visionQueue.items.indices {
                if let updated = byID[visionQueue.items[idx].id] {
                    visionQueue.items[idx].photo.latitude = updated.latitude
                    visionQueue.items[idx].photo.longitude = updated.longitude
                }
            }
        }

        // Move photos cleanly between `mapPhotos` and `ungeotaggedMapPhotos`.
        let geotaggedIDs = Set(updatedPhotos.filter(\.hasLocation).map(\.id))
        let removedGeoIDs = Set(updatedPhotos.filter { !$0.hasLocation }.map(\.id))

        if !geotaggedIDs.isEmpty || !removedGeoIDs.isEmpty {
            var nextMap = mapPhotos
            if !removedGeoIDs.isEmpty {
                nextMap.removeAll { removedGeoIDs.contains($0.id) }
            }
            var existingMapIndex: [String: Int] = [:]
            existingMapIndex.reserveCapacity(nextMap.count)
            for (i, p) in nextMap.enumerated() { existingMapIndex[p.id] = i }

            var newMapEntries: [Photo] = []
            for photo in updatedPhotos where photo.hasLocation {
                if let idx = existingMapIndex[photo.id] {
                    nextMap[idx].latitude = photo.latitude
                    nextMap[idx].longitude = photo.longitude
                } else {
                    newMapEntries.append(photo)
                }
            }
            if !newMapEntries.isEmpty {
                nextMap.insert(contentsOf: newMapEntries, at: 0)
            }
            mapPhotos = nextMap

            var nextUngeo = ungeotaggedMapPhotos
            if !geotaggedIDs.isEmpty {
                nextUngeo.removeAll { geotaggedIDs.contains($0.id) }
            }
            if !removedGeoIDs.isEmpty {
                let existingUngeo = Set(nextUngeo.map(\.id))
                let toInsert = updatedPhotos.filter { !$0.hasLocation && !existingUngeo.contains($0.id) }
                if !toInsert.isEmpty {
                    nextUngeo.insert(contentsOf: toInsert, at: 0)
                }
            }
            ungeotaggedMapPhotos = nextUngeo
        }

        if byID.keys.contains(where: { selection.contains($0) }) {
            cachedSelectedPhotos = nil
        }
    }

    private func purgeDeletedPhotosFromMemory(_ deletedSet: Set<String>) {
        guard !deletedSet.isEmpty else { return }

        if !photos.isEmpty {
            photos.removeAll { deletedSet.contains($0.id) }
        }
        if !mapPhotos.isEmpty {
            mapPhotos.removeAll { deletedSet.contains($0.id) }
        }
        if !ungeotaggedMapPhotos.isEmpty {
            ungeotaggedMapPhotos.removeAll { deletedSet.contains($0.id) }
        }
        if !duplicateGroups.isEmpty {
            duplicateGroups = duplicateGroups.compactMap { remaining in
                var updated = remaining
                updated.photos.removeAll { deletedSet.contains($0.id) }
                return updated.photos.count >= 2 ? updated : nil
            }
        }
        for id in deletedSet {
            duplicateAlbumMemberships.removeValue(forKey: id)
            visionResults.removeValue(forKey: id)
            pendingVisionPersistence.removeValue(forKey: id)
        }
        if var ctx = lightboxPhotoContext {
            ctx.removeAll { deletedSet.contains($0.id) }
            lightboxPhotoContext = ctx.isEmpty ? nil : ctx
        }
        if let lbID = lightboxPhotoID, deletedSet.contains(lbID) {
            lightboxPhotoID = nil
        }
        if let cmpID = lightboxComparePhotoID, deletedSet.contains(cmpID) {
            lightboxComparePhotoID = nil
        }
        if let focusID = mapFocusPhotoID, deletedSet.contains(focusID) {
            mapFocusPhotoID = nil
        }
        selection.subtract(deletedSet)
        visionQueue.removeItems(ids: deletedSet)
        totalPhotos = max(0, totalPhotos - deletedSet.count)
    }

    // MARK: - Mutations (Serialized & Field-Level Write-Through)

    func updateLocalPhoto(_ id: String, _ transform: (inout Photo) -> Void) {
        var updated: Photo?
        if let index = photoIndex(for: id) {
            var next = photos
            transform(&next[index])
            updated = next[index]
            isUpdatingPhotoElementsInPlace = true
            photos = next
            isUpdatingPhotoElementsInPlace = false
        }
        if let mapIndex = mapPhotoIndexByID[id],
           mapPhotos.indices.contains(mapIndex),
           mapPhotos[mapIndex].id == id {
            var next = mapPhotos
            transform(&next[mapIndex])
            if updated == nil { updated = next[mapIndex] }
            isUpdatingMapElementsInPlace = true
            mapPhotos = next
            isUpdatingMapElementsInPlace = false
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
        if selection.contains(id) {
            cachedSelectedPhotos = nil
        }
        if let updated {
            let index = libraryIndex
            trackMutationTask {
                guard !Task.isCancelled else { return }
                try? await index.upsertPhotos([updated])
            }
        }
    }

    private func refreshLocalTagCounts() async {
        if let counts = try? await libraryIndex.tagCounts() {
            tagCounts = counts
            availableTags = counts.map(\.tag)
        }
    }

    func saveMetadataAndTags(
        photoID: String,
        title: String?,
        description: String?,
        tags: [String]?
    ) async {
        guard let client, canWrite else { return }
        guard title != nil || description != nil || tags != nil else { return }
        let coordinator = mutationCoordinator
        let index = libraryIndex
        let knownPhoto = inMemoryPhoto(for: photoID)
        let fallbackPhoto = knownPhoto ?? Photo(id: photoID)

        await run("Saving…") {
            let appliedMeta: (String, String)? = try await coordinator.serialized(for: photoID) {
                var resolvedMeta: (String, String)?
                if title != nil || description != nil {
                    let finalTitle: String
                    let finalDescription: String
                    if let title, let description {
                        finalTitle = title
                        finalDescription = description
                    } else {
                        let authoritative = try await self.resolvePhotoForMetaWrite(
                            for: photoID,
                            client: client,
                            fallback: fallbackPhoto
                        )
                        finalTitle = title ?? authoritative.title
                        finalDescription = description ?? authoritative.description
                    }
                    try await client.setMeta(photoID: photoID, title: finalTitle, description: finalDescription)
                    try? await index.updatePhotoMeta(photoID: photoID, title: finalTitle, description: finalDescription)
                    resolvedMeta = (finalTitle, finalDescription)
                }
                if let tags {
                    if let known = try? await index.photo(id: photoID) ?? knownPhoto {
                        // Send only what changed; see `updateTags` for why the full list is unsafe.
                        let before = Set(known.tags.map { $0.lowercased() })
                        let after = Set(tags.map { $0.lowercased() })
                        try await client.updateTags(
                            photoID: photoID,
                            adding: tags.filter { !before.contains($0.lowercased()) },
                            removing: known.tags.filter { !after.contains($0.lowercased()) }
                        )
                    } else {
                        try await client.setTags(photoID: photoID, tags: tags)
                    }
                    try? await index.updatePhotoTags(photoID: photoID, tags: tags)
                }
                return resolvedMeta
            }

            guard !Task.isCancelled else { return }
            if let appliedMeta {
                self.applyInMemoryBatch([photoID: appliedMeta]) { photo, meta in
                    photo.title = meta.0
                    photo.description = meta.1
                }
            }
            if let tags {
                self.applyInMemoryBatch([photoID: tags]) { $0.tags = $1 }
                await self.refreshLocalTagCounts()
            }
            self.report("Saved.", kind: .success)
        }
    }

    func setVisibility(photoID: String, visibility: PhotoVisibility) async {
        guard let client, canWrite else { return }
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Updating visibility…") {
            try await coordinator.serialized(for: photoID) {
                try await client.setPerms(
                    photoID: photoID,
                    isPublic: visibility.isPublic,
                    isFriend: visibility.isFriend,
                    isFamily: visibility.isFamily
                )
                try? await index.updatePhotoVisibility(
                    photoID: photoID,
                    isPublic: visibility.isPublic,
                    isFriend: visibility.isFriend,
                    isFamily: visibility.isFamily
                )
            }
            guard !Task.isCancelled else { return }
            self.applyInMemoryBatch([photoID: visibility]) { photo, vis in
                photo.isPublic = vis.isPublic
                photo.isFriend = vis.isFriend
                photo.isFamily = vis.isFamily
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
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Setting license on \(toUpdate.count) photo\(toUpdate.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var failed = 0
            var pendingUIUpdates: [String: String] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(toUpdate, maxConcurrent: 3) { photo -> (String, Bool) in
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.setLicense(photoID: photo.id, license: license)
                        try? await index.updatePhotoLicense(photoID: photo.id, license: license.rawValue)
                    }
                    return (photo.id, true)
                } catch {
                    return (photo.id, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.1 {
                    updatedCount += 1
                    pendingUIUpdates[outcome.0] = license.rawValue
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyInMemoryBatch(pendingUIUpdates) { $0.license = $1 }
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { $0.license = $1 }
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) unchanged)" : ""
                self.report("Set license to \(license.shortLabel) on \(updatedCount) photo\(updatedCount == 1 ? "" : "s")\(extra).", kind: .success)
            } else {
                self.report("Updated license on \(updatedCount); \(failed) failed.", kind: .failure)
            }
        }
    }

    func bulkSetContentType(_ contentType: FlickrContentType, for targets: [Photo]) async {
        guard let client, canWrite, !targets.isEmpty else { return }
        let coordinator = mutationCoordinator

        await run("Setting content type on \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0

            _ = await runConcurrent(targets, maxConcurrent: 3) { photo -> Bool in
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.setContentType(photoID: photo.id, contentType: contentType)
                    }
                    return true
                } catch {
                    return false
                }
            } onResult: { ok, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if ok { succeeded += 1 } else { failed += 1 }
            }

            guard !Task.isCancelled else { return }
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
        let coordinator = mutationCoordinator

        await run("Setting safety level on \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0

            _ = await runConcurrent(targets, maxConcurrent: 3) { photo -> Bool in
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.setSafetyLevel(
                            photoID: photo.id,
                            safetyLevel: safetyLevel,
                            hidden: hidden
                        )
                    }
                    return true
                } catch {
                    return false
                }
            } onResult: { ok, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if ok { succeeded += 1 } else { failed += 1 }
            }

            guard !Task.isCancelled else { return }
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
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Setting visibility on \(toUpdate.count) photo\(toUpdate.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var failed = 0
            var pendingUIUpdates: [String: PhotoVisibility] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(toUpdate, maxConcurrent: 3) { photo -> (String, Bool) in
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.setPerms(
                            photoID: photo.id,
                            isPublic: visibility.isPublic,
                            isFriend: visibility.isFriend,
                            isFamily: visibility.isFamily
                        )
                        try? await index.updatePhotoVisibility(
                            photoID: photo.id,
                            isPublic: visibility.isPublic,
                            isFriend: visibility.isFriend,
                            isFamily: visibility.isFamily
                        )
                    }
                    return (photo.id, true)
                } catch {
                    return (photo.id, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.1 {
                    updatedCount += 1
                    pendingUIUpdates[outcome.0] = visibility
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyInMemoryBatch(pendingUIUpdates) { photo, vis in
                            photo.isPublic = vis.isPublic
                            photo.isFriend = vis.isFriend
                            photo.isFamily = vis.isFamily
                        }
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { photo, vis in
                    photo.isPublic = vis.isPublic
                    photo.isFriend = vis.isFriend
                    photo.isFamily = vis.isFamily
                }
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) unchanged)" : ""
                self.report("Set \(updatedCount) photo\(updatedCount == 1 ? "" : "s") to \(visibility.label)\(extra).", kind: .success)
            } else {
                self.report("Updated \(updatedCount); \(failed) failed.", kind: .failure)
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

        let initialSkipped = targets.count - plan.count
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Updating tags on \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var skippedExtra = 0
            var failed = 0
            var pendingUIUpdates: [String: [String]] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (String, [String]?, Bool) in
                do {
                    let applied: [String]? = try await coordinator.serialized(for: item.photo.id) {
                        let authoritative = await self.resolveAuthoritativePhotoOffMain(
                            for: item.photo.id,
                            client: client,
                            fallback: item.photo
                        )
                        guard let nextTags = BulkMetadata.updatedTags(
                            existing: authoritative.tags,
                            adding: adding,
                            removing: removing
                        ) else { return nil }
                        try await client.updateTags(photoID: item.photo.id, adding: adding, removing: removing)
                        try? await index.updatePhotoTags(photoID: item.photo.id, tags: nextTags)
                        return nextTags
                    }
                    return (item.photo.id, applied, true)
                } catch {
                    return (item.photo.id, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    if let newTags = outcome.1 {
                        updatedCount += 1
                        pendingUIUpdates[outcome.0] = newTags
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                            self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
                            pendingUIUpdates.removeAll(keepingCapacity: true)
                            lastUIFlush = now
                        }
                    } else {
                        skippedExtra += 1
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
            }
            if updatedCount > 0 {
                await self.refreshLocalTagCounts()
            }

            let totalSkipped = initialSkipped + skippedExtra
            if failed == 0 {
                let extra = totalSkipped > 0 ? " (\(totalSkipped) unchanged)" : ""
                self.report("Updated tags on \(updatedCount) photo\(updatedCount == 1 ? "" : "s")\(extra).", kind: .success)
            } else {
                self.report("Updated tags on \(updatedCount); \(failed) failed.", kind: .failure)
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

        let initialSkipped = targets.count - plan.count
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Updating descriptions on \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var skippedExtra = 0
            var failed = 0
            var pendingUIUpdates: [String: (String, String)] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(plan, maxConcurrent: 3) { item -> (String, (String, String)?, Bool) in
                do {
                    let applied: (String, String)? = try await coordinator.serialized(for: item.photo.id) {
                        let authoritative = try await self.resolvePhotoForMetaWrite(
                            for: item.photo.id,
                            client: client,
                            fallback: item.photo
                        )
                        guard let nextDescription = BulkMetadata.updatedDescription(
                            existing: authoritative.description,
                            mode: mode,
                            text: text
                        ) else { return nil }
                        try await client.setMeta(
                            photoID: item.photo.id,
                            title: authoritative.title,
                            description: nextDescription
                        )
                        try? await index.updatePhotoMeta(
                            photoID: item.photo.id,
                            title: authoritative.title,
                            description: nextDescription
                        )
                        return (authoritative.title, nextDescription)
                    }
                    return (item.photo.id, applied, true)
                } catch {
                    return (item.photo.id, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    if let meta = outcome.1 {
                        updatedCount += 1
                        pendingUIUpdates[outcome.0] = meta
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                            self.applyInMemoryBatch(pendingUIUpdates) { photo, pair in
                                photo.title = pair.0
                                photo.description = pair.1
                            }
                            pendingUIUpdates.removeAll(keepingCapacity: true)
                            lastUIFlush = now
                        }
                    } else {
                        skippedExtra += 1
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { photo, pair in
                    photo.title = pair.0
                    photo.description = pair.1
                }
            }

            let totalSkipped = initialSkipped + skippedExtra
            if failed == 0 {
                let extra = totalSkipped > 0 ? " (\(totalSkipped) skipped)" : ""
                self.report("Updated descriptions on \(updatedCount) photo\(updatedCount == 1 ? "" : "s")\(extra).", kind: .success)
            } else {
                self.report("Updated descriptions on \(updatedCount); \(failed) failed.", kind: .failure)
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
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Shifting capture dates (\(shift.summary)) on \(plan.count) photo\(plan.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var failed = 0
            var pendingUIUpdates: [String: Date] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(plan, maxConcurrent: 3) { entry -> (String, Date, Bool) in
                do {
                    try await coordinator.serialized(for: entry.photo.id) {
                        try await client.setDates(
                            photoID: entry.photo.id,
                            dateTaken: entry.newDate,
                            dateTakenGranularity: 0
                        )
                        try? await index.updatePhotoDates(photoID: entry.photo.id, dateTaken: entry.newDate)
                    }
                    return (entry.photo.id, entry.newDate, true)
                } catch {
                    return (entry.photo.id, entry.newDate, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    updatedCount += 1
                    pendingUIUpdates[outcome.0] = outcome.1
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyInMemoryBatch(pendingUIUpdates) { $0.dateTaken = $1 }
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { $0.dateTaken = $1 }
            }

            if failed == 0 {
                let extra = skipped > 0 ? " (\(skipped) without capture date skipped)" : ""
                self.report(
                    "Shifted \(updatedCount) photo\(updatedCount == 1 ? "" : "s") by \(shift.summary)\(extra).",
                    kind: .success
                )
            } else {
                self.report("Shifted \(updatedCount); \(failed) failed.", kind: .failure)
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
        guard NumericGuards.isValidCoordinate(latitude: latitude, longitude: longitude) else {
            report("Invalid GPS coordinates.", kind: .failure)
            return
        }

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Setting location on \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var pendingUIUpdates: [Photo] = []
            var lastUIFlush = CFAbsoluteTimeGetCurrent()
            var failed = 0

            _ = await runConcurrent(targets, maxConcurrent: 3) { photo -> (Photo, Bool) in
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.setLocation(photoID: photo.id, latitude: latitude, longitude: longitude)
                        try? await index.updatePhotoLocation(
                            photoID: photo.id,
                            latitude: latitude,
                            longitude: longitude
                        )
                    }
                    var updated = photo
                    updated.latitude = latitude
                    updated.longitude = longitude
                    return (updated, true)
                } catch {
                    return (photo, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.1 {
                    let updated = outcome.0
                    updatedPhotos.append(updated)
                    pendingUIUpdates.append(updated)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyLocationsInMemoryBatch(pendingUIUpdates)
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyLocationsInMemoryBatch(pendingUIUpdates)
            }

            if !updatedPhotos.isEmpty {
                let resolvedPlace: PlaceInfo?
                if let place, !place.isEmpty {
                    resolvedPlace = place
                    await self.placeGeocoder.seedCache(latitude: latitude, longitude: longitude, info: place)
                } else {
                    resolvedPlace = await self.placeGeocoder.reverseGeocode(latitude: latitude, longitude: longitude)
                }
                if let resolvedPlace, !resolvedPlace.isEmpty {
                    var updates: [String: PlaceInfo] = [:]
                    updates.reserveCapacity(updatedPhotos.count)
                    for p in updatedPhotos { updates[p.id] = resolvedPlace }
                    try? await index.updatePlaces(updates)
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

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Removing location from \(geotagged.count) photo\(geotagged.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var pendingUIUpdates: [Photo] = []
            var lastUIFlush = CFAbsoluteTimeGetCurrent()
            var failed = 0

            _ = await runConcurrent(geotagged, maxConcurrent: 3) { photo -> (Photo, Bool) in
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.removeLocation(photoID: photo.id)
                        try? await index.updatePhotoLocation(
                            photoID: photo.id,
                            latitude: nil,
                            longitude: nil
                        )
                    }
                    var updated = photo
                    updated.latitude = nil
                    updated.longitude = nil
                    return (updated, true)
                } catch {
                    return (photo, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.1 {
                    let updated = outcome.0
                    updatedPhotos.append(updated)
                    pendingUIUpdates.append(updated)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyLocationsInMemoryBatch(pendingUIUpdates)
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyLocationsInMemoryBatch(pendingUIUpdates)
            }

            if !updatedPhotos.isEmpty {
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
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Applying GPX coordinates to \(matches.count) photo\(matches.count == 1 ? "" : "s")…") {
            var updatedPhotos: [Photo] = []
            var pendingUIUpdates: [Photo] = []
            var lastUIFlush = CFAbsoluteTimeGetCurrent()
            var failed = 0

            _ = await runConcurrent(matches, maxConcurrent: 3) { match -> (Photo, Bool) in
                do {
                    try await coordinator.serialized(for: match.photo.id) {
                        try await client.setLocation(
                            photoID: match.photo.id,
                            latitude: match.coordinate.latitude,
                            longitude: match.coordinate.longitude
                        )
                        try? await index.updatePhotoLocation(
                            photoID: match.photo.id,
                            latitude: match.coordinate.latitude,
                            longitude: match.coordinate.longitude
                        )
                    }
                    var updated = match.photo
                    updated.latitude = match.coordinate.latitude
                    updated.longitude = match.coordinate.longitude
                    return (updated, true)
                } catch {
                    return (match.photo, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.1 {
                    let updated = outcome.0
                    updatedPhotos.append(updated)
                    pendingUIUpdates.append(updated)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyLocationsInMemoryBatch(pendingUIUpdates)
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyLocationsInMemoryBatch(pendingUIUpdates)
            }

            if !updatedPhotos.isEmpty {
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

    func applyVisionTitles(from results: [VisionResult]) async {
        guard let client, canWrite else { return }
        let updates = results.compactMap { result -> (photoID: String, photo: Photo, title: String)? in
            guard let title = result.analysis?.suggestedTitle, !title.isEmpty else { return nil }
            return (result.photo.id, result.photo, title)
        }
        guard !updates.isEmpty else { return }

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Applying \(updates.count) title\(updates.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0
            var pendingUIUpdates: [String: (String, String)] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(updates, maxConcurrent: 3) { item -> (String, (String, String)?, Bool) in
                do {
                    let applied: (String, String) = try await coordinator.serialized(for: item.photoID) {
                        // Read the description live from Flickr;
                        // NEVER default a missing description to "" on full-replace `setMeta`.
                        let authoritative = try await self.resolvePhotoForMetaWrite(
                            for: item.photoID,
                            client: client,
                            fallback: item.photo
                        )
                        try await client.setMeta(
                            photoID: item.photoID,
                            title: item.title,
                            description: authoritative.description
                        )
                        try? await index.updatePhotoMeta(
                            photoID: item.photoID,
                            title: item.title,
                            description: authoritative.description
                        )
                        return (item.title, authoritative.description)
                    }
                    return (item.photoID, applied, true)
                } catch {
                    return (item.photoID, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2, let meta = outcome.1 {
                    succeeded += 1
                    pendingUIUpdates[outcome.0] = meta
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                        self.applyInMemoryBatch(pendingUIUpdates) { photo, pair in
                            photo.title = pair.0
                            photo.description = pair.1
                        }
                        pendingUIUpdates.removeAll(keepingCapacity: true)
                        lastUIFlush = now
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { photo, pair in
                    photo.title = pair.0
                    photo.description = pair.1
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
            let live = inMemoryPhoto(for: result.photo.id) ?? result.photo
            if !overwriteExisting && !live.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
            return (live, summary)
        }
        guard !updates.isEmpty else {
            report(overwriteExisting ? "No AI descriptions available to apply." : "All analyzed photos already have descriptions.")
            return
        }

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Applying \(updates.count) description\(updates.count == 1 ? "" : "s")…") {
            var updatedCount = 0
            var failed = 0
            var pendingUIUpdates: [String: (String, String)] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(updates, maxConcurrent: 3) { item -> (String, (String, String)?, Bool) in
                do {
                    let applied: (String, String)? = try await coordinator.serialized(for: item.photo.id) {
                        let authoritative = try await self.resolvePhotoForMetaWrite(
                            for: item.photo.id,
                            client: client,
                            fallback: item.photo
                        )
                        if !overwriteExisting && !authoritative.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return nil
                        }
                        try await client.setMeta(
                            photoID: item.photo.id,
                            title: authoritative.title,
                            description: item.summary
                        )
                        try? await index.updatePhotoMeta(
                            photoID: item.photo.id,
                            title: authoritative.title,
                            description: item.summary
                        )
                        return (authoritative.title, item.summary)
                    }
                    return (item.photo.id, applied, true)
                } catch {
                    return (item.photo.id, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    if let meta = outcome.1 {
                        updatedCount += 1
                        pendingUIUpdates[outcome.0] = meta
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                            self.applyInMemoryBatch(pendingUIUpdates) { photo, pair in
                                photo.title = pair.0
                                photo.description = pair.1
                            }
                            pendingUIUpdates.removeAll(keepingCapacity: true)
                            lastUIFlush = now
                        }
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { photo, pair in
                    photo.title = pair.0
                    photo.description = pair.1
                }
            }

            if failed == 0 {
                self.report("Applied \(updatedCount) AI description\(updatedCount == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Applied \(updatedCount) descriptions; \(failed) failed.", kind: .failure)
            }
        }
    }

    func mergeVisionTags(from results: [VisionResult]) async {
        guard let client, canWrite else { return }
        let updates = results.compactMap { result -> (photoID: String, photo: Photo, suggestedTags: [String])? in
            guard let suggested = result.analysis?.suggestedTags, !suggested.isEmpty else { return nil }
            return (result.photo.id, result.photo, suggested)
        }
        guard !updates.isEmpty else { return }

        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Merging tags for \(updates.count) photo\(updates.count == 1 ? "" : "s")…") {
            var succeeded = 0
            var failed = 0
            var pendingUIUpdates: [String: [String]] = [:]
            var lastUIFlush = CFAbsoluteTimeGetCurrent()

            _ = await runConcurrent(updates, maxConcurrent: 3) { item -> (String, [String]?, Bool) in
                do {
                    let applied: [String]? = try await coordinator.serialized(for: item.photoID) {
                        let authoritative = await self.resolveAuthoritativePhotoOffMain(
                            for: item.photoID,
                            client: client,
                            fallback: item.photo
                        )
                        guard let merged = BulkMetadata.updatedTags(
                            existing: authoritative.tags,
                            adding: item.suggestedTags,
                            removing: []
                        ) else { return nil }
                        try await client.addTags(photoID: item.photoID, tags: item.suggestedTags)
                        try? await index.updatePhotoTags(photoID: item.photoID, tags: merged)
                        return merged
                    }
                    return (item.photoID, applied, true)
                } catch {
                    return (item.photoID, nil, false)
                }
            } onResult: { outcome, done, total in
                guard !Task.isCancelled else { return }
                self.activity.setProgressThrottled(Double(done) / Double(total), force: done == total)
                if outcome.2 {
                    if let nextTags = outcome.1 {
                        succeeded += 1
                        pendingUIUpdates[outcome.0] = nextTags
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastUIFlush >= Self.uiBatchFlushInterval || done == total {
                            self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
                            pendingUIUpdates.removeAll(keepingCapacity: true)
                            lastUIFlush = now
                        }
                    }
                } else {
                    failed += 1
                }
            }

            guard !Task.isCancelled else { return }
            if !pendingUIUpdates.isEmpty {
                self.applyInMemoryBatch(pendingUIUpdates) { $0.tags = $1 }
            }
            if succeeded > 0 {
                await self.refreshLocalTagCounts()
            }

            if failed == 0 {
                if succeeded == 0 {
                    self.report("All suggested tags are already present.", kind: .info)
                } else {
                    self.report("Merged tags for \(succeeded) photo\(succeeded == 1 ? "" : "s").", kind: .success)
                }
            } else {
                self.report("Merged tags for \(succeeded) photos; \(failed) failed.", kind: .failure)
            }
        }
    }

    /// Permanently deletes an explicit immutable snapshot of photos captured before confirmation,
    /// purging all deleted IDs from every in-memory collection, SQLite, and the AI Vision queue.
    func delete(photos targets: [Photo]) async {
        guard let client, canDelete, !targets.isEmpty else { return }
        let coordinator = mutationCoordinator
        let index = libraryIndex

        await run("Deleting \(targets.count) photo\(targets.count == 1 ? "" : "s")…") {
            var deletedIDs: [String] = []
            var failures: [String] = []

            for (i, photo) in targets.enumerated() {
                if Task.isCancelled { break }
                self.activity.setProgressThrottled(Double(i) / Double(targets.count), force: i == 0)
                do {
                    try await coordinator.serialized(for: photo.id) {
                        try await client.delete(photoID: photo.id)
                    }
                    deletedIDs.append(photo.id)
                } catch is CancellationError {
                    break
                } catch {
                    failures.append(photo.title.isEmpty ? photo.id : photo.title)
                }
            }

            guard !Task.isCancelled else { return }
            self.activity.setProgressThrottled(1.0, force: true)

            if !deletedIDs.isEmpty {
                let deletedSet = Set(deletedIDs)
                self.purgeDeletedPhotosFromMemory(deletedSet)
                try? await index.deletePhotos(deletedIDs)
                await self.refreshIndexStats()
                await self.refreshLocalTagCounts()
            }

            if failures.isEmpty {
                self.report("Deleted \(deletedIDs.count) photo\(deletedIDs.count == 1 ? "" : "s").", kind: .success)
            } else {
                self.report("Deleted \(deletedIDs.count); failed on: \(failures.joined(separator: ", "))", kind: .failure)
            }
        }
    }

    func deleteSelected() async {
        await delete(photos: selectedPhotos)
    }

    // MARK: - Drag & Drop Payload

    private static let dragPrefix = "flickrino-photos:"

    static func encodeDragPayload(_ photoIDs: [String]) -> String {
        let sanitized = PhotoDragPayload.sanitizePhotoIDs(photoIDs)
        return "\(dragPrefix)\(PhotoDragPayload.currentSessionNonce.uuidString):\(sanitized.joined(separator: ","))"
    }

    static func decodeDragPayload(_ raw: String) -> [String]? {
        guard raw.hasPrefix(dragPrefix) else { return nil }
        let body = raw.dropFirst(dragPrefix.count)
        guard let colonIdx = body.firstIndex(of: ":") else { return nil }
        let nonceRaw = String(body[..<colonIdx])
        guard let nonce = UUID(uuidString: nonceRaw),
              nonce == PhotoDragPayload.currentSessionNonce else { return nil }

        let idsSlice = body[body.index(after: colonIdx)...]
        let rawIDs = idsSlice.split(separator: ",").map(String.init)
        guard !rawIDs.isEmpty, rawIDs.count <= PhotoDragPayload.maxPhotoCount else { return nil }

        var seen = Set<String>()
        seen.reserveCapacity(rawIDs.count)
        var cleaned: [String] = []
        cleaned.reserveCapacity(rawIDs.count)
        for id in rawIDs {
            guard NumericGuards.isNumericID(id) else { return nil }
            if seen.insert(id).inserted {
                cleaned.append(id)
            }
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    // MARK: - Albums

    func createAlbum(title: String, description: String, from photoIDs: [String]) async {
        guard let client, canWrite, let cover = photoIDs.first else { return }
        await run("Creating album \u{201C}\(title)\u{201D}…") {
            let album = try await client.createAlbum(
                title: title,
                description: description,
                primaryPhotoID: cover
            )
            var addedIDs: [String] = [cover]
            var failedCount = 0

            let rest = Array(photoIDs.dropFirst())
            for (i, photoID) in rest.enumerated() {
                if Task.isCancelled { break }
                self.activity.setProgressThrottled(
                    Double(i + 1) / Double(max(1, photoIDs.count)),
                    force: i == 0 || i + 1 == rest.count
                )
                do {
                    try await client.addPhoto(photoID, toAlbum: album.id)
                    addedIDs.append(photoID)
                } catch let FlickrError.api(code, _) where code == 3 {
                    addedIDs.append(photoID)
                } catch is CancellationError {
                    break
                } catch {
                    failedCount += 1
                }
            }

            guard !Task.isCancelled else { return }
            await self.loadAlbums()
            try? await self.libraryIndex.replaceAlbumMembership(albumID: album.id, photoIDs: addedIDs)
            if self.source == .notInAlbum {
                let filed = Set(addedIDs)
                let beforeCount = self.photos.count
                self.photos.removeAll { filed.contains($0.id) }
                let removedCount = beforeCount - self.photos.count
                self.selection.subtract(filed)
                self.totalPhotos = max(0, self.totalPhotos - max(removedCount, filed.count))
            }
            if failedCount == 0 {
                self.report(
                    "Created \u{201C}\(title)\u{201D} with \(addedIDs.count) photo\(addedIDs.count == 1 ? "" : "s").",
                    kind: .success
                )
            } else {
                self.report(
                    "Created \u{201C}\(title)\u{201D} with \(addedIDs.count) photo\(addedIDs.count == 1 ? "" : "s"); \(failedCount) failed to add.",
                    kind: .failure
                )
            }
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
            for (i, photoID) in photoIDs.enumerated() {
                if Task.isCancelled { break }
                self.activity.setProgressThrottled(
                    Double(i) / Double(photoIDs.count),
                    force: i == 0 || i + 1 == photoIDs.count
                )
                do {
                    try await client.addPhoto(photoID, toAlbum: album.id)
                    try? await self.libraryIndex.addPhoto(photoID, toAlbum: album.id)
                    added += 1
                } catch let FlickrError.api(code, _) where code == 3 {
                    try? await self.libraryIndex.addPhoto(photoID, toAlbum: album.id)
                    alreadyThere += 1
                }
            }
            guard !Task.isCancelled else { return }
            self.activity.setProgressThrottled(1.0, force: true)
            await self.loadAlbums()
            var message = "Added \(added) to \(album.title)."
            if alreadyThere > 0 { message += " \(alreadyThere) already there." }
            self.report(message, kind: .success)
        }
    }

    /// Reorders photos inside the currently viewed album, serialized and gated against active filters
    /// or incomplete album loads so `flickr.photosets.reorderPhotos` can never truncate an album.
    func reorderCurrentAlbum(moving photoIDs: [String], before targetPhotoID: String) async {
        guard let client,
              canWrite,
              !isReorderingAlbum,
              !filter.isActive,
              (isLocalIndexReady || photos.count == totalPhotos),
              case let .album(albumID) = source else { return }

        isReorderingAlbum = true
        defer { isReorderingAlbum = false }

        let visibleIDs = photos.map(\.id)
        let indexedIDs = isLocalIndexReady
            ? ((try? await libraryIndex.photoIDs(inAlbum: albumID)) ?? [])
            : []

        // Verify the user hasn't navigated away while awaiting SQLite.
        guard self.source == .album(albumID) else { return }
        if indexedIDs.isEmpty && photos.count < totalPhotos {
            report("Wait for album indexing to finish before reordering.", kind: .info)
            return
        }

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
            if self.source == .album(albumID) {
                photos = previousPhotos
            }
            report(error)
        }
    }

    /// Brings the index up to date before a backup is planned from it.
    /// Returns false if Flickr couldn't be checked, leaving the index as it was after the last sync.
    func refreshLibraryForBackup() async throws -> Bool {
        // A sync that is already running may have started before the newest photos arrived, and
        // starting another would end it, which for a rebuild means starting over.
        while isSyncingIndex { try await Task.sleep(for: .milliseconds(50)) }
        let lastSync = indexStats.lastIncrementalSync
        startIndexSync()
        while isSyncingIndex { try await Task.sleep(for: .milliseconds(50)) }
        return indexStats.lastIncrementalSync != lastSync
    }

    /// Builds a `BackupExporter` plan for selected photos, a single album, or the entire library.
    /// Throws rather than returning a partial plan, so a backup never looks complete when it is not.
    func buildBackupPlan(
        album: Album? = nil,
        fullLibrary: Bool = false,
        organizeIntoAlbumFolders: Bool = true
    ) async throws -> [BackupPlanItem] {
        let memberships = isLocalIndexComplete ? try await libraryIndex.allAlbumMemberships() : nil
        guard fullLibrary || album != nil else {
            return BackupExporter.buildPlan(
                photos: selectedPhotos,
                albums: albums,
                albumMemberships: memberships ?? [:],
                organizeIntoAlbumFolders: false,
                membershipsAreComplete: memberships != nil
            )
        }

        if let memberships {
            let photos = try await libraryIndex.search(
                scope: fullLibrary ? .all : .album(album?.id ?? ""),
                filter: PhotoFilter(),
                limit: .max,
                includeTotal: false
            ).photos
            if !fullLibrary, let album {
                return Self.albumBackupPlan(
                    album, among: albums, photos: photos, memberships: memberships, organize: organizeIntoAlbumFolders
                )
            }
            return BackupExporter.buildPlan(
                photos: photos,
                albums: albums,
                albumMemberships: memberships,
                organizeIntoAlbumFolders: organizeIntoAlbumFolders
            )
        }

        // The index is still being built, so ask Flickr directly.
        guard let client else { throw FlickrError.notAuthenticated }
        if let album, !fullLibrary {
            let photos = try await Self.allPages { try await client.photos(inAlbum: album.id, page: $0, perPage: 500) }
            return Self.albumBackupPlan(
                album,
                among: organizeIntoAlbumFolders ? try await client.albums() : [],
                photos: photos,
                memberships: nil,
                organize: organizeIntoAlbumFolders
            )
        }
        let photos = try await Self.allPages { try await client.myPhotos(page: $0, perPage: 500) }
        guard organizeIntoAlbumFolders else {
            return BackupExporter.buildPlan(
                photos: photos, organizeIntoAlbumFolders: false, membershipsAreComplete: false
            )
        }
        let liveAlbums = try await client.albums()
        var liveMemberships: [String: [String]] = [:]
        for album in liveAlbums {
            liveMemberships[album.id] = try await client.albumPhotoIDs(inAlbum: album.id)
        }
        return BackupExporter.buildPlan(
            photos: photos,
            albums: liveAlbums,
            albumMemberships: liveMemberships,
            organizeIntoAlbumFolders: true
        )
    }

    /// - Parameters:
    ///   - albums: every album, so the folder gets the same name as in a library backup.
    ///   - memberships: nil if only this album's photos are known.
    private static func albumBackupPlan(
        _ album: Album,
        among albums: [Album],
        photos: [Photo],
        memberships: [String: [String]]?,
        organize: Bool
    ) -> [BackupPlanItem] {
        var known = memberships ?? [:]
        known[album.id] = photos.map(\.id)
        return BackupExporter.buildPlan(
            photos: photos,
            albums: albums.contains { $0.id == album.id } ? albums : albums + [album],
            albumMemberships: known,
            organizeIntoAlbumFolders: organize,
            onlyAlbumID: album.id,
            membershipsAreComplete: memberships != nil
        )
    }

    private static func allPages(_ fetch: (Int) async throws -> PhotoPage) async throws -> [Photo] {
        var photos: [Photo] = []
        var page = 1
        while true {
            try Task.checkCancellation()
            let result = try await fetch(page)
            photos.append(contentsOf: result.photos)
            guard page < result.pages else { return photos }
            guard !result.photos.isEmpty else {
                throw FlickrError.malformedResponse("Flickr returned an incomplete photo list")
            }
            page += 1
        }
    }

    func removeSelectedFromCurrentAlbum() async {
        guard let client, canWrite, !selection.isEmpty, let album = albumForCurrentSource else { return }
        let idSet = selection
        let ids = Array(idSet)
        await run("Removing from \(album.title)…") {
            try await client.removePhotos(ids, fromAlbum: album.id)
            try? await self.libraryIndex.removePhotos(ids, fromAlbum: album.id)
            guard !Task.isCancelled else { return }
            if self.source == .album(album.id) {
                self.photos.removeAll { idSet.contains($0.id) }
                self.totalPhotos = max(0, self.totalPhotos - ids.count)
                self.selection = []
            }
            await self.loadAlbums()
            self.report("Removed \(ids.count) from \(album.title).", kind: .success)
        }
    }

    func renameAlbum(_ album: Album, title: String, description: String) async {
        guard let client, canWrite else { return }
        await run("Renaming album…") {
            try await client.editAlbumMeta(albumID: album.id, title: title, description: description)
            guard !Task.isCancelled else { return }
            await self.loadAlbums()
            self.report("Album updated.", kind: .success)
        }
    }

    func setAlbumCover(_ album: Album, photoID: String) async {
        guard let client, canWrite else { return }
        await run("Setting cover…") {
            try await client.setAlbumCover(albumID: album.id, photoID: photoID)
            guard !Task.isCancelled else { return }
            await self.loadAlbums()
            self.report("Cover updated.", kind: .success)
        }
    }

    func deleteAlbum(_ album: Album) async {
        guard let client, canWrite else { return }
        await run("Deleting album…") {
            try await client.deleteAlbum(album.id)
            guard !Task.isCancelled else { return }
            if case let .album(id) = self.source, id == album.id {
                self.source = .photostream
                self.releaseWorkspaceMemory(except: .photostream)
            }
            await self.loadAlbums()
            await self.loadPhotos(reset: true)
            self.report("Deleted album \u{201C}\(album.title)\u{201D}. The photos are still in your photostream.", kind: .success)
        }
    }
}
