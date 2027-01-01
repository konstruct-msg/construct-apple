import SwiftUI

/// Canonical layout tokens for `ChatView` and every nested bubble / composer surface.
/// Prefer these over raw numbers. Radii always resolve through ``CTRadius``.
///
/// ## Radius rules (do not invent new values)
/// | Surface | Token | Why |
/// |---------|-------|-----|
/// | Text / system / file / profile bubbles | ``Bubble.cornerRadius`` → `CTRadius.control` (10) | Readable block, matches CTButton |
/// | Media / album tiles | ``Media.cornerRadius`` → same control | Align single + grid |
/// | Voice playback (any height / STT) | ``Voice.cornerRadius`` → `CTRadius.control` | Stable shape — no pill↔control jump on transcript |
/// | Composer text field (any height) | ``InputBar.cornerRadius`` → half of `controlHeight` | Stadium when 1-line; soft rect when multi — no jump |
/// | Attach circle / scroll FAB | pill (`CTRadius.pill`) | Fixed-height floating peers only |
enum ChatUIConstants {

    // MARK: - Typography

    enum Typography {
        /// Message text in a bubble and in the composer that fills it, on every platform — and the
        /// caption of a photo, video or file, which is message text too (12 in the chrome face
        /// until 2026-10-19, "too small" — owner). The macOS composer had its own 13 until
        /// 2026-10-14 and typed smaller than it sent.
        static let messageTextSize: CGFloat = 15
        /// Timestamp, edited label, delivery icons under a bubble group.
        static let metaSize: CGFloat = 10
        /// Load-more, secondary labels. Not a caption under media: that is `messageTextSize`.
        static let captionSize: CGFloat = 12
        /// System service lines, duration labels, reply-fallback copy.
        static let systemSize: CGFloat = 11
        /// Expanded voice STT transcript body.
        static let transcriptSize: CGFloat = 12
        /// Voice duration monospaced digit label.
        static let durationSize: CGFloat = 11
    }

    // MARK: - List / shell

    enum Shell {
        /// Default LazyVStack inter-row spacing (overridden per message by grouping).
        static let listSpacing: CGFloat = CTLayout.inlinePad
        /// Compact gap between consecutive messages from the same sender.
        static let withinGroupSpacing: CGFloat = 4
        /// Breathing room after the last message of a group (or sender change).
        static let betweenGroupSpacing: CGFloat = CTLayout.edgePad
        /// How long the transcript takes to settle: a new message sliding in, a status line closing.
        static let settleDuration: Double = 0.25
        /// After opening, the composer is still being measured: its height moving is not shown.
        static let openingDuration: Double = 1
        /// Clearance below the last bubble above the composer inset.
        static let messageBottomClearance: CGFloat = CTLayout.edgePad
        /// Horizontal inset around the floating composer.
        static let composerHorizontalPadding: CGFloat = CTLayout.inlinePad
        static let composerBottomPadding: CGFloat = CTLayout.inlinePad
        /// Room between the system bar and the first message. The bar itself is the safe area's.
        static let scrollContentTopPad: CGFloat = CTLayout.inlinePad
        /// Search and banner stack outer chrome.
        static let floatingChromeHorizontal: CGFloat = CTLayout.inlinePad
        static let floatingChromeSpacing: CGFloat = CTLayout.inlinePad
        /// Lift scroll-to-bottom FAB above variable-height composer glass.
        static let scrollToBottomLift: CGFloat = 100
        /// Outer pad for reply/edit aux bars and flood banners (inside glass stack).
        static let auxOuterPad: CGFloat = 4
    }

    // MARK: - Message bubbles (text / shared chrome)

