//
//  MediaGalleryViewer.swift
//  Construct Messenger
//

import SwiftUI
import Combine
import AVKit

// MARK: - Shared Image Cache

/// In-memory store for full-resolution images already downloaded by MediaMessageView bubbles.
/// Gallery pages check here first to avoid re-downloading.
///
/// Bounded, and that is the point. This was a plain `[String: PlatformImage]` — no limit, no
/// eviction, no memory-warning handler — so every full-resolution image ever shown stayed for the
/// life of the process. A 1440×2048 photo decodes to ~11.8 MB regardless of the 600 KB it
/// occupied on the wire, and the device log shows the consequence: footprint climbing 127 MB →
/// 447 MB across nine minutes of ordinary chatting.
///
/// `MediaManager` already learned this — its own comment says "prefer `NSCache` over a
/// `Dictionary`: it evicts under pressure and enforces `totalCostLimit`". The lesson was applied
/// in one cache and not in the one holding objects twenty times larger.
final class MediaImageCache: @unchecked Sendable {  // immutable stored properties; NSCache is thread-safe
    static let shared = MediaImageCache()

    /// Roughly four full-screen photos. Enough that scrolling back over a recent burst still
    /// hits, small enough that a long session cannot accumulate hundreds of megabytes.
    private static let costLimit = 48 * 1024 * 1024

    private let cache = NSCache<NSString, PlatformImage>()

