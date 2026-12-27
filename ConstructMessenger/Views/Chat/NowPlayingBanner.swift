//
//  NowPlayingBanner.swift
//  Construct Messenger
//
//  The track that keeps playing: a card above the bars, on every screen, its own chat too.
//  Pause, position, stop, and for a voice message its speed; a tap on the name goes back to the
//  message. The bubble of a voice message has only start and stop (2026-12-27). The shape is the room
//  banner's from the room concept (deferred past release 1), so the room can take this place.
//

import SwiftUI

struct NowPlayingBanner: View {
    /// Opens the track's chat at its message.
    let onOpen: (PlaybackSource) -> Void

    @ObservedObject private var player = AudioPlayerService.shared

    init(onOpen: @escaping (PlaybackSource) -> Void) {
        self.onOpen = onOpen
    }

    /// Where a finger holds the position; the track moves there when it lifts.
    @State private var dragged: Double?

    private static let appearance = Animation.easeInOut(duration: 0.2)
    private static let accessibilityStep: TimeInterval = 5

    private var shownElapsed: TimeInterval { dragged.map { $0 * player.totalDuration } ?? player.elapsed }

    var body: some View {
        let shown = player.source != nil
        VStack(spacing: 0) {
            if shown, let source = player.source {
                card(source)
                    .padding(.horizontal, CTLayout.edgePad)
                    .padding(.vertical, CTSpace.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Self.appearance, value: shown)
    }

    private func card(_ source: PlaybackSource) -> some View {
        let playing = !player.isPaused
        return VStack(spacing: CTSpace.xs) {
            HStack(spacing: CTSpace.s) {
                Button {
                    _ = player.toggleCurrent()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(CTIcon.font(CTIcon.row, weight: .semibold))
                        .foregroundStyle(Color.CT.accent)
                        .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(NSLocalizedString(playing ? "audio_pause" : "audio_play", comment: "")))

                Button { onOpen(source) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.fileName ?? NSLocalizedString("voice_message", comment: ""))
                            .font(CTFont.ui(13, weight: .medium))
                            .foregroundStyle(Color.CT.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(chatName(source.chatId)) · \(formatMediaDuration(shownElapsed)) / \(formatMediaDuration(player.totalDuration))")
                            .font(CTFont.caption)
                            .foregroundStyle(Color.CT.textDim)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(NSLocalizedString("now_playing_open_hint", comment: "")))

                // Music plays at its own speed (`AudioPlayerService.playsAtNaturalRate`).
                if source.fileName == nil { rateButton }

                Button { player.stop() } label: {
                    Image(systemName: "xmark")
                        .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                        .foregroundStyle(Color.CT.textDim)
                        .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(NSLocalizedString("audio_stop", comment: "")))
            }
            PlaybackScrubber(progress: player.progress, dragged: $dragged) { fraction in
                _ = player.seekCurrent(to: fraction * player.totalDuration)
            }
            .padding(.horizontal, CTSpace.m)
            .accessibilityElement()
            .accessibilityLabel(Text(NSLocalizedString("audio_position", comment: "")))
            .accessibilityValue(Text(formatMediaDuration(player.elapsed)))
            .accessibilityAdjustableAction { direction in
                let step = Self.accessibilityStep * (direction == .increment ? 1 : -1)
                _ = player.seekCurrent(to: player.elapsed + step)
            }
        }
        .padding(.bottom, CTSpace.xs)
        .background(Color.CT.bgMsg, in: CTShape.control())
        .overlay(CTShape.control().stroke(Color.CT.accentDim, lineWidth: 1))
    }

    /// 1× → 1.25× → 1.5× → 2×, kept for every voice message after this one.
    private var rateButton: some View {
        Button { player.cycleRate() } label: {
            Text(PlaybackScrub.rateLabel(player.rate))
                .font(CTFont.ui(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color.CT.accent)
                .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(NSLocalizedString("voice_playback_speed", comment: "")))
        .accessibilityValue(Text(PlaybackScrub.rateLabel(player.rate)))
    }

    /// The person the chat is with, as the chat list names them.
    private func chatName(_ chatId: String) -> String {
        guard let peerId = ChatsLive.shared.chat(chatId)?.peerId else { return "" }
        return ContactsLive.shared.contact(peerId)?.resolvedDisplayName ?? DisplayNameGenerator.generate(from: peerId)
    }
}

/// How far the track is, as a line a finger or the pointer moves: a press goes there, a drag
/// follows, and the track is moved once, when it ends.
private struct PlaybackScrubber: View {
    let progress: Double
    @Binding var dragged: Double?
    let seek: (Double) -> Void

    private static let line: CGFloat = 3
    private static let knob: CGFloat = 11
    private static let touch: CGFloat = 24

    var body: some View {
        GeometryReader { geo in
            let x = geo.size.width * (dragged ?? progress)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.CT.textDim.opacity(0.35)).frame(height: Self.line)
                Capsule().fill(Color.CT.accent).frame(width: x, height: Self.line)
                Circle()
                    .fill(Color.CT.accent)
                    .frame(width: Self.knob, height: Self.knob)
                    .offset(x: min(max(x - Self.knob / 2, 0), geo.size.width - Self.knob))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { dragged = PlaybackScrub.fraction(at: $0.location.x, width: geo.size.width) }
                    .onEnded {
                        seek(PlaybackScrub.fraction(at: $0.location.x, width: geo.size.width))
                        dragged = nil
                    }
            )
        }
        .frame(height: Self.touch)
    }
}

/// The banner's arithmetic, apart from the view so a test can reach it.
enum PlaybackScrub {
    /// The point of the track under `x` on a line `width` wide, 0…1.
    static func fraction(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0, x.isFinite else { return 0 }
        return Double(min(max(x / width, 0), 1))
    }

    /// "1×", "1.25×", "1.5×", "2×".
    static func rateLabel(_ rate: Float) -> String {
        let number = rate == rate.rounded() ? String(Int(rate)) : String(format: "%g", rate)
        return number + "×"
    }
}