    enum Bubble {
        /// Text bubbles, file cards, profile shares, voice-with-transcript.
        static let cornerRadius: CGFloat = CTRadius.control
        static let strokeWidth: CGFloat = 0.5
        static let selectionStrokeWidth: CGFloat = 2
        /// Hard cap for voice / media-adjacent bubbles.
        static let maxWidth: CGFloat = 360
        /// Fraction of container width available to a bubble column.
        static let maxWidthFraction: CGFloat = 0.7
        static let minColumnWidth: CGFloat = 120
        /// Fallback container width before geometry settles.
        static let defaultContainerWidth: CGFloat = 390
        /// Content padding inside a text / file bubble.
        static let horizontalPadding: CGFloat = CTLayout.edgePad
        static let verticalPadding: CGFloat = CTLayout.inlinePad
        /// Tighter top padding when a reply strip is already above the body.
        static let tightVerticalPadding: CGFloat = 4
        /// Stack gap between body lines / meta chips.
        static let stackSpacing: CGFloat = 4
        /// Horizontal gap between selection checkbox and bubble column.
        static let rowSpacing: CGFloat = CTLayout.inlinePad
        /// Opposite-side gutter so bubbles don't span full width.
        static let sideGutter: CGFloat = 60
        /// Accent bar on reply strip inside a bubble.
        static let replyAccentWidth: CGFloat = 2
        static let replyThumbnailSize: CGFloat = 40
        /// Compact compose-bar reply strip (was 36 — made the aux bar too tall).
        static let replyBarThumbnailSize: CGFloat = 28
        /// Horizontal inset on the timestamp / status row under a group.
        static let metaHorizontalPadding: CGFloat = 4
    }

    /// A sticker in the transcript: a floating image, no bubble chrome.
    enum Sticker {
        /// Display edge. The asset is 512 and shown at a third of it; Dynamic Type scaling of
        /// the image is a later decision, the emoji fallback scales now.
        static let size: CGFloat = 160
        /// The emoji rendered in the sticker's place when the pack is absent.
        static let fallbackEmojiSize: CGFloat = 96
    }

    /// Reaction badge on a bubble, and the full emoji picker.
    enum Reaction {
        static let badgeFontSize: CGFloat = 14
        static let badgePadH: CGFloat = 6
        static let badgePadV: CGFloat = 4
        /// How far the chip hangs below the bubble. Horizontal corner is
        /// ``badgeAlignment``. Must exceed ``Bubble.verticalPadding`` (8) and
        /// the last-line glyph height: a value of 8 left the heart sitting on
        /// "прикольный".
        static let badgeOverlap: CGFloat = 18

        /// Full-picker grid cell: the narrowest it gets, six to a row on a phone 390 pt wide or
        /// more. Sized for a thumb, not for the 44 pt minimum (owner, 2026-12-31): the grid is
        /// the whole screen's content.
        static let pickerCell: CGFloat = 52
        static let pickerEmojiSize: CGFloat = 40

        /// Timestamp lives on the author's side (sent = trailing). The like sits
        /// on the other corner so the two do not stack.
        static func badgeAlignment(isSentByMe: Bool) -> Alignment {
            isSentByMe ? .bottomLeading : .bottomTrailing
        }
    }

    enum PhotoEditor {
        /// The picture drawn while editing; the cut is made in the photo itself.
        static let previewSide: CGFloat = 2400
        /// Over what will be cut away.
        static let outsideOpacity = 0.6
        /// How far from an edge of the frame it is taken hold of.
        #if os(macOS)
        static let handleReach: CGFloat = 10
        #else
        static let handleReach: CGFloat = 24
        #endif
        /// The Mac's sheet, and the row under the photo, which would spread over all of it.
        static let sheetMin = CGSize(width: 560, height: 460)
        static let sheetIdeal = CGSize(width: 860, height: 680)
        static let controlsWidth: CGFloat = 520
    }

    /// The menu of a held message (`MessageMenuOverlay`).
    enum MessageMenu {
        static let holdDuration: TimeInterval = 0.35
        static let closeDuration: TimeInterval = 0.18
        /// Six reactions and the plus, 52 pt each on a phone 390 pt wide.
        static let barWidth: CGFloat = 400
        static let barHeight: CGFloat = 60
        static let emojiSize: CGFloat = 33
        static let titleSize: CGFloat = 16
        static let width: CGFloat = 270
        /// Over the blurred chat, so the message and the menu stand out.
        static let groundOpacity = 0.4
        /// Behind the reaction already set.
        static let currentOpacity = 0.35
        /// Behind the action under a sliding finger.
        static let slideOpacity = 0.12
        /// The reaction under a sliding finger.
        static let raisedScale: CGFloat = 1.35
        /// The Mac's row: for a pointer, so smaller than for a thumb.
        static let pointerCell: CGFloat = 40
        static let pointerEmojiSize: CGFloat = 26
        /// The reaction under the pointer.
        static let pointerRaisedScale: CGFloat = 1.15
    }