    /// Not private: the compartment separation is the invariant save-to-Photos depends on, and a
    /// test needs its own instance to assert it (see MediaImageCacheCompartmentTests).
    init() {
        cache.totalCostLimit = Self.costLimit
        cache.countLimit = 24
        cache.name = "MediaImageCache"
        // A 1024px display copy is ~4 MB, so this holds a screenful and some scrollback.
        displayCache.totalCostLimit = 24 * 1024 * 1024
        displayCache.countLimit = 48
        displayCache.name = "MediaImageCache.display"
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
            self?.displayCache.removeAllObjects()
            self?.posterCache.removeAllObjects()
            Log.info("Media image caches cleared (memory warning)", category: "MediaManager")
        }
        #endif
    }

    private static func key(_ messageId: String, _ index: Int) -> NSString {
        "\(messageId)_\(index)" as NSString
    }

    /// Cost is the decoded bitmap, not the file: `NSCache` can only bound what it is told, and
    /// the file size understates a JPEG by an order of magnitude.
    private static func decodedBytes(_ image: PlatformImage) -> Int {
        #if canImport(UIKit)
        let scale = image.scale
        return Int(image.size.width * scale * image.size.height * scale * 4)
        #else
        return Int(image.size.width * image.size.height * 4)
        #endif
    }

    /// Store the image at the resolution the media actually is — the decode of the real bytes.
    ///
    /// This compartment is what "save to Photos" and "share" write out, so anything smaller than
    /// the source belongs in `storeDisplay` or `storePoster`. Named `original` rather than `store`
    /// because the old neutral name is exactly how a 320px thumbnail and a 120px reply preview got
    /// in here: at the call site `store(img, …)` reads as "cache this", not "this is what the user
    /// will save". See `MediaGalleryViewer.shareCurrent`.
    func storeOriginal(_ image: PlatformImage, for messageId: String, at index: Int = 0) {
        cache.setObject(image, forKey: Self.key(messageId, index), cost: Self.decodedBytes(image))
    }

    func original(for messageId: String, at index: Int = 0) -> PlatformImage? {
        cache.object(forKey: Self.key(messageId, index))
    }

    // MARK: - Display copies

    /// Bubble-sized decodes, kept apart from the full-resolution entries above **on purpose**.
    ///
    /// Save-to-photos and share (`MediaGalleryViewer`) read `original(for:at:)`. If a downsampled
    /// copy were stored under the same key, the user would silently save a 1024px version of
    /// their photo — a data-loss bug wearing the costume of a memory fix.
    ///
    /// That warning was written here and the bug happened anyway, three call sites over: what the
    /// comment could not do was stop `store(_:for:at:)` from reading like "cache this". Hence the
    /// rename to `storeOriginal`, and a third compartment for previews that are neither.
    private let displayCache = NSCache<NSString, PlatformImage>()

    func storeDisplay(_ image: PlatformImage, for messageId: String, at index: Int = 0) {
        displayCache.setObject(
            image, forKey: Self.key(messageId, index), cost: Self.decodedBytes(image)
        )
    }

    func displayImage(for messageId: String, at index: Int = 0) -> PlatformImage? {
        displayCache.object(forKey: Self.key(messageId, index))
    }

    // MARK: - Posters

    /// Small previews that are not the media: a reply-bar thumbnail, a video's first frame, the
    /// transmitted thumbnail painted while the real thing downloads.
    ///
    /// Third compartment rather than reusing `display`, because `display` is keyed the same and
    /// holds the bubble's ~1024px decode — a 120px reply preview written there would replace it
    /// and the bubble would paint the small one.
    private let posterCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.totalCostLimit = 8 * 1024 * 1024
        cache.countLimit = 120
        cache.name = "MediaImageCache.poster"
        return cache
    }()

    func storePoster(_ image: PlatformImage, for messageId: String, at index: Int = 0) {
        posterCache.setObject(
            image, forKey: Self.key(messageId, index), cost: Self.decodedBytes(image)
        )
    }

    func poster(for messageId: String, at index: Int = 0) -> PlatformImage? {
        posterCache.object(forKey: Self.key(messageId, index))
    }

    /// A real decode of the media — the bubble's copy, or the original.
    ///
    /// Separate from `paintable` because the two answer different questions. This one answers
    /// "is the media loaded", which is what a loader may return early on. `paintable` may answer
    /// with a poster, and a poster means "there is something to show", never "we are done": a
    /// loader that treats a 320px preview as loaded leaves a failed download permanently stuck at
    /// thumbnail quality, with no error and no retry.
    func resolvedCopy(for messageId: String, at index: Int = 0) -> PlatformImage? {
        displayImage(for: messageId, at: index) ?? original(for: messageId, at: index)
    }

    /// Anything paintable for this key, best first. For drawing only — never for save or share,
    /// and never as evidence that loading has finished (see `resolvedCopy`).
    func paintable(for messageId: String, at index: Int = 0) -> PlatformImage? {
        resolvedCopy(for: messageId, at: index) ?? poster(for: messageId, at: index)
    }

    // Legacy single-image accessors kept for callers that don't need index
    func storePoster(_ image: PlatformImage, for messageId: String) {
        storePoster(image, for: messageId, at: 0)
    }
    func paintable(for messageId: String) -> PlatformImage? { paintable(for: messageId, at: 0) }
}

@MainActor
@Observable
final class MediaVideoCache {
    static let shared = MediaVideoCache()
    private init() {}

    private(set) var urls: [String: URL] = [:]

    private static func key(_ messageId: String, _ index: Int) -> String { "\(messageId)_\(index)" }

    func store(_ url: URL, for messageId: String, at index: Int = 0) {
        urls[Self.key(messageId, index)] = url
    }

    func url(for messageId: String, at index: Int = 0) -> URL? {
        urls[Self.key(messageId, index)]
    }
}

// MARK: - Parse Helper

// MARK: - Gallery Presenter Token

/// Drives `fullScreenCover(item:)` / sheet from ChatView / DesktopChatView.
/// `itemIndex` is the album tile the user tapped (0 for single-image messages).
struct GalleryStartItem: Identifiable {
    /// Core Data message id of the album/bubble.
    let messageId: String
    /// Index into that message's `mediaItems` (grid tile the user tapped).
    let itemIndex: Int
    /// Unique per (message, tile) so reopening another tile of the same album re-presents.
    var id: String { "\(messageId)_\(itemIndex)" }

    init(id messageId: String, itemIndex: Int = 0) {
        self.messageId = messageId
        self.itemIndex = max(0, itemIndex)
    }
}

