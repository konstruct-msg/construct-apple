//
//  FileAttachmentBubbleView.swift
//  Construct Messenger
//
//  Created by Maxim Eliseyev on 13.12.2025.
//

import AVFoundation
import AVKit
import QuickLook
import SwiftUI
import Combine

#if canImport(UIKit)
import UIKit
#endif

struct FileAttachmentBubbleView: View {
    let fileContent: FileMessageContent
    let isSentByMe: Bool
    /// The message these files are, for the now-playing banner.
    var source: PlaybackSource? = nil

    @State private var downloadedURLs: [String: URL] = [:] // mediaId → temp file URL
    /// The downloads under way, by media id, and how far each is.
    @State private var downloading: [String: Double] = [:]
    @State private var previewURL: URL?
    @State private var videoPlayerURL: URL? // drives full-screen video player
    @State private var videoThumbnails: [String: PlatformImage] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: CTRadius.badge) {
            ForEach(fileContent.files, id: \.mediaId) { file in
                if isVideoFile(file.filename) {
                    videoRow(file)
                } else if MediaWireCodec.isAudio(mime: file.mediaType) {
                    AudioFileRow(
                        file: file,
                        isSentByMe: isSentByMe,
                        downloading: downloading[file.mediaId],
                        stop: { stop(file) },
                        source: source.map { PlaybackSource(chatId: $0.chatId, messageId: $0.messageId, fileName: file.filename) },
                        load: { try await loadAudio(file) },
                        open: { openOrDownload(file) }
                    )
                    #if os(macOS)
                    .contextMenu { saveAsButton(file) }
                    #endif
                } else {
                    fileRow(file)
                }
            }
            if !fileContent.caption.isEmpty {
                CaptionText(caption: fileContent.caption)
                    .messageFont()
                    .foregroundColor(isSentByMe ? Color.CT.outMsgText : Color.CT.text)
                    .padding(.top, 2)
            }
        }
        .padding(ChatUIConstants.Bubble.horizontalPadding)
        .background(CTMessageBubbleTheme.background(isSentByMe: isSentByMe))
        // Control radius — not Capsule: multi-file stacks would oval-clip like voice+transcript.
        .clipShape(CTShape.control())
        .overlay(
            CTShape.control().stroke(
                Color.CT.noise,
                lineWidth: ChatUIConstants.Bubble.strokeWidth
            )
        )
        .quickLookPreview($previewURL)
        #if canImport(UIKit)
        .fullScreenCover(item: Binding(
            get: { videoPlayerURL.map { VideoPlayerItem(url: $0) } },
            set: { if $0 == nil { videoPlayerURL = nil } }
        )) { item in
            VideoPlayerView(url: item.url)
                .ignoresSafeArea()
        }
        #elseif os(macOS)
        .sheet(item: Binding(
            get: { videoPlayerURL.map { VideoPlayerItem(url: $0) } },
            set: { if $0 == nil { videoPlayerURL = nil } }
        )) { item in
            MacVideoPlayerSheet(url: item.url) { videoPlayerURL = nil }
        }
        #endif
    }

    // MARK: - Video Row

    @ViewBuilder
    private func videoRow(_ file: FileMessageContent.FileEntry) -> some View {
        Button { openOrDownloadVideo(file) } label: {
            ZStack(alignment: .center) {
                // Thumbnail or placeholder
                Group {
                    if let thumb = videoThumbnails[file.mediaId] {
                        Image(platformImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Color.CT.mediaGround.opacity(0.6))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 180)
                .clipped()
                .clipShape(CTShape.control())
                .overlay(
                    CTShape.control().stroke(
                        Color.CT.noise,
                        lineWidth: ChatUIConstants.Bubble.strokeWidth
                    )
                )

                // Play / Download overlay
                if downloading[file.mediaId] == nil {
                    ZStack {
                        Rectangle()
                            .fill(Color.CT.mediaBadge)
                            .frame(
                                width: ChatUIConstants.Media.playButtonSize,
                                height: ChatUIConstants.Media.playButtonSize
                            )
                        Image(systemName: downloadedURLs[file.mediaId] != nil
                              ? "play.circle.fill"
                              : "arrow.down.circle.fill")
                            .font(CTIcon.font(CTIcon.overlay, weight: .semibold))
                            .foregroundStyle(Color.CT.onMedia)
                            .accessibilityHidden(true)
                    }
                }

                // Duration / size badge
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                            .font(CTFont.mono(10))
                            .foregroundColor(Color.CT.onMedia)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Color.CT.mediaGround.opacity(0.5))
                            .padding(6)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 180)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Over the button, not in its label: a button inside another is not reliably tapped.
        .overlay {
            if let fraction = downloading[file.mediaId] {
                TransferRing(fraction: fraction, stop: { stop(file) })
            }
        }
        #if os(macOS)
        .contextMenu { saveAsButton(file) }
        #endif
    }

    @ViewBuilder
    private func fileRow(_ file: FileMessageContent.FileEntry) -> some View {
        Button {
            openOrDownload(file)
        } label: {
            HStack(spacing: CTLayout.chromeGap) {
                Image(systemName: symbolName(for: file.filename))
                    .font(CTIcon.font(CTIcon.navLg, weight: .regular))
                    .foregroundStyle(isSentByMe ? Color.CT.outMsgText : Color.CT.accent)
                    .frame(width: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(file.filename)
                        .font(CTFont.ui(13, weight: .medium))
                        .foregroundColor(isSentByMe ? Color.CT.outMsgText : Color.CT.text)
                        .lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                        .font(CTFont.mono(ChatUIConstants.Typography.systemSize))
                        .foregroundColor(isSentByMe ? Color.CT.outMsgText.opacity(0.7) : Color.CT.textDim)
                }

                Spacer()

                if downloading[file.mediaId] != nil {
                    // The ring's place.
                    Color.clear.frame(width: ChatUIConstants.TransferRing.rowDiameter, height: 1)
                } else if downloadedURLs[file.mediaId] != nil {
                    Image(systemName: "checkmark.circle.fill")
                        .font(CTFont.body)
                        .foregroundColor(isSentByMe ? Color.CT.outMsgText.opacity(0.8) : Color.CT.accent)
                } else {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(CTFont.body)
                        .foregroundColor(isSentByMe ? Color.CT.outMsgText.opacity(0.8) : Color.CT.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if let fraction = downloading[file.mediaId] {
                TransferRing(
                    fraction: fraction,
                    diameter: ChatUIConstants.TransferRing.rowDiameter,
                    color: isSentByMe ? Color.CT.outMsgText : Color.CT.accent,
                    ground: .clear,
                    stop: { stop(file) }
                )
            }
        }
        #if os(macOS)
        .contextMenu { saveAsButton(file) }
        #endif
    }

    #if os(macOS)
    private func saveAsButton(_ file: FileMessageContent.FileEntry) -> some View {
        Button { saveAs(file) } label: {
            Label(NSLocalizedString("save_as", comment: ""), systemImage: "square.and.arrow.down")
        }
    }

    /// Write a copy where the person chooses. The file is downloaded first if it has not been
    /// opened yet; cancelling the panel is not an error.
    private func saveAs(_ file: FileMessageContent.FileEntry) {
        guard downloading[file.mediaId] == nil else { return }
        Task { @MainActor in
            do {
                let url: URL
                if let cached = downloadedURLs[file.mediaId] {
                    url = cached
                } else {
                    downloading[file.mediaId] = 0
                    defer { downloading[file.mediaId] = nil }
                    url = try await downloadFile(file)
                    downloadedURLs[file.mediaId] = url
                }
                if MediaSaver.export(fileAt: url, suggestedName: file.filename) == .failed {
                    Log.error("File save failed (media \(file.mediaId.prefix(8))…)", category: "FileAttachment")
                }
            } catch {
                Log.error("File download failed: \(error)", category: "FileAttachment")
            }
        }
    }
    #endif

    private func openOrDownload(_ file: FileMessageContent.FileEntry) {
        if let url = downloadedURLs[file.mediaId] {
            previewURL = url
            return
        }
        guard downloading[file.mediaId] == nil else { return }
        downloading[file.mediaId] = 0

        Task {
            do {
                let url = try await downloadFile(file)
                await MainActor.run {
                    downloadedURLs[file.mediaId] = url
                    downloading[file.mediaId] = nil
                    previewURL = url
                }
            } catch {
                await MainActor.run {
                    downloading[file.mediaId] = nil
                    Log.error("File download failed: \(error)", category: "FileAttachment")
                }
            }
        }
    }

    private func openOrDownloadVideo(_ file: FileMessageContent.FileEntry) {
        if let url = downloadedURLs[file.mediaId] {
            videoPlayerURL = url
            return
        }
        guard downloading[file.mediaId] == nil else { return }
        downloading[file.mediaId] = 0

        Task {
            do {
                let url = try await downloadFile(file)
                await MainActor.run {
                    downloadedURLs[file.mediaId] = url
                    downloading[file.mediaId] = nil
                    videoPlayerURL = url
                }
                // Generate thumbnail in background after download
                #if canImport(UIKit)
                await generateVideoThumbnail(for: file.mediaId, url: url)
                #endif
            } catch {
                await MainActor.run {
                    downloading[file.mediaId] = nil
                    Log.error("Video download failed: \(error)", category: "FileAttachment")
                }
            }
        }
    }

    /// The track's bytes for the player, through the same download the row's other actions use.
    @MainActor
    private func loadAudio(_ file: FileMessageContent.FileEntry) async throws -> Data {
        if let url = downloadedURLs[file.mediaId] { return try Data(contentsOf: url) }
        downloading[file.mediaId] = 0
        defer { downloading[file.mediaId] = nil }
        let url = try await downloadFile(file)
        downloadedURLs[file.mediaId] = url
        return try Data(contentsOf: url)
    }

    private func stop(_ file: FileMessageContent.FileEntry) {
        MediaManager.shared.downloads.stop(file.mediaId)
    }

    /// Shared download helper — saves decrypted data to a stable temp file.
    private func downloadFile(_ file: FileMessageContent.FileEntry) async throws -> URL {
        let data = try await MediaManager.shared.downloadAndDecryptMedia(
            mediaId: file.mediaId,
            mediaUrl: file.mediaUrl,
            mediaKey: file.mediaKey,
            onProgress: { received in
                guard file.size > 0 else { return }
                let fraction = min(1, Double(received) / Double(file.size))
                Task { @MainActor in
                    // Not after it ended: the entry is what says it is under way.
                    if downloading[file.mediaId] != nil { downloading[file.mediaId] = fraction }
                }
            }
        )
        return try OpenedFiles.write(data, mediaId: file.mediaId, name: file.filename)
    }

    #if canImport(UIKit)
    private func generateVideoThumbnail(for mediaId: String, url: URL) async {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 600)
        do {
            let (cgImage, _) = try await gen.image(at: .zero)
            let thumb = UIImage(cgImage: cgImage)
            await MainActor.run { videoThumbnails[mediaId] = thumb }
        } catch {
            Log.debug("Video thumbnail failed: \(error)", category: "FileAttachment")
        }
    }
    #endif

    private func isVideoFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "avi", "mkv"].contains(ext)
    }
    
    /// The file type as a symbol. This was a bracketed word (`[pdf]`, `[♪]`) drawn in the
    /// accent colour, which is the same treatment the tappable download button had — so a
    /// type label and a control looked identical.
    private func symbolName(for filename: String) -> String { Self.symbolName(for: filename) }

    /// The symbol for a file by its extension; the upload placeholder draws the same one.
    static func symbolName(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        // The formats a file may be sent as audio in, from the list that admits them.
        if MessageSizeLimits.supportedAudioTypes.contains(ext) { return "waveform" }
        switch ext {
        case "pdf":                          return "doc.richtext"
        case "md", "markdown", "txt":        return "doc.text"
        case "zip", "gz", "tar", "7z":       return "doc.zipper"
        case "mp4", "mov", "m4v":            return "film"
        case "xlsx", "xls":                  return "tablecells"
        case "docx", "doc":                  return "doc"
        default:                             return "doc"
        }
    }
}

