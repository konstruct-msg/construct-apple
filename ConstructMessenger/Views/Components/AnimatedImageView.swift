//
//  AnimatedImageView.swift
//  Construct Messenger
//
//  Plays a GIF over its still first frame. SwiftUI's `Image` draws one frame and nothing here
//  played the rest until 2026-12-23.
//
//  One frame is decoded at a time, off the main thread and at the size it is drawn, and goes
//  straight to a layer: a frame change does not touch SwiftUI, and a long GIF costs the memory of
//  one frame. Nothing is decoded while the view is off screen. It always repeats: a GIF that says
//  "once" would look broken to whoever scrolls to it a second later.
//

import ImageIO
import SwiftUI

// MARK: - Frames

/// The frames of an animated GIF, decoded one by one.
actor GIFAnimation {
    nonisolated let delays: [TimeInterval]
    private let source: CGImageSource
    private let maxPixelSize: Int

    /// A canvas larger than this stays still. The size is the sender's claim, and every frame
    /// costs four bytes a pixel of it.
    static let maxCanvasPixels = 4096 * 4096

    /// Nil for anything but an animated GIF of a sane size.
    init?(_ data: Data, maxPixelSize: Int) {
        guard let file = GIFFile(data), file.isAnimated,
              file.width * file.height <= Self.maxCanvasPixels,
              let source = CGImageSourceCreateWithData(
                file.bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == file.delays.count
        else { return nil }
        delays = file.delays
        self.source = source
        self.maxPixelSize = maxPixelSize
    }

    func frame(_ index: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}

// MARK: - View

struct AnimatedImageView {
    let animation: GIFAnimation
    /// Fills its bounds and crops, or fits inside them.
    let fills: Bool

    fileprivate func apply(to view: AnimatedFrameView) {
        view.play(animation, gravity: fills ? .resizeAspectFill : .resizeAspect)
    }
}

#if canImport(UIKit)
extension AnimatedImageView: UIViewRepresentable {
    func makeUIView(context: Context) -> AnimatedFrameView { AnimatedFrameView() }
    func updateUIView(_ view: AnimatedFrameView, context: Context) { apply(to: view) }
    static func dismantleUIView(_ view: AnimatedFrameView, coordinator: ()) { view.stop() }
}
#else
extension AnimatedImageView: NSViewRepresentable {
    func makeNSView(context: Context) -> AnimatedFrameView { AnimatedFrameView() }
    func updateNSView(_ view: AnimatedFrameView, context: Context) { apply(to: view) }
    static func dismantleNSView(_ view: AnimatedFrameView, coordinator: ()) { view.stop() }
}
#endif

#if canImport(UIKit)
typealias AnimatedFrameViewBase = UIView
#else
typealias AnimatedFrameViewBase = NSView
#endif

final class AnimatedFrameView: AnimatedFrameViewBase {
    private var animation: GIFAnimation?
    private var playing: Task<Void, Never>?
    /// What is on screen; the tests read its contents.
    let frameLayer = CALayer()

    /// How often a view that is off screen looks whether it is back.
    private static let offScreenCheck = Duration.milliseconds(250)

    init() {
        super.init(frame: .zero)
        frameLayer.masksToBounds = true
        #if canImport(UIKit)
        layer.addSublayer(frameLayer)
        #else
        wantsLayer = true
        layer?.addSublayer(frameLayer)
        #endif
    }

    required init?(coder: NSCoder) { nil }

    func play(_ animation: GIFAnimation, gravity: CALayerContentsGravity) {
        frameLayer.contentsGravity = gravity
        guard animation !== self.animation else { return }
        self.animation = animation
        restart()
    }

    func stop() {
        playing?.cancel()
        playing = nil
    }

    private func restart() {
        stop()
        guard window != nil, let animation else { return }
        playing = Task { [weak self] in
            let clock = ContinuousClock()
            var due = clock.now
            var index = 0
            while !Task.isCancelled {
                guard let isOnScreen = self?.isOnScreen else { return }
                guard isOnScreen else {
                    try? await Task.sleep(for: Self.offScreenCheck)
                    due = clock.now
                    continue
                }
                // A frame that does not decode ends it: the last good one stays.
                guard let image = await animation.frame(index), !Task.isCancelled else { return }
                self?.show(image)
                // Late frames are not caught up: that would run fast after a stall.
                due = max(due + .seconds(animation.delays[index]), clock.now)
                index = (index + 1) % animation.delays.count
                try? await Task.sleep(until: due, clock: clock)
            }
        }
    }

    private func show(_ image: CGImage) {
        withoutActions { frameLayer.contents = image }
    }

    private func layoutFrame() {
        withoutActions { frameLayer.frame = bounds }
    }

    private func withoutActions(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    /// The transcript keeps rows around the visible ones in the window, so being in it is not enough.
    private var isOnScreen: Bool {
        guard let window else { return false }
        #if canImport(UIKit)
        guard window.windowScene?.activationState != .background else { return false }
        return convert(bounds, to: window).intersects(window.bounds)
        #else
        // Not `visibleRect`: it is not empty for a row scrolled out of a SwiftUI scroll view.
        guard window.occlusionState.contains(.visible), let content = window.contentView else { return false }
        return convert(bounds, to: content).intersects(content.bounds)
        #endif
    }

    #if canImport(UIKit)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        restart()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutFrame()
    }
    #else
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }

    override func layout() {
        super.layout()
        layoutFrame()
    }
    #endif
}

// MARK: - Over a still picture

/// Where the bytes of a GIF come from; the id tells one from another.
struct GIFSource {
    let id: String
    let load: @MainActor () async -> Data?

    /// The item of a message, once it is here. Nil for anything that is not a GIF.
    @MainActor
    init?(item: [String: Any]) {
        guard Self.isGIF(item), let media = MediaLoader<Data>.Descriptor(item: item) else { return nil }
        id = media.mediaId
        load = {
            try? await MediaManager.shared.downloadAndDecryptMedia(
                mediaId: media.mediaId, mediaUrl: media.mediaUrl, mediaKey: media.mediaKey)
        }
    }

    init?(attachment: MediaAttachment) {
        guard attachment.isAnimated else { return nil }
        id = attachment.id.uuidString
        load = { attachment.originalData }
    }

    static func isGIF(_ item: [String: Any]) -> Bool {
        (item["mediaType"] as? String)?.lowercased() == "image/gif"
    }

    /// A plaintext copy of a GIF that is already on this device, for sharing and saving: the
    /// decoded picture has one frame.
    @MainActor
    static func localFile(for item: [String: Any]) -> URL? {
        guard isGIF(item), let mediaId = item["mediaId"] as? String,
              let data = MediaManager.shared.memoryCachedData(for: mediaId)
                ?? MediaManager.shared.loadFromDiskCache(mediaId: mediaId)
        else { return nil }
        return try? OpenedFiles.write(data, mediaId: mediaId, name: "image.gif")
    }
}

private struct PlaysGIF: ViewModifier {
    let source: GIFSource?
    let fills: Bool
    let maxPixelSize: Int
    let playsWhenAsked: Bool

    @Environment(\.accessibilityPlayAnimatedImages) private var playsAnimatedImages
    @State private var animation: GIFAnimation?

    private var id: String? { playsAnimatedImages || playsWhenAsked ? source?.id : nil }

    func body(content: Content) -> some View {
        content
            .overlay {
                if let animation, id != nil {
                    AnimatedImageView(animation: animation, fills: fills)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .task(id: id) {
                animation = nil
                guard id != nil, let data = await source?.load() else { return }
                let size = maxPixelSize
                let loaded = await Task.detached(priority: .userInitiated) {
                    GIFAnimation(data, maxPixelSize: size)
                }.value
                if !Task.isCancelled { animation = loaded }
            }
    }
}

extension View {
    /// Plays `source` over this still picture. `playsWhenAsked` is for a picture the person opened
    /// themselves: it plays there even with "Auto-Play Animated Images" off in Accessibility.
    func playsGIF(
        _ source: GIFSource?, fills: Bool, maxPixelSize: Int = ImageDownsampler.bubbleMaxPixelSize,
        playsWhenAsked: Bool = false
    ) -> some View {
        modifier(PlaysGIF(source: source, fills: fills, maxPixelSize: maxPixelSize, playsWhenAsked: playsWhenAsked))
    }
}