// MARK: - Flat gallery entry (message + item index)

struct GalleryEntry: Identifiable {
    let id: String          // "\(messageId)_\(itemIndex)"
    let message: TranscriptRow
    let itemIndex: Int
    let mediaItem: [String: Any]

    /// Expand each message into per-item entries. Images and videos are shown; audio is skipped.
    static func expand(_ messages: [TranscriptRow]) -> [GalleryEntry] {
        messages.flatMap { msg -> [GalleryEntry] in
            guard let mc = parseMediaContent(from: msg.legacyBody), !mc.mediaItems.isEmpty else {
                return [GalleryEntry(id: "\(msg.id)_0", message: msg, itemIndex: 0, mediaItem: [:])]
            }
            return mc.mediaItems.enumerated().compactMap { idx, item in
                // Show images + videos; skip audio (no visual page for it).
                if let mimeType = item["mediaType"] as? String,
                   !mimeType.hasPrefix("image/"), !mimeType.hasPrefix("video/") { return nil }
                return GalleryEntry(id: "\(msg.id)_\(idx)", message: msg, itemIndex: idx, mediaItem: item)
            }
        }.filter { !$0.mediaItem.isEmpty || parseMediaContent(from: $0.message.legacyBody) == nil }
    }

    var isVideo: Bool { (mediaItem["mediaType"] as? String)?.hasPrefix("video/") == true }

    /// Prefer the tapped album tile; fall back to first page of that message if the index is gone.
    static func initialId(messageId: String, itemIndex: Int, in messages: [TranscriptRow]) -> String {
        let preferred = "\(messageId)_\(itemIndex)"
        let validIds = Set(expand(messages).map(\.id))
        if validIds.contains(preferred) { return preferred }
        if validIds.contains("\(messageId)_0") { return "\(messageId)_0" }
        return preferred
    }
}

// MARK: - Gallery Viewer

struct MediaGalleryViewer: View {
    let messages: [TranscriptRow]
    let initialMessageId: String
    let initialItemIndex: Int
    @Binding var isPresented: Bool

    @State private var currentEntryId: String
    @State private var dismissOffset: CGFloat = 0
    /// Video playback speed, remembered across videos and launches — a viewer's preference,
    /// like the system players keep it.
    @AppStorage("gallery.videoPlaybackRate") private var videoRate: Double = 1

    private var entries: [GalleryEntry] { GalleryEntry.expand(messages) }

    private static func isVideoEntry(_ entry: GalleryEntry) -> Bool { entry.isVideo }

    init(
        messages: [TranscriptRow],
        initialMessageId: String,
        initialItemIndex: Int = 0,
        isPresented: Binding<Bool>
    ) {
        self.messages = messages
        self.initialMessageId = initialMessageId
        self.initialItemIndex = max(0, initialItemIndex)
        self._isPresented = isPresented
        self._currentEntryId = State(
            initialValue: GalleryEntry.initialId(
                messageId: initialMessageId,
                itemIndex: max(0, initialItemIndex),
                in: messages
            )
        )
    }

    private var currentPosition: Int {
        (entries.firstIndex { $0.id == currentEntryId } ?? 0) + 1
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentEntryId) {
                ForEach(entries) { entry in
                    Group {
                        if Self.isVideoEntry(entry) {
                            GalleryVideoPage(
                                message: entry.message,
                                itemIndex: entry.itemIndex,
                                mediaItem: entry.mediaItem,
                                rate: videoRate,
                                dismissOffset: $dismissOffset,
                                onDismiss: performDismiss
                            )
                        } else {
                            MediaGalleryPage(
                                message: entry.message,
                                itemIndex: entry.itemIndex,
                                mediaItem: entry.mediaItem,
                                dismissOffset: $dismissOffset,
                                onDismiss: performDismiss
                            )
                        }
                    }
                    .tag(entry.id)
                }
            }
            #if os(iOS)
            .tabViewStyle(.page(indexDisplayMode: .never))
            #endif
            .ignoresSafeArea()