// MARK: - Video Player Support

/// A music file in a chat: played in place, at its own speed, by the player voice messages use —
/// so a track and a voice message never sound together. The name opens the system preview
/// (sharing, saving) as any other file does.
/// A music file: play, the native position slider, the time gone and left. The track goes to
/// the lock screen under its file name (`NowPlaying`).
private struct AudioFileRow: View {
    let file: FileMessageContent.FileEntry
    let isSentByMe: Bool
    /// How far the download under way is; `nil` when there is none.
    let downloading: Double?
    let stop: () -> Void
    let source: PlaybackSource?
    let load: () async throws -> Data
    let open: () -> Void

    @ObservedObject private var player = AudioPlayerService.shared
    @State private var data: Data?
    /// Where the slider is while a finger holds it; the seek lands when it lets go.
    @State private var scrub: Double?

    private var foreground: Color { isSentByMe ? Color.CT.outMsgText : Color.CT.text }
    private var secondary: Color { isSentByMe ? Color.CT.outMsgText.opacity(0.7) : Color.CT.textDim }
    private var tint: Color { isSentByMe ? Color.CT.outMsgText : Color.CT.accent }
    private var isActive: Bool { player.isActive(file.mediaId) }

    var body: some View {
        HStack(alignment: isActive ? .top : .center, spacing: CTLayout.chromeGap) {
            Group {
                if let downloading {
                    TransferRing(
                        fraction: downloading,
                        diameter: ChatUIConstants.TransferRing.rowDiameter,
                        color: tint,
                        ground: .clear,
                        stop: stop
                    )
                } else {
                    Button(action: toggle) {
                        Image(systemName: player.isPlaying(file.mediaId) ? "pause.circle.fill" : "play.circle.fill")
                            .font(CTIcon.font(CTIcon.overlay, weight: .regular))
                            .foregroundStyle(tint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(NSLocalizedString(
                        player.isPlaying(file.mediaId) ? "audio_pause" : "audio_play", comment: "")))
                }
            }
            .frame(width: CTIcon.overlay, height: CTIcon.overlay)

            VStack(alignment: .leading, spacing: 2) {
                Button(action: open) {
                    Text(file.filename)
                        .font(CTFont.ui(13, weight: .medium))
                        .foregroundColor(foreground)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isActive {
                    position
                } else {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                        .font(CTFont.mono(ChatUIConstants.Typography.systemSize))
                        .foregroundColor(secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var position: some View {
        let times = AudioPosition.times(fraction: scrub ?? player.progress, duration: player.totalDuration)
        Slider(
            value: Binding(get: { scrub ?? player.progress }, set: { scrub = $0 }),
            in: 0...1,
            onEditingChanged: { editing in
                guard !editing, let fraction = scrub else { return }
                seek(to: fraction)
                scrub = nil
            }
        )
        .controlSize(.small)
        .tint(tint)
        .accessibilityLabel(Text(NSLocalizedString("audio_position", comment: "")))
        .accessibilityValue(Text(formatMediaDuration(times.elapsed)))
        HStack {
            Text(formatMediaDuration(times.elapsed))
            Spacer(minLength: CTLayout.chromeGap)
            Text("−" + formatMediaDuration(times.remaining))
        }
        .font(CTFont.mono(ChatUIConstants.Typography.systemSize))
        .foregroundColor(secondary)
        .monospacedDigit()
    }

    private func seek(to fraction: Double) {
        guard let data else { return }
        player.seek(mediaId: file.mediaId, data: data, to: fraction, naturalRate: true, title: file.filename, source: source)
    }

    private func toggle() {
        if let data {
            player.togglePlay(mediaId: file.mediaId, data: data, naturalRate: true, title: file.filename, source: source)
            return
        }
        guard downloading == nil else { return }
        Task { @MainActor in
            do {
                let bytes = try await load()
                data = bytes
                player.togglePlay(mediaId: file.mediaId, data: bytes, naturalRate: true, title: file.filename, source: source)
            } catch {
                Log.error("Audio file download failed: \(error)", category: "FileAttachment")
            }
        }
    }
}

/// The two times under a track's slider, from where the slider stands.
enum AudioPosition {
    static func times(fraction: Double, duration: TimeInterval) -> (elapsed: TimeInterval, remaining: TimeInterval) {
        let total = max(duration, 0)
        let elapsed = min(max(fraction, 0), 1) * total
        return (elapsed, total - elapsed)
    }
}

private struct VideoPlayerItem: Identifiable {
    let id = UUID()
    let url: URL
}

#if canImport(UIKit)
private struct VideoPlayerView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = AVPlayer(url: url)
        MediaPlaybackAudio.activate()
        vc.player?.play()
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player?.pause()
        MediaPlaybackAudio.deactivate()
    }
}
#endif

#if os(macOS)
/// A downloaded video file, played in a resizable sheet. Esc closes it.
private struct MacVideoPlayerSheet: View {
    let url: URL
    let onClose: () -> Void
    @State private var player: AVPlayer?

    var body: some View {
        PlayerSurface(player: player)
            .frame(minWidth: 640, idealWidth: 960, minHeight: 400, idealHeight: 600)
            .background(Color.CT.mediaGround)
            .onAppear {
                let p = AVPlayer(url: url)
                player = p
                p.play()
            }
            .onDisappear { player?.pause() }
            .onExitCommand(perform: onClose)
    }
}
#endif
