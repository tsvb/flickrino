import FlickrKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    @State private var sheet: ActiveSheet?
    @AppStorage("flickrino.showInspector") private var showInspector = true
    @State private var deleteConfirmation = false
    @State private var pendingDeleteTargets: [Photo] = []

    enum ActiveSheet: Identifiable {
        case connect, upload, download(Album?), newAlbum, addToAlbum
        var id: String {
            switch self {
            case .connect: return "connect"
            case .upload: return "upload"
            case let .download(album): return "download-\(album?.id ?? "default")"
            case .newAlbum: return "newAlbum"
            case .addToAlbum: return "addToAlbum"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                onNewAlbum: { sheet = .newAlbum },
                onBackupAlbum: { album in sheet = .download(album) }
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            RootSubtitleView {
                RootDetailContent(
                    onOpenSettings: { openSettings() },
                    onConnect: { sheet = .connect },
                    onRequestDelete: { requestDeleteSelection() }
                )
            }
            .modifier(RootToolbarModifier(
                showInspector: $showInspector,
                onOpenSheet: { sheet = $0 },
                onRequestDelete: { requestDeleteSelection() }
            ))
            .inspector(isPresented: $showInspector) {
                InspectorView()
                    .fillsAvailableSpace()
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
            }
        }
        .modifier(RootSearchField())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RootBackgroundQueueBar()
        }
        .overlay(alignment: .bottom) { RootBannerOverlay() }
        .overlay { RootBusyOverlay() }
        .overlay { RootLightboxOverlay() }
        .sheet(item: $sheet) { which in
            switch which {
            case .connect: ConnectView()
            case .upload: UploadSheet()
            case let .download(album): DownloadSheet(initialAlbum: album)
            case .newAlbum: NewAlbumSheet()
            case .addToAlbum: AddToAlbumSheet()
            }
        }
        .confirmationDialog(
            "Delete \(pendingDeleteTargets.count) photo\(pendingDeleteTargets.count == 1 ? "" : "s") from Flickr?",
            isPresented: $deleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                let targets = pendingDeleteTargets
                pendingDeleteTargets = []
                guard !targets.isEmpty else { return }
                Task { await model.delete(photos: targets) }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteTargets = []
            }
        } message: {
            Text("This cannot be undone. The photos are removed from Flickr entirely, including from every album.")
        }
        .onChange(of: sheet?.id) { _, id in
            model.isSheetOpen = id != nil
        }
        .task {
            await model.loadCredentials()
            if model.isConnected { await model.refreshAll() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showUpload)) { _ in
            // Replacing an open sheet would cancel what it's doing, such as a backup.
            if model.isConnected, model.canWrite, sheet == nil { sheet = .upload }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showExport)) { _ in
            if model.isConnected, sheet == nil { sheet = .download(nil) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showNewAlbum)) { _ in
            if model.canWrite, model.hasSelection, sheet == nil { sheet = .newAlbum }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAddToAlbum)) { _ in
            if model.canWrite, model.hasSelection, sheet == nil { sheet = .addToAlbum }
        }
        .onReceive(NotificationCenter.default.publisher(for: .deleteSelection)) { _ in
            if sheet == nil { requestDeleteSelection() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAnalyze)) { _ in
            if model.isConnected, sheet == nil {
                model.enqueueSelectionInAIQueue()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshLibrary)) { _ in
            guard model.isConnected else { return }
            model.startIndexSync(forceFull: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleInspector)) { _ in
            showInspector.toggle()
        }
    }

    private func requestDeleteSelection() {
        guard !model.source.isWorkspace, model.canDelete else { return }
        let targets = model.selectedPhotos
        guard !targets.isEmpty else { return }
        pendingDeleteTargets = targets
        deleteConfirmation = true
    }
}

// MARK: - Isolated Detail & Chrome Views

private struct RootDetailContent: View {
    @Environment(AppModel.self) private var model
    let onOpenSettings: () -> Void
    let onConnect: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        Group {
            if model.isLoadingCredentials {
                ProgressView("Unlocking keychain…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.isConfigured {
                welcome(setupPrompt)
            } else if !model.isConnected {
                welcome(connectPrompt)
            } else if model.source == .places {
                PlacesMapView()
            } else if model.source == .duplicates {
                DuplicatesView()
            } else if model.source == .tags {
                TagManagerView()
            } else if model.source == .aiQueue {
                AIQueueView()
            } else if model.source == .analytics {
                AnalyticsView()
            } else {
                PhotoGridView(onRequestDelete: onRequestDelete)
            }
        }
    }

