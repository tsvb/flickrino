import AVKit
import FlickrKit
import SwiftUI

/// Full-window loupe viewer for photos and videos with progressive loading, zoom/pan,
/// AVKit playback, EXIF HUD, and instant arrow-key stepping.
struct LightboxView: View {
    @Environment(AppModel.self) private var model

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var syncZoom = true
    @State private var rightScale: CGFloat = 1.0
    @State private var rightLastScale: CGFloat = 1.0
    @State private var rightOffset: CGSize = .zero
    @State private var rightLastOffset: CGSize = .zero
    @State private var showHUD = true
    @State private var useOriginal = false

    @State private var videoPlayer: AVPlayer?
    @State private var isLoadingVideo = false
    @State private var videoError: String?

    @FocusState private var isFocused: Bool

    private var activePhotos: [Photo] {
        model.lightboxPhotos
    }

    private var currentIndex: Int? {
        guard let id = model.lightboxPhotoID else { return nil }
        return activePhotos.firstIndex(where: { $0.id == id })
    }

    private var photo: Photo? {
        guard let index = currentIndex else { return nil }
        return activePhotos[index]
    }

    private var compareIndex: Int? {
        guard let id = model.lightboxComparePhotoID else { return nil }
        return activePhotos.firstIndex(where: { $0.id == id })
    }

    private var comparePhoto: Photo? {
        guard let index = compareIndex else { return nil }
        return activePhotos[index]
    }

    private var isCompareActive: Bool {
        comparePhoto != nil && activePhotos.count >= 2
    }

    private var canStepBackward: Bool {
        (currentIndex ?? 0) > 0
    }

    private var canStepForward: Bool {
        guard let index = currentIndex else { return false }
        return index + 1 < activePhotos.count
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.95)
                .ignoresSafeArea()

            if let photo {
                if let rightPhoto = comparePhoto, isCompareActive {
                    compareStage(left: photo, right: rightPhoto)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else {
                    mediaStage(for: photo)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()

                    navigationChevrons
                }

                if showHUD {
                    VStack(spacing: 0) {
                        topBar(for: photo)
                        Spacer()
                        if !isCompareActive {
                            bottomStrip(for: photo)
                        }
                    }
                    .transition(.opacity)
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
        }
        .task(id: model.lightboxPhotoID) {
            resetZoom()
            tearDownPlayer()
            guard let photo else { return }
            model.selection = [photo.id]
            model.prefetchLightboxNeighbors(around: photo.id)

            // Proactively fetch more photos when stepping near the end of loaded grid results.
            if model.lightboxPhotoContext == nil,
               !model.source.isWorkspace,
               let index = currentIndex,
               index >= max(0, model.photos.count - 12),
               model.page < model.totalPages,
               !model.isLoadingMore {
                Task { await model.loadPhotos(reset: false) }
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
            if let photo, photo.media == "video", let player = videoPlayer {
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
            if isCompareActive && press.modifiers.contains(.shift) {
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
            guard isCompareActive else { return .ignored }
            swapComparePhotos()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "iI")) { _ in
            withAnimation(.easeInOut(duration: 0.15)) { showHUD.toggle() }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=")) { _ in
            zoomBy(1.5)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "-_")) { _ in
            zoomBy(1 / 1.5)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "0")) { _ in
            resetZoom()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "1")) { _ in
            toggleSharpnessZoom()
            return .handled
        }
    }

    // MARK: - Side-by-Side 2-Up Compare Stage

    private func compareStage(left: Photo, right: Photo) -> some View {
        HStack(spacing: 2) {
            comparePane(
                photo: left,
                role: "LEFT",
                paneScale: scale,
                paneOffset: offset,
                isLeft: true
            )
            Rectangle()
                .fill(Color.white.opacity(0.2))
                .frame(width: 1)
            comparePane(
                photo: right,
                role: "RIGHT",
                paneScale: syncZoom ? scale : rightScale,
                paneOffset: syncZoom ? offset : rightOffset,
                isLeft: false
            )
        }
        .padding(.top, showHUD ? 52 : 8)
        .padding(.bottom, 8)
        .padding(.horizontal, 8)
    }

    private func comparePane(
        photo: Photo,
        role: String,
        paneScale: CGFloat,
        paneOffset: CGSize,
        isLeft: Bool
    ) -> some View {
        let primaryURL: URL? = useOriginal
            ? (photo.url(size: .original) ?? photo.url(size: .large) ?? photo.url(size: .medium))
            : (photo.url(size: .large) ?? photo.url(size: .medium))
        let placeholder = photo.url(size: .medium) ?? photo.url(size: .thumbnail)

        return ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)

