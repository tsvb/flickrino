import FlickrKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    @State private var sheet: ActiveSheet?
    @AppStorage("flickrino.showInspector") private var showInspector = true
    @State private var deleteConfirmation = false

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
        @Bindable var model = model

        NavigationSplitView {
            SidebarView(
                onNewAlbum: { sheet = .newAlbum },
                onBackupAlbum: { album in sheet = .download(album) }
            )
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            Group {
                if model.isLoadingCredentials {
                    ProgressView("Unlocking keychain…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !model.isConfigured {
                    setupPrompt
                } else if !model.isConnected {
                    connectPrompt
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
                    PhotoGridView(onRequestDelete: { deleteConfirmation = true })
                }
            }
            .navigationTitle(model.isConnected ? model.sourceTitle : "Flickrino")
            .navigationSubtitle(subtitle)
            .toolbar { toolbarContent }
            .inspector(isPresented: $showInspector) {
                InspectorView()
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
            }
        }
        .searchable(
            text: $model.searchText,
            placement: .toolbar,
            prompt: model.isLocalIndexReady
                ? "Search titles, tags, camera:nikon, is:untagged…"
                : "Search your photos"
        )
        .onChange(of: model.searchText) { model.searchTextChanged() }
        .onSubmit(of: .search) { model.runSearch() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            backgroundQueueBar
        }
        .overlay(alignment: .bottom) { bannerView }
        .overlay { busyOverlay }
        .overlay {
            if model.lightboxPhotoID != nil {
                LightboxView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.14), value: model.lightboxPhotoID != nil)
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
            "Delete \(model.selection.count) photo\(model.selection.count == 1 ? "" : "s") from Flickr?",
            isPresented: $deleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                Task { await model.deleteSelected() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone. The photos are removed from Flickr entirely, including from every album.")
        }
        .task {
            await model.loadCredentials()
            if model.isConnected { await model.refreshAll() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showUpload)) { _ in
            if model.isConnected && model.canWrite { sheet = .upload }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAnalyze)) { _ in
            if model.isConnected {
                model.enqueueSelectionInAIQueue(autoStart: false)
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

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup {
            Button {
                sheet = .upload
            } label: {
                Label("Upload", systemImage: "arrow.up.circle")
            }
            .disabled(!model.isConnected || !model.canWrite)
            .help(model.canWrite ? "Upload photos" : "Reconnect with write access to upload")

            Button {
                sheet = .download(nil)
            } label: {
                Label("Export / Backup", systemImage: "arrow.down.circle")
            }
            .disabled(!model.isConnected)
            .help(model.selection.isEmpty
                ? "Back up an album or your entire library"
                : "Download selected photos or back up an album / full library")

            Button {
                sheet = .addToAlbum
            } label: {
                Label("Add to Album", systemImage: "rectangle.stack.badge.plus")
            }
            .disabled(model.selection.isEmpty || !model.canWrite)

            Button {
                model.enqueueSelectionInAIQueue(autoStart: false)
            } label: {
                Label("AI Queue", systemImage: "sparkles")
            }
            .disabled(!model.isConnected)
            .help(model.selection.isEmpty ? "Open streaming AI Vision queue" : "Send selected photos to the AI Vision queue")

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
                deleteConfirmation = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(model.selection.isEmpty || !model.canDelete)
            .help(model.canDelete ? "Delete the selected photos from Flickr" : "Reconnect with delete access to remove photos")
        }

        ToolbarItem {
            Button {
                showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
        }
    }

    // MARK: - Empty states

    private var setupPrompt: some View {
        ContentUnavailableView {
            Label("Add your Flickr API key", systemImage: "key")
        } description: {
            Text("Flickrino needs the API key and shared secret from your Flickr app to talk to your account.")
        } actions: {
            Button("Open Settings") { openSettings() }
                .buttonStyle(.borderedProminent)
            Link("Get a key from Flickr", destination: URL(string: "https://www.flickr.com/services/apps/create/")!)
        }
    }

    private var connectPrompt: some View {
        ContentUnavailableView {
            Label("Connect your Flickr account", systemImage: "person.crop.circle.badge.plus")
        } description: {
            Text("Sign in through Flickr so Flickrino can see your photos, including private ones.")
        } actions: {
            Button("Connect to Flickr") { sheet = .connect }
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - Chrome

    @ViewBuilder
    private var backgroundQueueBar: some View {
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

    @ViewBuilder
    private var bannerView: some View {
        if let banner = model.banner {
            HStack(spacing: 10) {
                Image(systemName: icon(for: banner.kind))
                    .foregroundStyle(tint(for: banner.kind))
                Text(banner.message)
                    .textSelection(.enabled)
                    .lineLimit(3)
                Spacer(minLength: 12)
                Button {
                    model.banner = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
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
                // Failures stay put until dismissed; the rest fade on their own.
                guard banner.kind != .failure else { return }
                try? await Task.sleep(for: .seconds(4))
                if model.banner?.id == banner.id { model.banner = nil }
            }
        }
    }

    @ViewBuilder
    private var busyOverlay: some View {
        if let message = model.busyMessage {
            VStack(spacing: 12) {
                if let progress = model.progress {
                    ProgressView(value: progress).frame(width: 200)
                } else {
                    ProgressView()
                }
                Text(message).font(.callout)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 20)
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