            // Top chrome: close / counter / save
            HStack(alignment: .center) {
                Button { isPresented = false } label: {
                    Image(systemName: "xmark.circle")
                        .font(CTIcon.font(CTIcon.control))
                        .foregroundStyle(Color.CT.onMedia)
                        .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(LocalizedStringKey("close")))

                Spacer()

                if entries.count > 1 {
                    Text("\(currentPosition) / \(entries.count)")
                        .font(CTFont.headline)
                        .monospacedDigit()
                        .foregroundStyle(Color.CT.onMediaDim)
                }

                Spacer()

                if currentIsVideo { speedMenu }

                Button { shareCurrent() } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(CTIcon.font(CTIcon.control))
                        .foregroundStyle(Color.CT.onMedia)
                        .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(LocalizedStringKey("share")))
            }
            .padding(.horizontal, CTLayout.sectionGap)
            // Below the status bar by the safe area, not by a guessed 56.
            .padding(.top, CTSpace.s)
            .padding(.bottom, CTSpace.xl)
            .background(
                LinearGradient(
                    colors: [Color.CT.mediaScrim, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            )
        }
        .offset(y: dismissOffset)
        .opacity(Double(1.0 - dismissOffset / 350))
        // Drag-to-dismiss is driven per-page (only when not zoomed, vertical-dominant) so
        // it never competes with TabView horizontal paging or pinch-pan. See MediaGalleryPage.
    }

    private var currentIsVideo: Bool {
        entries.first { $0.id == currentEntryId }.map(Self.isVideoEntry) ?? false
    }

    /// 1× / 1.5× / 2×. A native menu: the system player's own controls offer no speed here.
    private var speedMenu: some View {
        Menu {
            Picker(selection: $videoRate) {
                ForEach(GalleryVideoPage.rates, id: \.self) { rate in
                    Text(GalleryVideoPage.label(for: rate)).tag(rate)
                }
            } label: {
                Text(LocalizedStringKey("playback_speed"))
            }
        } label: {
            Text(GalleryVideoPage.label(for: videoRate))
                .font(CTFont.headline)
                .monospacedDigit()
                .foregroundStyle(Color.CT.onMedia)
                .frame(minWidth: CTLayout.hitTarget, minHeight: CTLayout.hitTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(LocalizedStringKey("playback_speed")))
        .accessibilityValue(Text(GalleryVideoPage.label(for: videoRate)))
    }

    /// Animate the whole gallery off-screen, then dismiss. Called by a page's
    /// drag-to-dismiss once the threshold is crossed.
    private func performDismiss() {
        withAnimation(.easeOut(duration: 0.22)) {
            #if canImport(UIKit)
            dismissOffset = UIScreen.main.bounds.height
            #else
            dismissOffset = NSScreen.main?.frame.height ?? 600
            #endif
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            isPresented = false
        }
    }
    
    /// The system share sheet for what is on screen: the picture, or the clip's decrypted file —
    /// which is what gives a video "Save Video", AirDrop and the rest. Until 2026-10-20 the button
    /// did nothing on a video: this returned early for anything that was not a picture.
    private func shareCurrent() {
        guard let entry = entries.first(where: { $0.id == currentEntryId }) else { return }
        let item: Any
        if Self.isVideoEntry(entry) {
            // Written by the page once the clip is downloaded; before that there is nothing to share.
            guard let url = MediaVideoCache.shared.url(for: entry.message.id, at: entry.itemIndex) else { return }
            item = url
        } else if let file = AnimatedPictureSource.localFile(for: entry.mediaItem) {
            item = file
        } else {
            guard let img = MediaImageCache.shared.original(for: entry.message.id, at: entry.itemIndex) else { return }
            item = img
        }
#if canImport(UIKit)
        // iPad requires popover sourceView — see ActivityShare / Diagnostics share-logs crash.
        ActivityShare.present(items: [item])
#endif
    }
}

// MARK: - Gallery Page

