//
//  VideoNoteBubbleView.swift
//  Construct Messenger
//
//  A video note in the transcript: a short video recorded in the chat, shown whole — never
//  cropped to a circle — playing muted on a loop while it is on screen. A tap expands it in place
//  and plays it with sound, the chat still around it (`VideoNotePlayback`); full screen is a
//  button on the expanded note. `decisions/video-notes-are-uncropped-and-expand.md`.
//
//  The inline loop plays a composition of the video track alone. A muted player still owns an
//  audio track, and with it a claim on the audio session; a note scrolling past must not pause
//  whatever the user is listening to.
//

import SwiftUI
import AVFoundation

struct VideoNoteBubbleView: View {
    let item: [String: Any]
    let message: TranscriptRow
    let itemIndex: Int
    let isPlaceholder: Bool
    let isSelected: Bool
    /// Opens the note in the gallery. Only from the expanded note's button, once the file is local.
    let onOpenFullScreen: () -> Void

    @Environment(\.containerWidth) private var containerWidth
    private var playback = VideoNotePlayback.shared

    @State private var videoURL: URL?
    @State private var poster: PlatformImage?
    @State private var isOnScreen = false
    @State private var isDownloading = false
    @State private var downloadProgress: Double = 0
    @State private var isMissingMedia = false
    /// What was said, recognised on this device (`message.transcript`, as for voice).
    @State private var transcript: String?
    @State private var isTranscribing = false
    @State private var showsTranscript = true

    private var key: VideoNotePlayback.Key { .init(messageId: message.id, itemIndex: itemIndex) }
    private var isExpanded: Bool { playback.expanded == key }

    private var size: CGSize {
        let width = isExpanded
            ? ChatUIConstants.VideoNote.expandedWidth(in: containerWidth)
            : ChatUIConstants.VideoNote.width
        var aspect = ChatUIConstants.VideoNote.aspectRatio
        if let w = item["width"] as? Int, let h = item["height"] as? Int, w > 0, h > 0 {
            aspect = CGFloat(w) / CGFloat(h)
        }
        return CGSize(width: width, height: width / aspect)
    }

    private var isUploading: Bool { isPlaceholder && message.deliveryStatus == .sending }

