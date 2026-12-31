//
//  ChatTranscriptScrollView.swift
//  Construct Messenger
//
//  The transcript's scroll container, owned by us. PR-A2 of
//  `decisions/chat-transcript-uikit-scroll-container.md`.
//
//  One `UIScrollView`, one `UIHostingController`, and the same SwiftUI rows as before. Nothing
//  about `MessageBubble` changes: this is not a collection view, there are no cells, no reuse and
//  no self-sizing — those were the expensive parts of the rejected variant A, and none of them is
//  what we were missing.
//
//  What we were missing is one sentence SwiftUI cannot say: *keep the offset while the content
//  changes*. `TranscriptOffsetPolicy` says it; this file is the plumbing that applies it.
//

#if os(iOS)
import SwiftUI
import UIKit

/// A scroll view that says when it has laid out.
///
/// The offset decision has to run in the same layout pass as the content it reacts to. It used to
/// run one runloop turn later, from `DispatchQueue.main.async`, and that turn is a **presented
/// frame**: a fresh `UIScrollView` sits at offset 0, so opening a chat drew the oldest message and
/// then cut to the newest. Reported from device on 2026-08-21 as "you see the middle or the
/// beginning first, then a hard jump to the current messages".
final class TranscriptScrollView: UIScrollView {
    var onDidLayout: (() -> Void)?
    /// The controller of the rows inside — a child of the screen's controller while on screen.
    /// Until 2026-10-15 it was nobody's child: a row's document preview, video or emoji sheet was
    /// presented from a detached controller, which UIKit warns will become a hard exception
    /// (TODO 150).
    weak var rows: UIViewController?

    override func layoutSubviews() {
        super.layoutSubviews()
        onDidLayout?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let rows else { return }
        if window != nil, let screen = enclosingController() {
            guard rows.parent !== screen else { return }
            if rows.parent != nil { rows.willMove(toParent: nil); rows.removeFromParent() }
            screen.addChild(rows)
            rows.didMove(toParent: screen)
        } else if window == nil, rows.parent != nil {
            rows.willMove(toParent: nil)
            rows.removeFromParent()
        }
    }

    /// The nearest controller above this view — SwiftUI's for the screen. Looked up from the
    /// superview, so the rows' own controller below is never the answer.
    private func enclosingController() -> UIViewController? {
        var responder: UIResponder? = superview
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }
}

struct ChatTranscriptScrollView<Content: View>: UIViewRepresentable {

    /// Room for the composer. Part of the scrollable range rather than something the content has
    /// to leave space for a second time.
    var bottomInset: CGFloat
    /// How much of the top the bars cover. The content leaves room for it before the first row; a
    /// row a jump goes to has to clear it as well.
    var topInset: CGFloat = 0
    var mode: ChatViewport.Mode
    var layoutPrimed: Bool
    /// Where the anchor row sits, tagged with which row it is. Nil while following, before the row
    /// has reported once, or when the tag no longer matches the bound anchor.
    var anchor: TranscriptRowSample?
    /// A guest scroll waiting to be performed: search hit, reply parent, playing voice message.
    ///
    /// Carried as request + measurement together so the two cannot be read out of step. The
    /// measurement arrives a pass *after* the request — naming the target is what makes the row
    /// install a reporter — so an unmeasured request is the normal first state, not an error.
    var scrollTarget: TranscriptScrollTarget?
    /// Monotonic token for "take me to the newest message".
    ///
    /// The owned path has no `ScrollViewProxy` — `ChatTranscriptContainer` creates one and calls
    /// `onProxyReady`, this file does neither — so `ChatViewport.followExplicitly`'s
    /// `proxy?.scrollTo("bottom")` was a no-op from the day the flag went on. The jump control
    /// appeared, cleared its own flag, slid out on its `.move(edge: .trailing)` transition, and slid
    /// back when the next geometry tick recomputed the same distance. A token rather than a `Bool`
    /// so two taps in a row are two lands.
    var landRequest: Int
    /// The newest message. A change of it is an arrival, which slides in (`slide(by:in:)`).
    var lastRowId: String?

