import AVKit
import FlickrKit
import Observation
import SwiftUI

/// Isolated zoom/pan state so 60–120 FPS magnification and drag gestures only
/// invalidate the zoomable image stage (and tiny zoom-level readout), never the
/// surrounding Lightbox chrome, chevrons, or EXIF HUD.
@MainActor
@Observable
private final class LightboxZoomState {
    var scale: CGFloat = 1.0
    @ObservationIgnored var lastScale: CGFloat = 1.0
    var offset: CGSize = .zero
    @ObservationIgnored var lastOffset: CGSize = .zero

    var syncZoom = true
    var rightScale: CGFloat = 1.0
    @ObservationIgnored var rightLastScale: CGFloat = 1.0
    var rightOffset: CGSize = .zero
    @ObservationIgnored var rightLastOffset: CGSize = .zero

    var useOriginal = false

    func reset() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
        rightScale = 1.0
        rightLastScale = 1.0
        rightOffset = .zero
        rightLastOffset = .zero
        useOriginal = false
    }

    func zoomBy(_ factor: CGFloat) {
        withAnimation(.easeOut(duration: 0.15)) {
            scale = min(max(scale * factor, 1.0), 6.0)
            lastScale = scale
            if syncZoom {
                rightScale = scale
                rightLastScale = scale
            }
            if scale <= 1.01 {
                offset = .zero
                lastOffset = .zero
                if syncZoom {
                    rightOffset = .zero
                    rightLastOffset = .zero
                }
            } else if scale > 1.8 {
                useOriginal = true
            }
        }
    }

    func toggleSharpnessZoom() {
        withAnimation(.spring(duration: 0.22)) {
            if scale > 1.05 {
                reset()
            } else {
                scale = 2.5
                lastScale = 2.5
                rightScale = 2.5
                rightLastScale = 2.5
                useOriginal = true
            }
        }
    }

    func toggleDoubleTapZoom() {
        withAnimation(.spring(duration: 0.25)) {
            if scale > 1.05 {
                reset()
            } else {
                scale = 2.2
                lastScale = 2.2
                if scale > 1.8 && !useOriginal {
                    useOriginal = true
                }
            }
        }
    }

    func toggleSyncZoom() {
        syncZoom.toggle()
        if syncZoom {
            rightScale = scale
            rightLastScale = scale
            rightOffset = offset
            rightLastOffset = offset
        }
    }

    func makeMagnificationGesture(independentRight: Bool) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if independentRight {
                    let proposed = self.rightLastScale * value.magnification
                    self.rightScale = min(max(proposed, 1.0), 6.0)
                    if self.rightScale <= 1.01 {
                        self.rightOffset = .zero
                        self.rightLastOffset = .zero
                    }
                } else {
                    let proposed = self.lastScale * value.magnification
                    self.scale = min(max(proposed, 1.0), 6.0)
                    if self.scale <= 1.01 {
                        self.offset = .zero
                        self.lastOffset = .zero
                    }
                }
            }
            .onEnded { _ in
                if independentRight {
                    self.rightLastScale = self.rightScale
                    if self.rightScale > 1.8 && !self.useOriginal { self.useOriginal = true }
                } else {
                    self.lastScale = self.scale
                    if self.scale > 1.8 && !self.useOriginal { self.useOriginal = true }
                }
            }
    }

    func makePanGesture(independentRight: Bool) -> some Gesture {
        DragGesture()
            .onChanged { value in
                if independentRight {
                    guard self.rightScale > 1.01 else { return }
                    self.rightOffset = CGSize(
                        width: self.rightLastOffset.width + value.translation.width,
                        height: self.rightLastOffset.height + value.translation.height
                    )
                } else {
                    guard self.scale > 1.01 else { return }
                    self.offset = CGSize(
                        width: self.lastOffset.width + value.translation.width,
                        height: self.lastOffset.height + value.translation.height
                    )
                }
            }
            .onEnded { _ in
                if independentRight {
                    guard self.rightScale > 1.01 else { return }
                    self.rightLastOffset = self.rightOffset
                } else {
                    guard self.scale > 1.01 else { return }
                    self.lastOffset = self.offset
                }
            }
    }
}