    var body: some View {
        VStack(alignment: .leading, spacing: ChatUIConstants.Bubble.stackSpacing) {
            card
            if showsTranscript, let transcript, !transcript.isEmpty {
                Text(transcript)
                    .messageFont()
                    .foregroundColor(Color.CT.text)
                    .frame(width: size.width, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .onAppear { transcript = message.transcript }
    }

    private var card: some View {
        ZStack {
            if let poster {
                Image(platformImage: poster).resizable().scaledToFill()
            } else {
                Rectangle().fill(Color.CT.bgMsg)
            }
            if isExpanded, let player = playback.player {
                PlayerLayerView(player: player)
            } else if let videoURL, isOnScreen {
                LoopingVideoView(url: videoURL)
            }
            centerGlyph
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: ChatUIConstants.Media.cornerRadius, style: .continuous))
        .overlay(alignment: .bottom) { if isExpanded { playingControls } }
        .overlay(alignment: .bottomLeading) { if !isUploading, !isExpanded { chip } }
        .overlay(alignment: .topLeading) { if isExpanded { fullScreenButton } }
        .animation(.spring(duration: ChatUIConstants.VideoNote.expandDuration), value: isExpanded)
        .overlay(
            RoundedRectangle(cornerRadius: ChatUIConstants.Media.cornerRadius, style: .continuous)
                .stroke(isSelected ? Color.CT.accent : Color.clear,
                        lineWidth: ChatUIConstants.Media.selectionStrokeWidth)
        )
        .contentShape(Rectangle())
        .onTapGesture { open() }
        .onAppear {
            isOnScreen = true
            loadPoster()
            videoURL = MediaVideoCache.shared.url(for: message.id, at: itemIndex)
            if videoURL == nil, shouldFetchWithoutAsking { fetch(thenPlay: false) }
        }
        .onDisappear {
            isOnScreen = false
            // Scrolled out of view: nobody is watching, so stop and fold back.
            playback.collapse(ifShowing: key)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NSLocalizedString("video_note", comment: "A video note in the transcript"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text(LocalizedStringKey("video_note_full_screen"))) { openFullScreen() }
        // After the element above, so VoiceOver reaches it on its own.
        .overlay(alignment: .topTrailing) { if !isPlaceholder, !isMissingMedia { transcriptButton } }
    }

    // MARK: Transcript

    /// Recognise the note's speech, or show / hide what was recognised. On this device only
    /// (`VoiceTranscriptionService`), from the decrypted file.
    @ViewBuilder
    private var transcriptButton: some View {
        let has = transcript?.isEmpty == false
        if has || VoiceTranscriptionService.shared.isAvailable {
            Button {
                if has { showsTranscript.toggle() } else { transcribe() }
            } label: {
                Group {
                    if isTranscribing {
                        ProgressView().tint(Color.CT.onMedia)
                    } else {
                        Image(systemName: has && showsTranscript ? "captions.bubble.fill" : "captions.bubble")
                            .font(CTIcon.font(CTIcon.row, weight: .regular))
                            .foregroundColor(Color.CT.onMedia)
                    }
                }
                .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                .background(Color.CT.mediaScrim, in: Circle().inset(by: CTLayout.inlinePad))
            }
            .buttonStyle(.plain)
            .disabled(isTranscribing)
            .accessibilityLabel(Text(LocalizedStringKey(
                has ? (showsTranscript ? "stt_hide_transcript" : "stt_show_transcript") : "stt_transcribe_button"
            )))
        }
    }

    private func transcribe() {
        guard !isTranscribing else { return }
        isTranscribing = true
        Task {
            defer { isTranscribing = false }
            do {
                let url = try await MediaVideoFile.fetch(item: item, messageId: message.id, itemIndex: itemIndex)
                await MainActor.run { videoURL = url }
                let audio = try await MediaVideoFile.speech(of: url)
                // The stored text, not the held row's: the write lands in another context and
                // reaches this one on its next merge.
                transcript = try await VoiceTranscriptionService.shared.transcribe(
                    audioData: audio, messageId: message.id
                )
                showsTranscript = true
            } catch {
                Log.error("Video note transcription failed: \(error)", category: "VideoNoteBubbleView")
                ErrorRouter.shared.report(error, context: "transcription")
            }
        }
    }

    // MARK: Overlays

    /// While expanded: how far along, and the speed. A tap on the card pauses and resumes.
    private var playingControls: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { playback.cycleRate() } label: {
                    Text(Self.rateLabel(playback.rate))
                        .font(CTFont.badge)
                        .monospacedDigit()
                        .foregroundColor(Color.CT.onMedia)
                        .padding(.horizontal, ChatUIConstants.VideoNote.chipHorizontalPadding)
                        .padding(.vertical, ChatUIConstants.VideoNote.chipVerticalPadding)
                        .background(Color.CT.mediaBadge,
                                    in: RoundedRectangle(cornerRadius: ChatUIConstants.Media.badgeCornerRadius, style: .continuous))
                        .frame(minWidth: CTLayout.hitTarget, minHeight: CTLayout.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(LocalizedStringKey("playback_speed")))
                .accessibilityValue(Text(Self.rateLabel(playback.rate)))
            }
            ProgressView(value: playback.progress)
                .progressViewStyle(.linear)
                .tint(Color.CT.onMedia)
                .padding(.horizontal, CTLayout.inlinePad)
                .padding(.bottom, CTLayout.inlinePad)
        }
    }

    private var fullScreenButton: some View {
        Button { openFullScreen() } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(CTIcon.font(CTIcon.row, weight: .regular))
                .foregroundColor(Color.CT.onMedia)
                .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                .background(Color.CT.mediaScrim, in: Circle().inset(by: CTLayout.inlinePad))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey("video_note_full_screen")))
    }

    static func rateLabel(_ rate: Float) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : String(format: "%.1f×", rate)
    }

    /// Duration, and that the sound is off here — a tap plays it with sound.
    private var chip: some View {
        HStack(spacing: ChatUIConstants.VideoNote.chipSpacing) {
            Image(systemName: "speaker.slash.fill")
                .font(CTIcon.font(CTIcon.caption, weight: .regular))
            if let d = item["duration"] as? Double, d > 0 {
                Text(formatMediaDuration(d)).monospacedDigit()
            }
        }
        .font(CTFont.badge)
        .foregroundColor(Color.CT.onMedia)
        .padding(.horizontal, ChatUIConstants.VideoNote.chipHorizontalPadding)
        .padding(.vertical, ChatUIConstants.VideoNote.chipVerticalPadding)
        .background(Color.CT.mediaBadge,
                    in: RoundedRectangle(cornerRadius: ChatUIConstants.Media.badgeCornerRadius, style: .continuous))
        .padding(CTLayout.inlinePad)
    }

    @ViewBuilder
    private var centerGlyph: some View {
        if isUploading {
            // `UploadRing` is over the card.
            EmptyView()
        } else if isMissingMedia {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(CTIcon.font(CTIcon.nav, weight: .semibold))
                .foregroundColor(Color.CT.danger)
                .accessibilityLabel(NSLocalizedString("media_unavailable", comment: ""))
        } else if isDownloading {
            TransferRing(fraction: downloadProgress) {
                guard let mediaId = item["mediaId"] as? String else { return }
                MediaManager.shared.downloads.stop(mediaId)
            }
        } else if isExpanded, playback.isPaused {
            Image(systemName: "play.fill")
                .font(CTIcon.font(CTIcon.overlay, weight: .regular))
                .foregroundColor(Color.CT.onMedia)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        } else if videoURL == nil {
            Image(systemName: "arrow.down.circle.fill")
                .font(CTIcon.font(CTIcon.overlay, weight: .regular))
                .foregroundColor(Color.CT.onMedia)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        }
    }

    // MARK: Loading

    /// A note is small (seconds of 720p HEVC), but the user's auto-download setting still decides.
    private var shouldFetchWithoutAsking: Bool {
        guard !isPlaceholder, !isMissingMedia else { return false }
        if let mediaId = item["mediaId"] as? String, MediaManager.shared.downloads.wasStopped(mediaId) { return false }
        let reachability = NetworkReachabilityManager.shared
        return MediaAutoDownloadPolicy.shouldFetchOnArrival(
            setting: MediaAutoDownloadPolicy.current(),
            sizeBytes: Int64((item["size"] as? Int) ?? 0),
            isExpensive: reachability.isExpensive,
            isConstrained: reachability.isConstrained
        )
    }

    private func loadPoster() {
        if let cached = MediaImageCache.shared.paintable(for: message.id, at: itemIndex) {
            poster = cached
        } else if let data = MediaManager.shared.retrieveThumbnail(for: message.id, at: itemIndex),
                  let image = PlatformImage(data: data) {
            poster = image
        } else if let hash = item["blurhash"] as? String, !hash.isEmpty {
            // A blurhash is a few colours; a tiny decode is all of it.
            poster = BlurHash.decode(hash, size: ChatUIConstants.VideoNote.blurDecodeSize)
        }
    }

    private func open() {
        guard !isPlaceholder, !isMissingMedia else { return }
        if let videoURL { playback.tap(key, url: videoURL) } else { fetch(thenPlay: true) }
    }

    private func openFullScreen() {
        guard !isPlaceholder, !isMissingMedia, videoURL != nil else { return }
        // The gallery has its own player; two would play over each other.
        playback.collapse()
        onOpenFullScreen()
    }

    private func fetch(thenPlay: Bool) {
        guard !isDownloading else { return }
        isDownloading = true
        downloadProgress = 0
        let total = Double((item["size"] as? Int) ?? 0)
        Task {
            do {
                let url = try await MediaVideoFile.fetch(
                    item: item, messageId: message.id, itemIndex: itemIndex
                ) { received in
                    guard total > 0 else { return }
                    let fraction = min(0.99, Double(received) / total)
                    Task { @MainActor in downloadProgress = fraction }
                }
                await MainActor.run {
                    videoURL = url
                    isDownloading = false
                    if thenPlay { playback.tap(key, url: url) }
                }
            } catch {
                let disposition = MediaLoadFailurePolicy.disposition(for: error)
                await MainActor.run {
                    isDownloading = false
                    isMissingMedia = disposition == .permanentlyUnavailable
                }
            }
        }
    }
}