    /// The tail landed. Closes `layoutPrimed`, which is what stops the landing rule re-firing.
    var onLanded: () -> Void
    /// The guest scroll is over: the offset is on the row. Takes the reporter back off it.
    var onReachedScrollTarget: () -> Void
    var onGeometry: (ChatScrollGeometry) -> Void
    /// A finger is on the list. The only signal that outranks every heuristic upstream.
    var onUserInteraction: () -> Void

    @ViewBuilder var content: () -> Content

    func makeUIView(context: Context) -> TranscriptScrollView {
        let scrollView = TranscriptScrollView()
        scrollView.delegate = context.coordinator
        scrollView.onDidLayout = { [weak coordinator = context.coordinator] in
            coordinator?.applyPendingLayout()
        }
        scrollView.backgroundColor = UIColor(Color.CT.bg)
        // We own every inset on this view. The system's adjustment would add the safe area on top
        // of the composer inset and put the tail under the glass again.
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = true
        // `softTopScrollEdge()` at the root reaches SwiftUI's scroll views only.
        if #available(iOS 26.0, *) { scrollView.topEdgeEffect.style = .soft }

        let host = context.coordinator.host
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            // Width comes from the frame guide, height from the content. Constraining height too
            // is how a hosting controller ends up in an autolayout loop with the media player
            // already nested inside these bubbles.
            host.view.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        ])

        context.coordinator.scrollView = scrollView
        scrollView.rows = host
        return scrollView
    }

    func updateUIView(_ scrollView: TranscriptScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.mode = mode
        coordinator.topInset = topInset
        coordinator.layoutPrimed = layoutPrimed
        coordinator.anchor = anchor
        coordinator.landRequest = landRequest
        coordinator.scrollTarget = scrollTarget
        if coordinator.lastRowId != lastRowId {
            // Not the first one: opening a chat is not an arrival.
            coordinator.arrivalPending = coordinator.lastRowId != nil && lastRowId != nil
            coordinator.lastRowId = lastRowId
        }
        coordinator.onLanded = onLanded
        coordinator.onReachedScrollTarget = onReachedScrollTarget
        coordinator.onGeometry = onGeometry
        coordinator.onUserInteraction = onUserInteraction

        if layoutPrimed, coordinator.primedAt == nil { coordinator.primedAt = CACurrentMediaTime() }
        if scrollView.contentInset.bottom != bottomInset {
            // Taken before: the scroll view moves its own offset when the inset shrinks.
            if coordinator.offsetBeforeInset == nil { coordinator.offsetBeforeInset = scrollView.contentOffset.y }
            scrollView.contentInset.bottom = bottomInset
            scrollView.verticalScrollIndicatorInsets.bottom = bottomInset
        }

        coordinator.host.rootView = AnyView(content())
        // The offset decision belongs to the layout pass that produces the new content height, so
        // it is requested rather than performed: `TranscriptScrollView.layoutSubviews` runs it in
        // the same transaction. Doing it from `DispatchQueue.main.async` instead put a whole
        // presented frame between the content arriving and the offset moving to meet it.
        coordinator.host.view.setNeedsLayout()
        scrollView.setNeedsLayout()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(rootView: AnyView(content()))
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {

        let host: UIHostingController<AnyView>
        weak var scrollView: UIScrollView?

        var mode: ChatViewport.Mode = .following
        var topInset: CGFloat = 0
        var layoutPrimed = false
        var anchor: TranscriptRowSample?
        var landRequest = 0
        var scrollTarget: TranscriptScrollTarget?
        var lastRowId: String?
        /// A message arrived and the content has not grown for it yet.
        var arrivalPending = false
        /// The offset before the composer changed its height, until the layout that meets it.
        var offsetBeforeInset: CGFloat?
        /// When the tail first landed.
        var primedAt: CFTimeInterval?
        var onLanded: () -> Void = {}
        var onReachedScrollTarget: () -> Void = {}
        var onGeometry: (ChatScrollGeometry) -> Void = { _ in }
        var onUserInteraction: () -> Void = {}

        private var previousContentHeight: CGFloat = 0
        /// The other two things that move the bottom. Remembered beside the content height because
        /// rule 2 treats all three the same way: the keyboard shrinks the viewport and the composer
        /// grows the inset, and either leaves a follower holding an offset for a screen that is no
        /// longer there.
        private var previousViewportHeight: CGFloat = 0
        private var previousBottomInset: CGFloat = 0
        private var previousAnchor: TranscriptRowSample?
        /// True while we are the ones moving the offset. Without it our own correction arrives at
        /// `scrollViewDidScroll` and is indistinguishable from a finger — which would flip the mode
        /// to `readingHistory` on the very landing that put the tail on screen.
        private var isAdjusting = false
        /// `setContentOffset` inside a layout pass provokes another one. The work is idempotent —
        /// the second pass sees an unchanged content height and decides `.none` — but re-entering
        /// it costs a wasted policy evaluation and reads like a loop to anyone stepping through.
        private var isApplyingLayout = false
        private var lastLandRequest = 0
        private var lastScrollRequest = 0

        init(rootView: AnyView) {
            host = UIHostingController(rootView: rootView)
            // Intrinsic size only: the hosting view measures itself from the SwiftUI content, and
            // nothing else constrains its height.
            host.sizingOptions = [.intrinsicContentSize]
            // The scroll view owns every inset. As a child of the screen the rows would also be
            // handed the window's safe area and pad the first and last message by it.
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            super.init()
        }

        /// The offset decision, run from the scroll view's own `layoutSubviews` so it lands in the
        /// same transaction as the content it reacts to.
        func applyPendingLayout() {
            guard !isApplyingLayout, let scrollView else { return }
            isApplyingLayout = true
            defer { isApplyingLayout = false }

            let contentHeight = host.view.bounds.height
            let viewportHeight = scrollView.bounds.height
            let offsetBefore = offsetBeforeInset ?? scrollView.contentOffset.y
            offsetBeforeInset = nil
            // Two samples of the same row, or nothing. Comparing across rows produced a shift
            // that measured the distance between two unrelated messages.
            let shift: CGFloat? = {
                guard let anchor, let previous = previousAnchor,
                      previous.messageId == anchor.messageId else { return nil }
                return anchor.minY - previous.minY
            }()

            // An explicit "take me to the newest" outranks the policy: the policy answers
            // "the content changed, now what", and this did not come from the content.
            if landRequest != lastLandRequest {
                lastLandRequest = landRequest
                recordLayout(contentHeight: contentHeight, viewportHeight: viewportHeight, bottomInset: scrollView.contentInset.bottom)
                guard contentHeight > 0, viewportHeight > 0 else { return }
                // Not animated, for the same reason `.land` is not: an interpolating offset while
                // an inset may still be moving is the window the old delay series chased. It also
                // keeps the control honest — the next geometry report reads distance ≈ 0, so the
                // button hides because the tail is there rather than because it was told to.
                setOffset(scrollView, to: TranscriptOffsetPolicy.bottomOffset(
                    contentHeight: contentHeight,
                    viewportHeight: viewportHeight,
                    bottomInset: scrollView.contentInset.bottom
                ))
                if !layoutPrimed { onLanded() }
                report(scrollView, contentHeight: contentHeight)
                return
            }

            // A guest scroll, for the same reason and with the same precedence as the landing above:
            // it did not come from the content, so the policy has no opinion on it.
            //
            // Consumed only once the row has reported. Naming the target is what installs its
            // reporter, so the request necessarily arrives one pass before the measurement, and
            // treating that pass as a failed jump would drop every jump. The token is left unspent
            // until there is somewhere to jump to, and the policy runs meanwhile.
            if let target = scrollTarget,
               target.request != lastScrollRequest,
               let sample = target.sample, sample.isOf(contentHeight: contentHeight),
               contentHeight > 0, viewportHeight > 0 {
                lastScrollRequest = target.request
                recordLayout(contentHeight: contentHeight, viewportHeight: viewportHeight, bottomInset: scrollView.contentInset.bottom)
                setOffset(scrollView, to: TranscriptOffsetPolicy.rowOffset(
                    rowMinY: sample.minY,
                    rowHeight: sample.height,
                    anchor: target.anchor,
                    contentHeight: contentHeight,
                    viewportHeight: viewportHeight,
                    bottomInset: scrollView.contentInset.bottom,
                    topInset: topInset
                ))
                // A chat that opens at a message has landed there, and has no tail to go to first.
                if !layoutPrimed { onLanded() }
                onReachedScrollTarget()
                // Reported like any other move: the mode and the jump control are derived from where
                // the viewport ended up, so landing away from the tail is what tells the rest of the
                // system a reader has left it. Nothing assigns `mode` for this.
                report(scrollView, contentHeight: contentHeight)
                return
            }

            let arrived = arrivalPending && contentHeight != previousContentHeight
            if arrived { arrivalPending = false }
            // The composer grew or shrank — a line, a reply, attachments sent. The keyboard changes
            // the viewport as well, and brings its own animation.
            let composerMoved = scrollView.contentInset.bottom != previousBottomInset
                && viewportHeight == previousViewportHeight
                && primedAt.map { CACurrentMediaTime() - $0 > ChatUIConstants.Shell.openingDuration } ?? false
            let action = TranscriptOffsetPolicy.action(
                mode: mode,
                layoutPrimed: layoutPrimed,
                contentHeight: contentHeight,
                previousContentHeight: previousContentHeight,
                viewportHeight: viewportHeight,
                previousViewportHeight: previousViewportHeight,
                bottomInset: scrollView.contentInset.bottom,
                previousBottomInset: previousBottomInset,
                currentOffsetY: scrollView.contentOffset.y,
                anchorShift: shift
            )

            recordLayout(contentHeight: contentHeight, viewportHeight: viewportHeight, bottomInset: scrollView.contentInset.bottom)

            switch action {
            case .none:
                break
            case .land(let y), .hold(let y):
                setOffset(scrollView, to: y)
                if arrived || composerMoved, case .land = action {
                    slide(by: scrollView.contentOffset.y - offsetBefore, in: scrollView)
                }
                if case .land = action, !layoutPrimed, contentHeight > 0 {
                    onLanded()
                }
            }

            report(scrollView, contentHeight: contentHeight)
        }

        /// Remember this pass's geometry. One call rather than four assignments at three sites: the
        /// three early returns above each recorded only the content height, so a keyboard or a
        /// composer change that happened during a landing or a jump would have been re-detected on
        /// the next pass as a second move.
        private func recordLayout(contentHeight: CGFloat, viewportHeight: CGFloat, bottomInset: CGFloat) {
            previousContentHeight = contentHeight
            previousViewportHeight = viewportHeight
            previousBottomInset = bottomInset
            previousAnchor = anchor
        }

        /// Move the offset as us, not as a finger. `isAdjusting` is what keeps
        /// `scrollViewDidScroll` from reporting our own correction back as a reading position.
        private func setOffset(_ scrollView: UIScrollView, to y: CGFloat) {
            isAdjusting = true
            scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            isAdjusting = false
        }

        /// Show the rows arriving at where the offset has already put them. The picture alone moves:
        /// the offset is final, so nothing that reads it sees a place in between.
        private func slide(by distance: CGFloat, in scrollView: UIScrollView) {
            guard layoutPrimed, distance != 0, abs(distance) < scrollView.bounds.height,
                  !scrollView.isTracking, !scrollView.isDecelerating,
                  !UIAccessibility.isReduceMotionEnabled else { return }
            let slide = CABasicAnimation(keyPath: "position.y")
            slide.isAdditive = true
            slide.fromValue = distance
            slide.toValue = 0
            slide.duration = ChatUIConstants.Shell.settleDuration
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            // No key: a second arrival adds to the first rather than cutting it off.
            host.view.layer.add(slide, forKey: nil)
        }

        private func report(_ scrollView: UIScrollView, contentHeight: CGFloat) {
            let visibleMinY = scrollView.contentOffset.y
            let visibleMaxY = visibleMinY + scrollView.bounds.height - scrollView.contentInset.bottom
            onGeometry(
                ChatScrollGeometry(
                    distanceFromBottom: contentHeight - visibleMaxY,
                    width: scrollView.bounds.width,
                    contentFits: contentHeight <= scrollView.bounds.height + 8,
                    contentHeight: contentHeight,
                    visibleMinY: visibleMinY,
                    containerHeight: scrollView.bounds.height,
                    safeAreaBottom: scrollView.safeAreaInsets.bottom
                )
            )
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isAdjusting else { return }
            report(scrollView, contentHeight: host.view.bounds.height)
        }

        /// A finger, and only a finger. Deceleration is content in motion — including our own
        /// corrections — and reading it as intent is the mistake that produced the flicker on the
        /// old path.
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            onUserInteraction()
        }
    }
}
#endif