            RemoteImage(
                url: primaryURL,
                placeholderURL: placeholder,
                contentMode: .fit,
                maxPixelSize: useOriginal ? nil : 2048
            )
            .scaleEffect(paneScale)
            .offset(paneOffset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .gesture(makeMagnificationGesture(independentRight: !isLeft && !syncZoom))
            .gesture(makePanGesture(independentRight: !isLeft && !syncZoom))
            .onTapGesture(count: 2) {
                toggleSharpnessZoom()
            }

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
                            Button { step(by: -1) } label: { Image(systemName: "chevron.left") }
                                .disabled(!canStepBackward)
                                .help("Previous left photo (←)")
                            Button { step(by: 1) } label: { Image(systemName: "chevron.right") }
                                .disabled(!canStepForward)
                                .help("Next left photo (→)")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.85))
                    } else {
                        HStack(spacing: 4) {
                            Button { stepCompare(by: -1) } label: { Image(systemName: "chevron.left") }
                                .disabled((compareIndex ?? 0) <= 0)
                                .help("Previous right candidate (⇧←)")
                            Button { stepCompare(by: 1) } label: { Image(systemName: "chevron.right") }
                                .disabled((compareIndex ?? activePhotos.count) + 1 >= activePhotos.count)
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

    private func makeMagnificationGesture(independentRight: Bool) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if independentRight {
                    let proposed = rightLastScale * value.magnification
                    rightScale = min(max(proposed, 1.0), 6.0)
                    if rightScale <= 1.01 {
                        rightOffset = .zero
                        rightLastOffset = .zero
                    }
                } else {
                    let proposed = lastScale * value.magnification
                    scale = min(max(proposed, 1.0), 6.0)
                    if scale <= 1.01 {
                        offset = .zero
                        lastOffset = .zero
                    }
                }
            }
            .onEnded { _ in
                if independentRight {
                    rightLastScale = rightScale
                    if rightScale > 1.8 && !useOriginal { useOriginal = true }
                } else {
                    lastScale = scale
                    if scale > 1.8 && !useOriginal { useOriginal = true }
                }
            }
    }

    private func makePanGesture(independentRight: Bool) -> some Gesture {
        DragGesture()
            .onChanged { value in
                if independentRight {
                    guard rightScale > 1.01 else { return }
                    rightOffset = CGSize(
                        width: rightLastOffset.width + value.translation.width,
                        height: rightLastOffset.height + value.translation.height
                    )
                } else {
                    guard scale > 1.01 else { return }
                    offset = CGSize(
                        width: lastOffset.width + value.translation.width,
                        height: lastOffset.height + value.translation.height
                    )
                }
            }
            .onEnded { _ in
                if independentRight {
                    guard rightScale > 1.01 else { return }
                    rightLastOffset = rightOffset
                } else {
                    guard scale > 1.01 else { return }
                    lastOffset = offset
                }
            }
    }

    // MARK: - Media Stage

    @ViewBuilder
    private func mediaStage(for photo: Photo) -> some View {
        if photo.media == "video" {
            videoStage(for: photo)
        } else {
            photoStage(for: photo)
        }
    }

    private func photoStage(for photo: Photo) -> some View {
        let primaryURL: URL? = useOriginal
            ? (photo.url(size: .original) ?? photo.url(size: .large) ?? photo.url(size: .medium))
            : (photo.url(size: .large) ?? photo.url(size: .medium))
        let placeholder = photo.url(size: .medium) ?? photo.url(size: .thumbnail)

        return RemoteImage(
            url: primaryURL,
            placeholderURL: placeholder,
            contentMode: .fit,
            maxPixelSize: useOriginal ? nil : 2048
        )
        .scaleEffect(scale)
        .offset(offset)
        .gesture(magnificationGesture)
        .gesture(panGesture)
        .onTapGesture(count: 2) {
            withAnimation(.spring(duration: 0.25)) {
                if scale > 1.05 {
                    resetZoom()
                } else {
                    scale = 2.2
                    lastScale = 2.2
                }
            }
        }
        .padding(.vertical, showHUD ? 56 : 12)
        .padding(.horizontal, 48)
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

    private var magnificationGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let proposed = lastScale * value.magnification
                scale = min(max(proposed, 1.0), 6.0)
                if scale <= 1.01 {
                    offset = .zero
                    lastOffset = .zero
                }
            }
            .onEnded { _ in
                lastScale = scale
                if scale > 1.8 && !useOriginal {
                    useOriginal = true
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1.01 else { return }
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                guard scale > 1.01 else { return }
                lastOffset = offset
            }
    }

    // MARK: - Chrome

    private var navigationChevrons: some View {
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
                .help("Next photo (→)")
            }
        }
        .padding(.horizontal, 14)
    }

    private func topBar(for photo: Photo) -> some View {
        HStack(spacing: 12) {
            if let index = currentIndex {
                let total = (model.lightboxPhotoContext == nil && !model.source.isWorkspace && model.totalPhotos > 0)
                    ? model.totalPhotos
                    : activePhotos.count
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

            if activePhotos.count >= 2 {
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
                    Button {
                        syncZoom.toggle()
                        if syncZoom {
                            rightScale = scale
                            rightLastScale = scale
                            rightOffset = offset
                            rightLastOffset = offset
                        }
                    } label: {
                        Label(syncZoom ? "Synced" : "Independent", systemImage: syncZoom ? "link" : "link.badge.plus")
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(syncZoom ? .green : .white.opacity(0.8))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.12), in: Capsule())
                    .help("Sync zoom & pan across both panes")

                    Button {
                        swapComparePhotos()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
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
                HStack(spacing: 6) {
                    Button { zoomBy(1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                        .disabled(scale <= 1.01)
                        .help("Zoom out (-)")
                    Button(scale <= 1.01 ? "Fit" : "\(Int(scale * 100))%") { resetZoom() }
                        .font(.caption.monospacedDigit())
                        .help("Reset zoom (0)")
                    Button("2.5×") { toggleSharpnessZoom() }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(scale >= 2.3 ? Color.accentColor : .white.opacity(0.85))
                        .help("Toggle 2.5× sharpness check (1)")
                    Button { zoomBy(1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                        .disabled(scale >= 5.9)
                        .help("Zoom in (+)")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.white.opacity(0.12), in: Capsule())

                if photo.url(size: .original) != nil {
                    Button(useOriginal ? "Original" : "HD") {
                        useOriginal.toggle()
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(useOriginal ? Color.accentColor : .white.opacity(0.8))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.12), in: Capsule())
                    .help("Toggle original full-resolution file")
                }
            }

            if let url = model.webURL(for: photo) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "safari")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.85))
                .help("Open on Flickr")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showHUD.toggle() }
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.85))
            .help("Toggle overlay (I)")

            Button {
                model.closeLightbox()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.85))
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

    private func bottomStrip(for photo: Photo) -> some View {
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
    }

    private var exifSummary: String? {
        let lookup = Dictionary(model.exifEntries.map { ($0.tag, $0.displayValue) }, uniquingKeysWith: { first, _ in first })
        var parts: [String] = []
        if let modelName = lookup["Model"], !modelName.isEmpty { parts.append(modelName) }
        if let focal = lookup["FocalLength"], !focal.isEmpty { parts.append(focal) }
        if let f = lookup["FNumber"], !f.isEmpty { parts.append(f.hasPrefix("f/") ? f : "f/\(f)") }
        if let shutter = lookup["ExposureTime"], !shutter.isEmpty { parts.append("\(shutter)s") }
        if let iso = lookup["ISO"] ?? lookup["ISOSpeedRatings"], !iso.isEmpty { parts.append("ISO \(iso)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Actions

    private func step(by delta: Int) {
        guard let index = currentIndex else { return }
        let target = index + delta
        guard activePhotos.indices.contains(target) else { return }
        model.lightboxPhotoID = activePhotos[target].id
        if isCompareActive && model.lightboxComparePhotoID == activePhotos[target].id {
            let fallback = activePhotos.indices.contains(target + 1) ? target + 1 : max(0, target - 1)
            model.lightboxComparePhotoID = activePhotos[fallback].id
        }
    }

    private func stepCompare(by delta: Int) {
        guard let index = compareIndex else { return }
        let target = index + delta
        guard activePhotos.indices.contains(target) else { return }
        model.lightboxComparePhotoID = activePhotos[target].id
    }

    private func toggleCompareMode() {
        guard activePhotos.count >= 2, let index = currentIndex else { return }
        if isCompareActive {
            model.lightboxComparePhotoID = nil
        } else {
            let neighbor = activePhotos.indices.contains(index + 1) ? index + 1 : max(0, index - 1)
            model.lightboxComparePhotoID = activePhotos[neighbor].id
        }
    }

    private func swapComparePhotos() {
        guard let leftID = model.lightboxPhotoID, let rightID = model.lightboxComparePhotoID else { return }
        model.lightboxPhotoID = rightID
        model.lightboxComparePhotoID = leftID
    }

    private func toggleSharpnessZoom() {
        withAnimation(.spring(duration: 0.22)) {
            if scale > 1.05 {
                resetZoom()
            } else {
                scale = 2.5
                lastScale = 2.5
                rightScale = 2.5
                rightLastScale = 2.5
                useOriginal = true
            }
        }
    }

    private func zoomBy(_ factor: CGFloat) {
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

    private func resetZoom() {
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

    private func loadVideo(for photo: Photo) async {
        guard let client = model.client else { return }
        isLoadingVideo = true
        videoError = nil
        defer { isLoadingVideo = false }

        do {
            if let url = try await client.bestVideoURL(for: photo.id) {
                guard !Task.isCancelled else { return }
                let player = AVPlayer(url: url)
                videoPlayer = player
                player.play()
            } else {
                videoError = "Flickr didn't expose a direct MP4 stream for this video."
            }
        } catch is CancellationError {
            return
        } catch {
            videoError = error.localizedDescription
        }
    }

    private func tearDownPlayer() {
        videoPlayer?.pause()
        videoPlayer = nil
        videoError = nil
        isLoadingVideo = false
    }
}