/// Full-window loupe viewer for photos and videos with progressive loading, zoom/pan,
/// AVKit playback, EXIF HUD, and instant arrow-key stepping.
struct LightboxView: View {
    @Environment(AppModel.self) private var model

    @State private var zoom = LightboxZoomState()
    @State private var showHUD = true

    @State private var cachedCurrentIndex: Int?
    @State private var cachedCurrentID: String?
    @State private var cachedCompareIndex: Int?
    @State private var cachedCompareID: String?

    @State private var videoPlayer: AVPlayer?
    @State private var isLoadingVideo = false
    @State private var videoError: String?

    @FocusState private var isFocused: Bool

    private struct IndexRefreshKey: Equatable {
        let photoID: String?
        let comparePhotoID: String?
        let count: Int
        let firstID: String?
        let lastID: String?
    }

    private var activePhotos: [Photo] {
        model.lightboxPhotos
    }

    private var indexRefreshKey: IndexRefreshKey {
        let pool = activePhotos
        return IndexRefreshKey(
            photoID: model.lightboxPhotoID,
            comparePhotoID: model.lightboxComparePhotoID,
            count: pool.count,
            firstID: pool.first?.id,
            lastID: pool.last?.id
        )
    }

    private func lookupIndex(for id: String?, in pool: [Photo]) -> Int? {
        guard let id else { return nil }
        if model.lightboxPhotoContext == nil && model.source != .places {
            return model.photoIndex(for: id)
        }
        return pool.firstIndex(where: { $0.id == id })
    }

    private func resolveCurrentIndex(in pool: [Photo]) -> Int? {
        guard let id = model.lightboxPhotoID else { return nil }
        if cachedCurrentID == id {
            if let idx = cachedCurrentIndex, pool.indices.contains(idx), pool[idx].id == id {
                return idx
            }
            if cachedCurrentIndex == nil {
                return nil
            }
        }
        return lookupIndex(for: id, in: pool)
    }

    private func resolveCompareIndex(in pool: [Photo]) -> Int? {
        guard let id = model.lightboxComparePhotoID else { return nil }
        if cachedCompareID == id {
            if let idx = cachedCompareIndex, pool.indices.contains(idx), pool[idx].id == id {
                return idx
            }
            if cachedCompareIndex == nil {
                return nil
            }
        }
        return lookupIndex(for: id, in: pool)
    }