    /// What people see before they connect, with who the app is not from and what it does with their data.
    private func welcome(_ prompt: some View) -> some View {
        prompt
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) { FlickrNotice().padding() }
    }

    private var setupPrompt: some View {
        ContentUnavailableView {
            Label("Add your Flickr API key", systemImage: "key")
        } description: {
            Text("\(AppInfo.name) needs the API key and shared secret from your Flickr app to talk to your account.")
        } actions: {
            Button("Open Settings") { onOpenSettings() }
                .buttonStyle(.borderedProminent)
            Link("Get a key from Flickr", destination: URL(string: "https://www.flickr.com/services/apps/create/")!)
        }
    }

    private var connectPrompt: some View {
        ContentUnavailableView {
            Label("Connect your Flickr account", systemImage: "person.crop.circle.badge.plus")
        } description: {
            Text("Sign in through Flickr so \(AppInfo.name) can see your photos, including private ones.")
        } actions: {
            Button("Connect to Flickr") { onConnect() }
                .buttonStyle(.borderedProminent)
        }
    }
}

/// Isolates `.navigationTitle` and `.navigationSubtitle` observation dependencies so selection,
/// photo count, index stats, and AI Queue counter changes never invalidate `RootView`.
private struct RootSubtitleView<Content: View>: View {
    @Environment(AppModel.self) private var model
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .navigationTitle(model.isConnected ? model.sourceTitle : AppInfo.name)
            .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        guard model.isConnected else { return "" }
        if model.source == .places {
            let count = model.mapPhotos.count
            return count == 0
                ? "Geotagged photos"
                : "\(count.formatted()) geotagged photo\(count == 1 ? "" : "s")"
        }
        if model.source == .duplicates {
            let groups = model.duplicateGroups.count
            return groups == 0
                ? "Visual duplicate & burst finder"
                : "\(groups) group\(groups == 1 ? "" : "s") found"
        }
        if model.source == .tags {
            return "\(model.tagCounts.count.formatted()) unique tag\(model.tagCounts.count == 1 ? "" : "s")"
        }
        if model.source == .aiQueue {
            let q = model.visionQueue
            if q.totalCount == 0 { return model.visionSettings.activeSummaryLabel }
            return "\(q.completedCount.formatted()) of \(q.totalCount.formatted()) processed · \(model.visionSettings.activeSummaryLabel)"
        }
        if model.source == .analytics {
            return "\(model.indexStats.photoCount.formatted()) indexed photos"
        }
        if model.totalPhotos > 0 {
            let shown = model.photos.count
            let suffix = model.selection.isEmpty ? "" : " · \(model.selection.count) selected"
            return "\(shown) of \(model.totalPhotos)\(suffix)"
        }
        return ""
    }
}

/// Isolates toolbar button state reads (`selection`, `source`, permissions) from `RootView`.
private struct RootToolbarModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var showInspector: Bool
    let onOpenSheet: (RootView.ActiveSheet) -> Void
    let onRequestDelete: () -> Void

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup {
                Button {
                    onOpenSheet(.upload)
                } label: {
                    Label("Upload", systemImage: "arrow.up.circle")
                }
                .disabled(!model.isConnected || !model.canWrite)
                .help(model.canWrite ? "Upload photos" : "Reconnect with write access to upload")

                Button {
                    onOpenSheet(.download(nil))
                } label: {
                    Label("Export / Backup", systemImage: "arrow.down.circle")
                }
                .disabled(!model.isConnected)
                .help(!model.hasSelection
                    ? "Back up an album or your entire library"
                    : "Download selected photos or back up an album / full library")

                Button {
                    onOpenSheet(.addToAlbum)
                } label: {
                    Label("Add to Album", systemImage: "rectangle.stack.badge.plus")
                }
                .disabled(!model.hasSelection || !model.canWrite)

                Button {
                    model.enqueueSelectionInAIQueue()
                } label: {
                    Label("AI Queue", systemImage: "sparkles")
                }
                .disabled(!model.isConnected)
                .help(!model.hasSelection ? "Open streaming AI Vision queue" : "Send selected photos to the AI Vision queue")

                Button {
                    model.select(source: .places)
                } label: {
                    Label("Places", systemImage: "map")
                }
                .disabled(!model.isConnected)
                .help("Explore geotagged photos on an interactive map")

                Button {
                    model.select(source: .analytics)
                } label: {
                    Label("Analytics", systemImage: "chart.bar.xaxis")
                }
                .disabled(!model.isConnected)
                .help("Open library analytics")

                Button(role: .destructive) {
                    onRequestDelete()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(model.source.isWorkspace || !model.canDelete || !model.hasSelection)
                .help(deleteHelpText)
            }

            ToolbarItem {
                Button {
                    showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.trailing")
                }
            }
        }
    }

    private var deleteHelpText: String {
        if !model.canDelete {
            return "Reconnect with delete access to remove photos"
        }
        if model.source.isWorkspace {
            return "Switch to a photo grid view to delete selected photos"
        }
        return "Delete the selected photos from Flickr"
    }
}