struct MediaGalleryPage: View {
    let message: TranscriptRow
    let itemIndex: Int
    let mediaItem: [String: Any]
    /// Shared with the gallery container — drives the drag-to-dismiss offset/opacity.
    @Binding var dismissOffset: CGFloat
    /// Called once a downward drag crosses the dismiss threshold.
    let onDismiss: () -> Void

    @State private var image: PlatformImage?
    @State private var loader = MediaLoader<PlatformImage>(
        pacing: .init(cap: 0.9, afterDownload: nil), logCategory: "MediaGalleryViewer", logLabel: "Gallery image")

    private var isLoading: Bool { loader.isLoading }

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        return AnyView(GeometryReader { geo in
            ZStack {
                Color.black

                if let img = image {
                    Image(platformImage: img)
                        .resizable()
                        .scaledToFit()
                        .playsAnimation(
                            AnimatedPictureSource(item: mediaItem), fills: false,
                            maxPixelSize: ChatUIConstants.Media.viewerAnimationPixels, playsWhenAsked: true
                        )
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(magnificationGesture(image: img.size, in: geo.size))
                        // Pan only exists while zoomed (mask .none disables it at scale 1),
                        // so TabView owns horizontal paging when not zoomed and the pan
                        // beats paging when zoomed.
                        .highPriorityGesture(panGesture(image: img.size, in: geo.size), including: scale > 1.0 ? .all : .none)
                        // Vertical drag-to-dismiss (disabled while zoomed). The latched modifier
                        // avoids the old jitter where TabView reclaimed the drag mid-swipe.
                        .modifier(DragToDismiss(
                            dismissOffset: $dismissOffset,
                            isEnabled: scale <= 1.0,
                            onDismiss: onDismiss
                        ))
                        .onTapGesture(count: 2) { toggleZoom() }
                } else if isLoading {
                    TransferRing(fraction: loader.hasReceivedBytes ? loader.progress : nil, stop: { loader.stop() })
                } else if loader.isStopped {
                    TransferStart { loadImage() }
                } else {
                    Image(systemName: "photo")
                        .font(CTIcon.font(CTIcon.overlay, weight: .light))
                        .foregroundStyle(Color.CT.onMedia.opacity(0.3))
                        .accessibilityHidden(true)
                }
            }
        }
        .onAppear { loadImage() }
        ) // AnyView
    }

    // MARK: Gestures

    private func panLimit(image: CGSize, in container: CGSize) -> CGSize {
        ZoomPanBounds.limit(
            fitted: ZoomPanBounds.fittedSize(of: image, in: container), scale: scale, container: container)
    }

    private func magnificationGesture(image: CGSize, in container: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let delta = value / lastScale
                lastScale = value
                scale = min(max(scale * delta, 1.0), 5.0)
                // Zooming out shrinks the room to pan: keep the image's edge at the screen's.
                offset = ZoomPanBounds.clamped(offset, limit: panLimit(image: image, in: container))
                lastOffset = offset
            }
            .onEnded { _ in
                lastScale = 1.0
                if scale < 1.0 { resetTransform() }
            }
    }

    /// Pan the zoomed image. Only attached (via gesture mask) while `scale > 1`.
    private func panGesture(image: CGSize, in container: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1.0 else { return }
                let raw = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
                offset = ZoomPanBounds.rubberBanded(
                    raw, limit: panLimit(image: image, in: container), container: container)
            }
            .onEnded { _ in
                if scale > 1.0 {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        offset = ZoomPanBounds.clamped(offset, limit: panLimit(image: image, in: container))
                    }
                    lastOffset = offset
                } else {
                    offset = .zero
                    lastOffset = .zero
                }
            }
    }

    private func toggleZoom() {
        withAnimation(.spring()) {
            if scale > 1.0 { resetTransform() } else { scale = 2.5 }
        }
    }

    private func resetTransform() {
        scale = 1.0
        offset = .zero
        lastOffset = .zero
    }

    // MARK: Loading

    private func loadImage() {
        // Already cached
        if let cached = MediaImageCache.shared.original(for: message.id, at: itemIndex) {
            image = cached
            return
        }

        // Own sends used to take a shortcut here: read the stored thumbnail and call it done, under
        // a comment claiming "full-res stored locally". It is not — `ThumbnailStore` holds a 320px
        // JPEG capped at 12 KB. So opening your own photo full-screen showed an upscaled thumbnail,
        // and because it was written into the `original` compartment, "save to Photos" and "share"
        // wrote out that 320px copy. Silent data loss on the user's own picture.
        //
        // The full plaintext is already on disk — `MediaManager.cacheSentMedia` put it there at
        // send time (uploadImage / uploadOriginalImage / uploadVideo), keyed by mediaId, and
        // `downloadAndDecryptMedia` checks memory then disk before the network. So the own-send
        // case needs no special path at all: the shared path below is a local cache hit.

        // Download using mediaItem dict (already extracted from JSON by caller); for our own sends
        // this resolves from cache without touching the network.
        let item = mediaItem.isEmpty
            ? (parseMediaContent(from: message.legacyBody)?.mediaItems.indices.contains(itemIndex) == true
               ? parseMediaContent(from: message.legacyBody)!.mediaItems[itemIndex]
               : [:])
            : mediaItem

        guard let descriptor = MediaLoader<PlatformImage>.Descriptor(item: item) else { return }

        let messageId = message.id
        let index = itemIndex
        Task {
            image = await loader.load(
                descriptor,
                cached: { MediaImageCache.shared.original(for: messageId, at: index) },
                decode: { PlatformImage(data: $0) },
                store: { MediaImageCache.shared.storeOriginal($0, for: messageId, at: index) }
            )
        }
    }
}