// MARK: - Video file

/// A media item's video as a local file — what a player needs. Cache-first: the decrypted bytes
/// come from `downloadAndDecryptMedia`, which checks memory and disk before the network, and the
/// file is remembered in `MediaVideoCache` for the message and item.
enum MediaVideoFile {
    /// Whether the video plays without the network: a file already made for this message, or its
    /// bytes in the media cache — where a sent video lands at upload (`cacheSentMedia`) and a
    /// received one after its first download. A bubble shows play for it, not download: the
    /// sender's own video showed a download arrow until 2026-10-14, as did any video after a
    /// relaunch emptied the in-memory `MediaVideoCache`.
    @MainActor
    static func isLocal(item: [String: Any], messageId: String, itemIndex: Int) -> Bool {
        if MediaVideoCache.shared.url(for: messageId, at: itemIndex) != nil { return true }
        guard let mediaId = item["mediaId"] as? String, !mediaId.isEmpty else { return false }
        return MediaManager.hasOnDiskFile(mediaId: mediaId)
    }

    /// The fields of a media item that `fetch` reads, as plain values that can leave the main actor.
    private struct Source: Sendable {
        let mediaId: String?
        let mediaUrl: String?
        let mediaKey: Data?
        let mediaType: String?

        init(item: [String: Any]) {
            mediaId = item["mediaId"] as? String
            mediaUrl = item["mediaUrl"] as? String
            mediaKey = (item["mediaKey"] as? String).flatMap { Data(base64Encoded: $0) }
            mediaType = item["mediaType"] as? String
        }
    }

