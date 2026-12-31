//
//  TransferRing.swift
//  Construct Messenger
//
//  A file on its way, up or down: a ring that turns until the first bytes are counted and then
//  fills clockwise, with the way to stop it inside. No digits — they are read out instead.
//

import SwiftUI

/// What the ring shows of a transfer.
enum TransferArc: Equatable {
    /// How far is not known yet.
    case turning
    /// The filled part, up to the whole.
    case filled(Double)

    init(_ fraction: Double?) {
        guard let fraction, fraction > 0 else {
            self = .turning
            return
        }
        self = .filled(min(fraction, 1))
    }

    /// The part of the circle drawn.
    var length: Double {
        switch self {
        case .turning: return ChatUIConstants.TransferRing.turningArc
        case .filled(let fraction): return fraction
        }
    }

    /// For VoiceOver; empty while there is nothing to say.
    var spoken: String {
        guard case .filled(let fraction) = self else { return "" }
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }
}

struct TransferRing: View {
    /// `nil` or zero while how far is not known.
    let fraction: Double?
    var diameter: CGFloat = ChatUIConstants.Media.playButtonSize
    var color: Color = Color.CT.onMedia
    /// Behind the ring; over a picture it has to be told from any colour.
    var ground: Color = Color.CT.mediaScrim
    /// Stops the transfer; without it the ring only reports.
    var stop: (() -> Void)?

    private var arc: TransferArc { TransferArc(fraction) }

    var body: some View {
        if let stop {
            Button(action: stop) {
                ring
                    .overlay {
                        Image(systemName: "xmark")
                            .font(CTIcon.font(diameter * ChatUIConstants.TransferRing.crossShare, weight: .semibold))
                            .foregroundStyle(color)
                    }
                    .frame(minWidth: CTLayout.hitTarget, minHeight: CTLayout.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(LocalizedStringKey("cancel")))
            .accessibilityValue(Text(arc.spoken))
        } else {
            ring
                .accessibilityElement()
                .accessibilityLabel(Text(LocalizedStringKey("loading")))
                .accessibilityValue(Text(arc.spoken))
        }
    }

    private var ring: some View {
        // Turned by the clock, not by an animation started when the row appears: one of those
        // stood still after the row was drawn again (macOS, 2026-10-14).
        TimelineView(.animation(paused: arc != .turning)) { context in
            Circle()
                .trim(from: 0, to: arc.length)
                .stroke(color, style: StrokeStyle(lineWidth: ChatUIConstants.TransferRing.lineWidth, lineCap: .round))
                // A circle's path starts at three o'clock.
                .rotationEffect(.degrees(angle(at: context.date) - 90))
                .animation(.easeOut(duration: ChatUIConstants.TransferRing.fillDuration), value: arc)
        }
        // What is left to fill.
        .background(Circle().stroke(
            color.opacity(ChatUIConstants.TransferRing.trackOpacity), lineWidth: ChatUIConstants.TransferRing.lineWidth
        ))
        .padding(ChatUIConstants.TransferRing.inset)
        .frame(width: diameter, height: diameter)
        .background(ground, in: Circle())
    }

    private func angle(at date: Date) -> Double {
        guard arc == .turning else { return 0 }
        let turn = ChatUIConstants.TransferRing.turnDuration
        return date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: turn) / turn * 360
    }
}

/// Where a stopped download starts again: the arrow a file not here yet has.
struct TransferStart: View {
    let start: () -> Void

    var body: some View {
        Button(action: start) {
            Image(systemName: "arrow.down.circle.fill")
                .font(CTIcon.font(CTIcon.overlay, weight: .regular))
                .foregroundStyle(Color.CT.onMedia)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                .frame(minWidth: CTLayout.hitTarget, minHeight: CTLayout.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey("media_download")))
    }
}

/// A send whose files are still going up: the ring over its picture, and, for VoiceOver — which
/// hears a picture as one element and nothing inside it — how far it is and the way to stop it.
struct UploadRing: ViewModifier {
    let messageId: String
    let chatId: String
    let isUploading: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isUploading {
                TransferRing(
                    fraction: MediaUploadProgressTracker.shared.value(for: messageId),
                    stop: { PendingUploads.shared.cancel(messageId, inChat: chatId) }
                )
            }
        }
    }
}

struct UploadAccessibility: ViewModifier {
    let messageId: String
    let chatId: String
    let isUploading: Bool

    func body(content: Content) -> some View {
        if isUploading {
            content
                .accessibilityValue(Text(TransferArc(MediaUploadProgressTracker.shared.value(for: messageId)).spoken))
                .accessibilityAction(named: Text(LocalizedStringKey("cancel"))) {
                    PendingUploads.shared.cancel(messageId, inChat: chatId)
                }
        } else {
            content
        }
    }
}