// MARK: - Drag-to-dismiss (shared)

/// Downward drag-to-dismiss for a gallery page, coexisting with the paging `TabView`.
///
/// Two things make this behave:
/// - **`.global` coordinate space.** The gallery moves its whole hierarchy by
///   `dismissOffset` while dragging. Reading `translation` in the default `.local` space
///   then measures against a view that is itself moving → a feedback loop that reads as the
///   image juddering up/down when you slow or hold the finger. Global space is fixed to the
///   screen, so translation is stable.
/// - **`minimumDistance: 20` + directional guard + `.simultaneousGesture`.** Only a clearly
///   vertical-downward drag drives dismissal; horizontal drags fall through untouched so the
///   TabView still owns paging.
private struct DragToDismiss: ViewModifier {
    @Binding var dismissOffset: CGFloat
    let isEnabled: Bool
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 20, coordinateSpace: .global)
                .onChanged { value in
                    guard isEnabled,
                          value.translation.height > 0,
                          abs(value.translation.height) > abs(value.translation.width) else { return }
                    dismissOffset = value.translation.height
                }
                .onEnded { _ in
                    guard isEnabled else { return }
                    if dismissOffset > 120 {
                        onDismiss()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            dismissOffset = 0
                        }
                    }
                }
        )
    }
}

// MARK: - Gallery Video Page

/// Full-screen video playback page. Downloads + decrypts the clip to a temp file (AVPlayer
/// needs a URL), showing download progress, then autoplays with native transport controls.
struct GalleryVideoPage: View {
    let message: TranscriptRow
    let itemIndex: Int
    let mediaItem: [String: Any]
    /// Playback speed; applied to the player whenever it changes.
    var rate: Double = 1

    static let rates: [Double] = [1, 1.5, 2]