    /// Left to reply, right to edit; only the rightward action shares the direction of Back.
    enum BubbleSwipe {
        /// Leave the leading screen edge available to the interactive pop on iPhone.
        static let backEdgeWidth: CGFloat = CTLayout.hitTarget
        /// Horizontal travel must beat vertical by this factor. The old test was `h > v`,
        /// which any lazy diagonal satisfied.
        static let directionRatio: CGFloat = 1.5
        static let minimumDistance: CGFloat = 20
        /// The bubble follows the finger at half speed, capped here.
        static let maxOffset: CGFloat = 60
        /// Offset at which releasing commits the action (≈80pt of travel).
        static let commitOffset: CGFloat = 40
        /// Indicator fades in past this offset.
        static let indicatorThreshold: CGFloat = 10
    }

    // MARK: - Voice playback bubble

    enum Voice {
        /// Always matches text bubbles. Do not switch on transcript expand —
        /// pill↔control used to jump the outline when STT appeared.
        static let cornerRadius: CGFloat = CTRadius.control

        static let controlWidth: CGFloat = 38
        static let waveformHeight: CGFloat = 28
        static let durationWidth: CGFloat = 34
        static let toggleSize: CGFloat = 20
        static let playerSpacing: CGFloat = CTLayout.inlinePad
        static let horizontalPadding: CGFloat = CTLayout.chromeGap
        static let verticalPadding: CGFloat = CTLayout.inlinePad
        static let strokeWidth: CGFloat = 0.5

        static var shape: RoundedRectangle {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        }
    }

    // MARK: - Media / album

    enum Media {
        static let cornerRadius: CGFloat = CTRadius.control
        static let badgeCornerRadius: CGFloat = CTRadius.badge
        static let captionTopPadding: CGFloat = 2
        static let failureStackSpacing: CGFloat = CTLayout.edgePad
        /// Progress chip over a video poster while downloading.
        static let overlayChipRadius: CGFloat = CTLayout.edgePad
        static let playButtonSize: CGFloat = 54
        static let albumTileGap: CGFloat = 2
        static let selectionStrokeWidth: CGFloat = 2
        /// The longest side an animated picture's frames are decoded at: in an album tile, on the full screen.
        static let albumTilePixels = 512
        static let viewerAnimationPixels = 2048
    }

    /// How far a file is on its way (`TransferRing`).
    enum TransferRing {
        static let lineWidth: CGFloat = 3
        static let inset: CGFloat = 5
        static let trackOpacity: Double = 0.25
        /// The arc that turns while how far is not known.
        static let turningArc: Double = 0.25
        static let turnDuration: TimeInterval = 1
        static let fillDuration: TimeInterval = 0.2
        /// The cross inside, of the ring's diameter.
        static let crossShare: CGFloat = 0.3
        /// In a row of text: a file, a track.
        static let rowDiameter: CGFloat = CTIcon.overlay
    }

    /// A video note in the transcript (`VideoNoteBubbleView`).
    enum VideoNote {
        /// Narrower than a photo (`MediaPreviewLayout.maxWidth` 260): it is a message, not a
        /// picture to look at, and at 3:4 it already stands taller than a photo row.
        static let width: CGFloat = 200
        /// Expanded in place while it plays with sound: the row less the opposite side's gutter
        /// and the edge padding, so the chat stays visible beside and around it.
        static func expandedWidth(in containerWidth: CGFloat) -> CGFloat {
            let container = containerWidth.isFinite && containerWidth > 0
                ? containerWidth : Bubble.defaultContainerWidth
            return min(maxExpandedWidth, max(width, container - Bubble.sideGutter - 2 * CTLayout.edgePad))
        }
        /// An iPad row is wide; past this the note is a poster, not a message.
        static let maxExpandedWidth: CGFloat = 480
        static let expandDuration: TimeInterval = 0.35
        /// The recorded shape. A note from a client that did not record 3:4 keeps its own.
        static let aspectRatio: CGFloat = 3.0 / 4.0
        static let chipSpacing: CGFloat = 4
        static let chipHorizontalPadding: CGFloat = 6
        static let chipVerticalPadding: CGFloat = 3
        static let blurDecodeSize = CGSize(width: 24, height: 32)