    @MainActor
    static func fetch(
        item: [String: Any],
        messageId: String,
        itemIndex: Int,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> URL {
        try await fetch(source: Source(item: item), messageId: messageId, itemIndex: itemIndex, onProgress: onProgress)
    }

    private static func fetch(
        source: Source,
        messageId: String,
        itemIndex: Int,
        onProgress: (@Sendable (Int64) -> Void)?
    ) async throws -> URL {
        if let cached = await MainActor.run(body: { MediaVideoCache.shared.url(for: messageId, at: itemIndex) }) {
            return cached
        }
        guard let mediaId = source.mediaId,
              let mediaUrl = source.mediaUrl,
              let mediaKey = source.mediaKey
        else { throw MediaUploadError.uploadFailed("Video descriptor incomplete") }

        let data = try await MediaManager.shared.downloadAndDecryptMedia(
            mediaId: mediaId, mediaUrl: mediaUrl, mediaKey: mediaKey, onProgress: onProgress
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(mediaFileExtension(for: source.mediaType))
        try data.write(to: url)
        await MainActor.run { MediaVideoCache.shared.store(url, for: messageId, at: itemIndex) }
        await GalleryVideoPage.cacheFirstFramePoster(from: url, messageId: messageId, itemIndex: itemIndex)
        return url
    }
}

extension MediaVideoFile {
    /// The audio of a video, as m4a — what the recognisers take. Stays on the device.
    static func speech(of url: URL) async throws -> Data {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: out) }
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A) else {
            throw MediaUploadError.uploadFailed("Cannot extract audio")
        }
        try await export.export(to: out, as: .m4a)
        return try Data(contentsOf: out)
    }
}

// MARK: - Muted loop

/// Plays `url`'s video track on a loop, with no audio track at all (see the file header).
struct LoopingVideoView: View {
    let url: URL
    @State private var player = AVQueuePlayer()
    @State private var looper: AVPlayerLooper?

    var body: some View {
        PlayerLayerView(player: player)
            .task(id: url) {
                guard let item = await Self.silentItem(for: url) else { return }
                // Scrolled away while the tracks loaded: onDisappear has already cleared up,
                // and a looper made now would outlive it.
                guard !Task.isCancelled else { return }
                player.isMuted = true
                player.preventsDisplaySleepDuringVideoPlayback = false
                looper = player.loop(item, replacing: looper)
                player.play()
            }
            .onDisappear {
                player.pause()
                player.stopLooping(looper)
                looper = nil
            }
    }

    private static func silentItem(for url: URL) async -> AVPlayerItem? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration) else { return nil }
        let composition = AVMutableComposition()
        guard let copy = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              (try? copy.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)) != nil
        else { return nil }
        copy.preferredTransform = (try? await track.load(.preferredTransform)) ?? .identity
        return AVPlayerItem(asset: composition)
    }
}

extension AVQueuePlayer {
    /// Starts looping `item`, ending whatever loop this player had first. A second
    /// `AVPlayerLooper` over a queue still holding the first one's replicas throws
    /// `NSInvalidArgumentException` ("An AVPlayerItem can occupy only one position in a player's
    /// queue at a time") — the crash a video-note bubble hit from 0.22.5 to 0.26.16, when a
    /// cancelled load and its successor both made a looper for one player.
    func loop(_ item: AVPlayerItem, timeRange: CMTimeRange? = nil, replacing old: AVPlayerLooper?) -> AVPlayerLooper {
        stopLooping(old)
        if let timeRange {
            return AVPlayerLooper(player: self, templateItem: item, timeRange: timeRange)
        }
        return AVPlayerLooper(player: self, templateItem: item)
    }

    func stopLooping(_ looper: AVPlayerLooper?) {
        looper?.disableLooping()
        removeAllItems()
    }
}

#if canImport(UIKit)
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        view.playerLayer.player = player
    }
}
#else
struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}
#endif