    var body: some View {
        let pool = activePhotos
        let currentIdx = resolveCurrentIndex(in: pool)
        let currentPhoto = currentIdx.map { pool[$0] }
        let compareIdx = resolveCompareIndex(in: pool)
        let comparePhoto = compareIdx.map { pool[$0] }
        let isCompareActive = comparePhoto != nil && pool.count >= 2
        let canStepBack = (currentIdx ?? 0) > 0
        let canStepFwd = currentIdx.map { $0 + 1 < pool.count } ?? false

        ZStack {
            Color.black.opacity(0.95)
                .ignoresSafeArea()

            if let photo = currentPhoto {
                if let rightPhoto = comparePhoto, isCompareActive {
                    compareStage(
                        left: photo,
                        right: rightPhoto,
                        canStepBackward: canStepBack,
                        canStepForward: canStepFwd,
                        compareIndex: compareIdx,
                        poolCount: pool.count
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                } else {
                    mediaStage(for: photo)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()

                    navigationChevrons(canStepBackward: canStepBack, canStepForward: canStepFwd)
                }

                if showHUD {
                    VStack(spacing: 0) {
                        topBar(
                            for: photo,
                            currentIndex: currentIdx,
                            poolCount: pool.count,
                            isCompareActive: isCompareActive
                        )
                        Spacer()
                        if !isCompareActive {
                            LightboxBottomStrip(photo: photo)
                        }
                    }
                    .transition(.opacity)
                }
            } else {
                VStack(spacing: 14) {
                    Text("This photo isn\u{2019}t in the current view anymore.")
                        .foregroundStyle(.white)
                    Button("Close") { model.closeLightbox() }
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear {
            isFocused = true
        }
        .onDisappear {
            tearDownPlayer()
            ImageStore.shared.cancelPrefetch(scope: .lightbox)
        }
        .onChange(of: indexRefreshKey, initial: true) {
            let latestPool = activePhotos
            let curID = model.lightboxPhotoID
            let cmpID = model.lightboxComparePhotoID
            cachedCurrentID = curID
            cachedCurrentIndex = lookupIndex(for: curID, in: latestPool)
            cachedCompareID = cmpID
            cachedCompareIndex = lookupIndex(for: cmpID, in: latestPool)
        }
        .task(id: model.lightboxPhotoID) {
            zoom.reset()
            tearDownPlayer()
            let latestPool = activePhotos
            guard let index = resolveCurrentIndex(in: latestPool),
                  latestPool.indices.contains(index) else { return }
            let photo = latestPool[index]
            model.selection = [photo.id]
            prefetchLightboxNeighbors(around: index, in: latestPool)

            // Proactively fetch more photos when stepping near the end of loaded grid results.
            if model.lightboxPhotoContext == nil,
               !model.source.isWorkspace,
               index >= max(0, model.photos.count - 12),
               model.page < model.totalPages,
               !model.isLoadingMore,
               !model.isLoadingPhotos {
                model.schedulePhotoLoad(reset: false)
            }

            async let exifTask: Void = model.loadExif(for: photo)
            if photo.media == "video" {
                await loadVideo(for: photo)
            }
            _ = await exifTask
        }
        .onKeyPress(.escape) {
            model.closeLightbox()
            return .handled
        }
        .onKeyPress(.space) {
            let latestPool = activePhotos
            if let idx = resolveCurrentIndex(in: latestPool),
               latestPool.indices.contains(idx),
               latestPool[idx].media == "video",
               let player = videoPlayer {
                if player.timeControlStatus == .playing {
                    player.pause()
                } else {
                    player.play()
                }
                return .handled
            }
            model.closeLightbox()
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let delta = press.key == .leftArrow ? -1 : 1
            let latestPool = activePhotos
            let compareActive = resolveCompareIndex(in: latestPool) != nil && latestPool.count >= 2
            if compareActive && press.modifiers.contains(.shift) {
                stepCompare(by: delta)
            } else {
                step(by: delta)
            }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "cC")) { _ in
            toggleCompareMode()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "xX")) { _ in
            let latestPool = activePhotos
            guard resolveCompareIndex(in: latestPool) != nil, latestPool.count >= 2 else { return .ignored }
            swapComparePhotos()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "iI")) { _ in
            withAnimation(.easeInOut(duration: 0.15)) { showHUD.toggle() }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=")) { _ in
            zoom.zoomBy(1.5)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "-_")) { _ in
            zoom.zoomBy(1 / 1.5)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "0")) { _ in
            zoom.reset()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "1")) { _ in
            zoom.toggleSharpnessZoom()
            return .handled
        }
    }

    // MARK: - Side-by-Side 2-Up Compare Stage

    private func compareStage(
        left: Photo,
        right: Photo,
        canStepBackward: Bool,
        canStepForward: Bool,
        compareIndex: Int?,
        poolCount: Int
    ) -> some View {
        HStack(spacing: 2) {
            comparePane(
                photo: left,
                role: "LEFT",
                isLeft: true,
                canStepBack: canStepBackward,
                canStepForward: canStepForward
            )
            Rectangle()
                .fill(Color.white.opacity(0.2))
                .frame(width: 1)
            comparePane(
                photo: right,
                role: "RIGHT",
                isLeft: false,
                canStepBack: (compareIndex ?? 0) > 0,
                canStepForward: (compareIndex ?? poolCount) + 1 < poolCount
            )
        }
        .padding(.top, showHUD ? 52 : 8)
        .padding(.bottom, 8)
        .padding(.horizontal, 8)
    }

    private func comparePane(
        photo: Photo,
        role: String,
        isLeft: Bool,
        canStepBack: Bool,
        canStepForward: Bool
    ) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)

            LightboxCompareImageView(
                photo: photo,
                zoom: zoom,
                isLeft: isLeft
            )

            if showHUD {
                HStack(spacing: 8) {
                    Text(role)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(isLeft ? .green : .orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((isLeft ? Color.green : Color.orange).opacity(0.2), in: Capsule())

                    VStack(alignment: .leading, spacing: 1) {
                        Text(photo.title.isEmpty ? "Untitled" : photo.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            if let taken = photo.formattedDateTaken {
                                Text(taken)
                            }
                            if let w = photo.originalWidth, let h = photo.originalHeight {
                                Text("\(w) × \(h)")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if isLeft {
                        HStack(spacing: 4) {
                            Button { step(by: -1) } label: { Image(systemName: "chevron.left").accessibilityLabel("Previous left photo") }
                                .disabled(!canStepBack)
                                .help("Previous left photo (←)")
                            Button { step(by: 1) } label: { Image(systemName: "chevron.right").accessibilityLabel("Next left photo") }
                                .disabled(!canStepForward)
                                .help("Next left photo (→)")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.85))
                    } else {
                        HStack(spacing: 4) {
                            Button { stepCompare(by: -1) } label: { Image(systemName: "chevron.left").accessibilityLabel("Previous right photo") }
                                .disabled(!canStepBack)
                                .help("Previous right candidate (⇧←)")
                            Button { stepCompare(by: 1) } label: { Image(systemName: "chevron.right").accessibilityLabel("Next right photo") }
                                .disabled(!canStepForward)
                                .help("Next right candidate (⇧→)")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.85))
                    }

                    Button(isLeft ? "Pick Left" : "Pick Right") {
                        model.selection = [photo.id]
                        model.lightboxPhotoID = photo.id
                        model.lightboxComparePhotoID = nil
                    }
                    .font(.caption2.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.85), in: Capsule())
                    .help("Keep this photo selected and return to single view")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    // MARK: - Media Stage

    @ViewBuilder
    private func mediaStage(for photo: Photo) -> some View {
        if photo.media == "video" {
            videoStage(for: photo)
        } else {
            LightboxImageStage(
                photo: photo,
                zoom: zoom,
                showHUD: showHUD
            )
        }
    }

    @ViewBuilder
    private func videoStage(for photo: Photo) -> some View {
        ZStack {
            if let videoPlayer {
                VideoPlayer(player: videoPlayer)
                    .padding(.vertical, showHUD ? 68 : 20)
                    .padding(.horizontal, 56)
            } else {
                RemoteImage(
                    url: photo.url(size: .large) ?? photo.url(size: .medium),
                    placeholderURL: photo.url(size: .thumbnail),
                    contentMode: .fit,
                    maxPixelSize: 1600
                )
                .opacity(0.6)
                .padding(.vertical, 68)
                .padding(.horizontal, 56)

                if isLoadingVideo {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.large)
                        Text("Loading video stream…")
                            .font(.callout)
                            .foregroundStyle(.white)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if let videoError {
                    VStack(spacing: 10) {
                        Image(systemName: "video.slash")
                            .font(.title)
                            .foregroundStyle(.orange)
                        Text(videoError)
                            .font(.callout)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        if let url = model.webURL(for: photo) {
                            Link("Watch on Flickr", destination: url)
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    // MARK: - Chrome

    private func navigationChevrons(canStepBackward: Bool, canStepForward: Bool) -> some View {
        HStack {
            if canStepBackward {
                Button {
                    step(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 64)
                        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous photo")
                .help("Previous photo (←)")
            }
            Spacer()
            if canStepForward {
                Button {
                    step(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 64)
                        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next photo")
                .help("Next photo (→)")
            }
        }
        .padding(.horizontal, 14)
    }

    private func topBar(
        for photo: Photo,
        currentIndex: Int?,
        poolCount: Int,
        isCompareActive: Bool
    ) -> some View {
        HStack(spacing: 12) {
            if let index = currentIndex {
                let total = (model.lightboxPhotoContext == nil && !model.source.isWorkspace && model.totalPhotos > 0)
                    ? model.totalPhotos
                    : poolCount
                Text("\(index + 1) of \(total)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }

            Text(photo.title.isEmpty ? "Untitled" : photo.title)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)

            if !photo.isPublic {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .help("Private photo")
            }

            Spacer()

            if poolCount >= 2 {
                Button {
                    toggleCompareMode()
                } label: {
                    Label("Compare", systemImage: "rectangle.split.2x1")
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.plain)
                .foregroundStyle(isCompareActive ? Color.accentColor : .white.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    isCompareActive ? Color.accentColor.opacity(0.24) : Color.white.opacity(0.12),
                    in: Capsule()
                )
                .help("Side-by-side 2-up compare (C)")

                if isCompareActive {
                    LightboxCompareSyncButton(zoom: zoom)

                    Button {
                        swapComparePhotos()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right").accessibilityLabel("Swap left and right photos")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.12), in: Capsule())
                    .help("Swap left and right photos (X)")
                }
            }

            if photo.media != "video" || isCompareActive {
                LightboxZoomControls(
                    zoom: zoom,
                    hasOriginal: photo.url(size: .original) != nil
                )
            }

            if let url = model.webURL(for: photo) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "safari")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityLabel("Open on Flickr")
                .help("Open on Flickr")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showHUD.toggle() }
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.85))
            .accessibilityLabel("Toggle overlay")
            .help("Toggle overlay (I)")

            Button {
                model.closeLightbox()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.85))
            .accessibilityLabel("Close")
            .help("Close (Esc)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.75), .black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Actions

    private func prefetchLightboxNeighbors(around index: Int, in pool: [Photo]) {
        let neighbors = [index - 1, index + 1, index + 2]
            .filter { pool.indices.contains($0) }
            .compactMap { pool[$0].url(size: .large) ?? pool[$0].url(size: .medium) }
        ImageStore.shared.prefetch(urls: neighbors, maxPixelSize: 2048, scope: .lightbox)
    }

    private func step(by delta: Int) {
        let pool = activePhotos
        guard let index = resolveCurrentIndex(in: pool) else { return }
        let target = index + delta
        guard pool.indices.contains(target) else { return }
        let targetID = pool[target].id
        model.lightboxPhotoID = targetID
        let compareActive = resolveCompareIndex(in: pool) != nil && pool.count >= 2
        if compareActive && model.lightboxComparePhotoID == targetID {
            let fallback = pool.indices.contains(target + 1) ? target + 1 : max(0, target - 1)
            model.lightboxComparePhotoID = pool[fallback].id
        }
    }

    private func stepCompare(by delta: Int) {
        let pool = activePhotos
        guard let index = resolveCompareIndex(in: pool) else { return }
        let target = index + delta
        guard pool.indices.contains(target) else { return }
        model.lightboxComparePhotoID = pool[target].id
    }

    private func toggleCompareMode() {
        let pool = activePhotos
        guard pool.count >= 2, let index = resolveCurrentIndex(in: pool) else { return }
        if resolveCompareIndex(in: pool) != nil {
            model.lightboxComparePhotoID = nil
        } else {
            let neighbor = pool.indices.contains(index + 1) ? index + 1 : max(0, index - 1)
            model.lightboxComparePhotoID = pool[neighbor].id
        }
    }

    private func swapComparePhotos() {
        guard let leftID = model.lightboxPhotoID, let rightID = model.lightboxComparePhotoID else { return }
        model.lightboxPhotoID = rightID
        model.lightboxComparePhotoID = leftID
    }

    private func loadVideo(for photo: Photo) async {
        guard let client = model.client else { return }
        isLoadingVideo = true
        videoError = nil
        defer { isLoadingVideo = false }

        do {
            if let url = try await client.bestVideoURL(for: photo.id) {
                guard !Task.isCancelled else { return }
                guard URLValidator.isValidFlickrVideoURL(url) else {
                    videoError = "Blocked untrusted video stream URL. Use \u{201C}Watch on Flickr\u{201D} to play this video safely."
                    return
                }
                let player = AVPlayer(url: url)
                videoPlayer = player
                player.play()
            } else {
                videoError = "Flickr didn't expose a direct MP4 stream for this video."
            }
        } catch is CancellationError {
            return
        } catch {
            videoError = HardenedSession.redactSensitiveText(error.localizedDescription)
        }
    }

    private func tearDownPlayer() {
        videoPlayer?.pause()
        videoPlayer = nil
        videoError = nil
        isLoadingVideo = false
    }
}

// MARK: - Isolated Lightbox Subviews

/// Zoomable single-photo stage isolated from Lightbox chrome so 60–120 FPS pinch/drag
/// gestures never re-evaluate top bar, chevrons, or EXIF HUD.
private struct LightboxImageStage: View {
    let photo: Photo
    let zoom: LightboxZoomState
    let showHUD: Bool

    var body: some View {
        let primaryURL: URL? = zoom.useOriginal
            ? (photo.url(size: .original) ?? photo.url(size: .large) ?? photo.url(size: .medium))
            : (photo.url(size: .large) ?? photo.url(size: .medium))
        let placeholderURL: URL? = zoom.useOriginal
            ? (photo.url(size: .large) ?? photo.url(size: .medium) ?? photo.url(size: .thumbnail))
            : (photo.url(size: .medium) ?? photo.url(size: .thumbnail))

        RemoteImage(
            url: primaryURL,
            placeholderURL: placeholderURL,
            contentMode: .fit,
            maxPixelSize: zoom.useOriginal ? 4096 : 2048
        )
        .scaleEffect(zoom.scale)
        .offset(zoom.offset)
        .gesture(zoom.makeMagnificationGesture(independentRight: false))
        .gesture(zoom.makePanGesture(independentRight: false))
        .onTapGesture(count: 2) {
            zoom.toggleDoubleTapZoom()
        }
        .padding(.vertical, showHUD ? 56 : 12)
        .padding(.horizontal, 48)
    }
}

/// Zoomable image view for one pane of 2-up Compare mode, isolated from its pane footer HUD.
private struct LightboxCompareImageView: View {
    let photo: Photo
    let zoom: LightboxZoomState
    let isLeft: Bool

    var body: some View {
        let primaryURL: URL? = zoom.useOriginal
            ? (photo.url(size: .original) ?? photo.url(size: .large) ?? photo.url(size: .medium))
            : (photo.url(size: .large) ?? photo.url(size: .medium))
        let placeholderURL: URL? = zoom.useOriginal
            ? (photo.url(size: .large) ?? photo.url(size: .medium) ?? photo.url(size: .thumbnail))
            : (photo.url(size: .medium) ?? photo.url(size: .thumbnail))
        let independentRight = !isLeft && !zoom.syncZoom
        let paneScale = independentRight ? zoom.rightScale : zoom.scale
        let paneOffset = independentRight ? zoom.rightOffset : zoom.offset

        RemoteImage(
            url: primaryURL,
            placeholderURL: placeholderURL,
            contentMode: .fit,
            maxPixelSize: zoom.useOriginal ? 4096 : 2048
        )
        .scaleEffect(paneScale)
        .offset(paneOffset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(Rectangle())
        .gesture(zoom.makeMagnificationGesture(independentRight: independentRight))
        .gesture(zoom.makePanGesture(independentRight: independentRight))
        .onTapGesture(count: 2) {
            zoom.toggleSharpnessZoom()
        }
    }
}

/// Isolated zoom toolbar controls reading only `zoom.scale` and `zoom.useOriginal` (never `offset`).
private struct LightboxZoomControls: View {
    let zoom: LightboxZoomState
    let hasOriginal: Bool

    var body: some View {
        HStack(spacing: 6) {
            Button { zoom.zoomBy(1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass").accessibilityLabel("Zoom out") }
                .disabled(zoom.scale <= 1.01)
                .help("Zoom out (-)")
            Button(zoom.scale <= 1.01 ? "Fit" : "\(Int(zoom.scale * 100))%") { zoom.reset() }
                .font(.caption.monospacedDigit())
                .help("Reset zoom (0)")
            Button("2.5×") { zoom.toggleSharpnessZoom() }
                .font(.caption.monospacedDigit())
                .foregroundStyle(zoom.scale >= 2.3 ? Color.accentColor : .white.opacity(0.85))
                .help("Toggle 2.5× sharpness check (1)")
            Button { zoom.zoomBy(1.5) } label: { Image(systemName: "plus.magnifyingglass").accessibilityLabel("Zoom in") }
                .disabled(zoom.scale >= 5.9)
                .help("Zoom in (+)")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.white.opacity(0.12), in: Capsule())

        if hasOriginal {
            Button(zoom.useOriginal ? "Original" : "HD") {
                zoom.useOriginal.toggle()
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.plain)
            .foregroundStyle(zoom.useOriginal ? Color.accentColor : .white.opacity(0.8))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.white.opacity(0.12), in: Capsule())
            .help("Toggle original full-resolution file")
        }
    }
}

private struct LightboxCompareSyncButton: View {
    let zoom: LightboxZoomState

    var body: some View {
        Button {
            zoom.toggleSyncZoom()
        } label: {
            Label(zoom.syncZoom ? "Synced" : "Independent", systemImage: zoom.syncZoom ? "link" : "link.badge.plus")
        }
        .font(.caption.weight(.medium))
        .buttonStyle(.plain)
        .foregroundStyle(zoom.syncZoom ? .green : .white.opacity(0.8))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.white.opacity(0.12), in: Capsule())
        .help("Sync zoom & pan across both panes")
    }
}

/// Isolated bottom HUD strip that precomputes and caches the EXIF summary only when
/// `model.exifEntries` changes (zero per-frame dictionary rebuilds during gestures).
private struct LightboxBottomStrip: View {
    @Environment(AppModel.self) private var model
    let photo: Photo

    @State private var exifSummary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                if let taken = photo.formattedDateTaken {
                    Label(taken, systemImage: "calendar")
                }
                if let w = photo.originalWidth, let h = photo.originalHeight {
                    Label("\(w) × \(h)", systemImage: "aspectratio")
                }
                if let exifSummary {
                    Label(exifSummary, systemImage: "camera")
                }
                Spacer()
                Label(photo.views.formatted(), systemImage: "eye")
                if photo.faves > 0 {
                    Label(photo.faves.formatted(), systemImage: "star")
                }
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.8))

            if !photo.description.isEmpty {
                Text(photo.description)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.0), .black.opacity(0.8)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .onChange(of: model.exifEntries, initial: true) { _, entries in
            exifSummary = Self.buildExifSummary(from: entries)
        }
    }

    private static func buildExifSummary(from entries: [ExifEntry]) -> String? {
        guard !entries.isEmpty else { return nil }
        var modelName: String?
        var focal: String?
        var fNumber: String?
        var shutter: String?
        var iso: String?
        var isoFallback: String?

        for entry in entries {
            let value = entry.displayValue
            guard !value.isEmpty else { continue }
            switch entry.tag {
            case "Model":
                if modelName == nil { modelName = value }
            case "FocalLength":
                if focal == nil { focal = value }
            case "FNumber":
                if fNumber == nil { fNumber = value }
            case "ExposureTime":
                if shutter == nil { shutter = value }
            case "ISO":
                if iso == nil { iso = value }
            case "ISOSpeedRatings":
                if isoFallback == nil { isoFallback = value }
            default:
                break
            }
        }

        var parts: [String] = []
        if let modelName { parts.append(modelName) }
        if let focal { parts.append(focal) }
        if let fNumber { parts.append(fNumber.hasPrefix("f/") ? fNumber : "f/\(fNumber)") }
        if let shutter { parts.append("\(shutter)s") }
        if let effectiveISO = iso ?? isoFallback { parts.append("ISO \(effectiveISO)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