        // Recording (`VideoNoteRecordingView`)
        /// The chat stays readable behind the viewfinder — you see whom you are recording for.
        static let recordingDim: Double = 0.6
        static let viewfinderMaxWidth: CGFloat = 320
        static let recordDotSize: CGFloat = 8

        // Review and trim while paused (`VideoNoteReviewView`)
        static let trimBarHeight: CGFloat = 44
        static let trimHandleWidth: CGFloat = 14
        static let trimFrameCount = 8
        static let trimFrameSize = CGSize(width: 96, height: 96)
        /// A note shorter than this is not worth sending; the handles stop here.
        static let trimMinimumDuration: Double = 1
        static let trimCutDim: Double = 0.6
        static let trimGripInset: CGFloat = 10

        // The mic ↔ camera switch on a long press (`MicModeButton`) — the one gesture, shared
        // with the call button (`HoldSwitch`).
        static let switchPressDelay = HoldSwitch.pressDelay
        static let switchSegmentLength = HoldSwitch.segmentLength
        static let switchCancelMargin = HoldSwitch.cancelMargin
    }

    /// Hold a button, slide to a choice, let go: the composer's mic ↔ camera (`MicModeButton`)
    /// and the header's action palette (`ChatActionButton`). One gesture, so one hold delay.
    enum HoldSwitch {
        static let pressDelay: Duration = .milliseconds(350)
        /// Length of each segment along the direction the switch opens; it is two of them.
        static let segmentLength: CGFloat = 52
        /// How far past the switch a finger may drift and still choose; beyond it, release cancels.
        static let cancelMargin: CGFloat = 44
    }

    // MARK: - Reply focus (soft dim, not Apple-style isolation)

    /// When the user is composing a reply or peeks a reply chain, non-focused
    /// bubbles fade slightly. Layout and hit-testing stay unchanged — only opacity.
    /// Idle chat is unaffected (`replyFocusIds` empty → full opacity).
    enum ReplyFocus {
        /// Other messages while focus is active. ~0.5 keeps CT density readable;
        /// Apple Messages goes much lower (almost isolation).
        static let dimmedOpacity: Double = 0.48
        static let focusedOpacity: Double = 1.0
        static let animationDuration: Double = 0.22
        /// Auto-clear for strip-tap “peek” when not also composing a reply.
        static let peekHoldNanoseconds: UInt64 = 2_500_000_000
    }

    // MARK: - Composer input bar

    enum InputBar {
        /// Fixed for all field heights: half of single-line control height.
        /// One-line bar looks stadium-like; multi-line stays the same family (no
        /// pill↔control jump). Does not clamp to height/2 so tall text is not oval-clipped.
        static let cornerRadius: CGFloat = CTLayout.controlHeight / 2
        /// Target single-line control height (attach / send / scroll FAB) — **and** the voice
        /// recording / preview bars, which replace this row in place.
        ///
        /// The voice bars had their own `voiceChromeHeight = 52` against this row's 42, plus 8pt
        /// of vertical padding above and below. So starting a recording grew the composer band by
        /// 26pt and the capsule sat 13pt above where the input capsule had been — it looked like
        /// the bar jumped, because it did. One height for one band; the bar swaps the row's
        /// contents, not its geometry.
        static let height: CGFloat = CTLayout.controlHeight
        static let horizontalPadding: CGFloat = CTLayout.edgePad
        /// Leading inset inside the text field capsule.
        static let textLeadingPad: CGFloat = CTLayout.sectionGap
        static let textVerticalPad: CGFloat = 11
        /// Spacing between attach circle and text capsule.
        static let attachFieldGap: CGFloat = CTLayout.chromeGap
        /// Outer horizontal pad of the attach+field row.
        static let rowOuterPad: CGFloat = 4
        /// Gap between reply/edit aux bar and the attach+field row.
        static let auxBarGap: CGFloat = CTLayout.inlinePad
        /// Voice bar height is `height` — see the note there. No separate constant: the two are
        /// the same measurement, and while they were two values one of them was free to drift.
    }
}