    /// "1×", "1.5×" — the number in the reader's locale.
    static func label(for rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...1))) + "×"
    }
    @Binding var dismissOffset: CGFloat
    let onDismiss: () -> Void

    @State private var player: AVPlayer?
    @State private var tempURL: URL?
    /// Progress runs to 0.99 and is not bumped after the bytes are in: the clip is playing the
    /// moment the temp file is written.
    @State private var loader = MediaLoader<URL>(
        pacing: .init(cap: 0.99, afterDownload: nil), logCategory: "MediaGalleryViewer", logLabel: "Gallery video")
    @State private var failed = false

    var body: some View {
        return AnyView(
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    PlayerSurface(player: player)
                        .ignoresSafeArea()
                } else if loader.isStopped {
                    TransferStart { load() }
                } else if failed {
                    Button { load(forceRetry: true) } label: {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.clockwise").font(CTIcon.font(CTIcon.overlay, weight: .regular))
                            Text(LocalizedStringKey("retry")).font(CTFont.body)
                        }
                        .foregroundColor(Color.CT.onMedia.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                } else {
                    TransferRing(fraction: loader.progress, stop: { loader.stop() })
                }
            }
            .modifier(DragToDismiss(dismissOffset: $dismissOffset, isEnabled: true, onDismiss: onDismiss))
            .onAppear { load() }
            .onChange(of: rate) { _, rate in apply(rate) }
            .onDisappear {
                player?.pause()
                #if os(iOS)
                MediaPlaybackAudio.deactivate()
                #endif
            }
        )
    }

    /// `defaultRate` is what `play()` starts at; a playing player also moves now.
    private func apply(_ rate: Double) {
        guard let player else { return }
        player.defaultRate = Float(rate)
        if player.rate != 0 { player.rate = Float(rate) }
    }

    private func load(forceRetry: Bool = false) {
        guard player == nil, !loader.isLoading || forceRetry else { return }
        failed = false

        if let cachedURL = MediaVideoCache.shared.url(for: message.id, at: itemIndex) {
            let cachedPlayer = AVPlayer(url: cachedURL)
            tempURL = cachedURL
            player = cachedPlayer
            apply(rate)
            #if os(iOS)
            MediaPlaybackAudio.activate()
            #endif
            cachedPlayer.play()
            return
        }

        let item = mediaItem.isEmpty
            ? (parseMediaContent(from: message.legacyBody)?.mediaItems.indices.contains(itemIndex) == true
               ? parseMediaContent(from: message.legacyBody)!.mediaItems[itemIndex]
               : [:])
            : mediaItem

        guard let descriptor = MediaLoader<URL>.Descriptor(item: item) else {
            failed = true
            return
        }

        let messageId = message.id
        let index = itemIndex
        Task {
            // AVPlayer needs a URL, so the "decode" is writing the clip out. The video-file cache
            // was consulted above, before the descriptor was read; `cached` has nothing to add.
            let url = await loader.load(
                descriptor,
                cached: { nil },
                decode: { data in
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
                    try data.write(to: url)
                    return url
                },
                store: { MediaVideoCache.shared.store($0, for: messageId, at: index) }
            )
            guard let url else {
                failed = !loader.isStopped
                return
            }
            let p = AVPlayer(url: url)
            tempURL = url
            player = p
            apply(rate)
            #if os(iOS)
            MediaPlaybackAudio.activate()
            #endif
            p.play()
            await Self.cacheFirstFramePoster(from: url, messageId: messageId, itemIndex: index)
        }
    }

    /// Derive a real first-frame poster from the downloaded clip so the bubble stops showing
    /// the blurry blurhash. Cached in-memory (live refresh) + persisted (survives relaunch).
    /// No-op if a poster already exists (e.g. the sender's own upload).
    static func cacheFirstFramePoster(from url: URL, messageId: String, itemIndex: Int) async {
        let hasPoster = await MainActor.run {
            MediaImageCache.shared.poster(for: messageId, at: itemIndex) != nil
                || MediaManager.shared.retrieveThumbnail(for: messageId, at: itemIndex) != nil
        }
        if hasPoster { return }
        guard let posterData = try? await MediaOptimizer.generateVideoThumbnail(from: url),
              let poster = PlatformImage(data: posterData) else { return }
        await MainActor.run {
            MediaImageCache.shared.storePoster(poster, for: messageId, at: itemIndex)
            MediaManager.shared.storeThumbnail(posterData, for: messageId, at: itemIndex)
        }
    }
}