/// Isolates `.searchable` text binding so typing in the toolbar search field does not
/// re-evaluate `RootView` or the `NavigationSplitView` chrome.
private struct RootSearchField: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .searchable(
                text: $model.searchText,
                placement: .toolbar,
                prompt: model.isLocalIndexReady
                    ? "Search titles, tags, camera:nikon, is:untagged…"
                    : "Search your photos"
            )
            .onChange(of: model.searchText) { model.searchTextChanged() }
            .onSubmit(of: .search) { model.runSearch() }
    }
}

/// Isolates high-frequency `VisionQueue` counter updates from `RootView`.
private struct RootBackgroundQueueBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let queue = model.visionQueue
        if queue.isRunning && model.source != .aiQueue {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("AI Queue: \(queue.completedCount.formatted())/\(queue.totalCount.formatted())")
                    .font(.callout.weight(.medium))
                if let current = queue.currentPhotoTitle {
                    Text("· \(current)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let eta = queue.estimatedRemainingLabel {
                    Text("· \(eta)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(queue.isPaused ? "Resume" : "Pause") {
                    queue.togglePause()
                }
                .controlSize(.small)
                Button("Open Queue") {
                    model.select(source: .aiQueue)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }
}

/// Isolates transient status banners from `RootView`.
private struct RootBannerOverlay: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let banner = model.banner {
            HStack(spacing: 10) {
                Image(systemName: icon(for: banner.kind))
                    .foregroundStyle(tint(for: banner.kind))
                    .accessibilityHidden(true)
                Text(banner.message)
                    .textSelection(.enabled)
                    .lineLimit(5)
                Spacer(minLength: 12)
                Button {
                    model.dismissBanner()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .accessibilityLabel("Dismiss")
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: 620)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
            .shadow(radius: 12, y: 4)
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: banner.id) {
                AccessibilityNotification.Announcement(banner.message).post()
                // Failures stay put until dismissed; the rest fade on their own.
                guard banner.kind != .failure else { return }
                try? await Task.sleep(for: .seconds(4))
                if model.banner?.id == banner.id { model.dismissBanner() }
            }
        }
    }

    private func icon(for kind: Banner.Kind) -> String {
        switch kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        }
    }

    private func tint(for kind: Banner.Kind) -> Color {
        switch kind {
        case .info: return .accentColor
        case .success: return .green
        case .failure: return .orange
        }
    }
}

/// Isolates high-frequency `ActivityProgressStore` progress ticks from `RootView`.
private struct RootBusyOverlay: View {
    @Environment(ActivityProgressStore.self) private var activity

    var body: some View {
        if let message = activity.busyMessage {
            VStack(spacing: 12) {
                if let progress = activity.progress {
                    ProgressView(value: progress).frame(width: 200)
                } else {
                    ProgressView()
                }
                Text(message).font(.callout).multilineTextAlignment(.center)
                if activity.canStop {
                    Button(activity.isStopping ? "Stopping…" : "Stop") { activity.stopRuns() }
                        .disabled(activity.isStopping)
                        .help("Finish the photos already in progress and leave the rest as they are")
                }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 20)
        }
    }
}

/// Isolates Lightbox presentation state from `RootView`.
private struct RootLightboxOverlay: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isPresented = model.lightboxPhotoID != nil
        ZStack {
            if isPresented {
                LightboxView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.14), value: isPresented)
    }
}
