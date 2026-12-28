//
//  TranscriptPrependHold.swift
//  Construct Desktop
//
//  Older messages join the transcript above the reader, and the reader stays where they were.
//

import AppKit
import SwiftUI

/// Keeps the reading position when a page of older messages is added at the top.
///
/// SwiftUI keeps the offset and not the place: a page above left the viewport at the top of the
/// new page. That lost the reader's line, and it left the top edge in view — which is what asks
/// for the next page, so one visit to the top loaded 25 pages and built 500 bubbles in one go
/// (window stuck for seconds, 2026-12-22).
///
/// Lives inside the scroll view, with no height of its own, and answers in the layout pass that
/// brings the new height, as `ChatTranscriptScrollView` does on iOS: a pass later is a drawn frame.
/// The arithmetic is the same rule, `TranscriptOffsetPolicy`.
///
/// The other end too: a message that arrives while the newest is on screen slides in. The transcript
/// keeps its end in view, so until 2026-12-28 everything above jumped by the height of the arrival.
struct TranscriptPrependHold: NSViewRepresentable {
    /// The oldest and the newest row shown. The first moves and the second stays: a prepend.
    var firstRowId: String?
    var lastRowId: String?

    func makeNSView(context: Context) -> HoldView { HoldView() }

    func updateNSView(_ view: HoldView, context: Context) {
        view.rowsChanged(first: firstRowId, last: lastRowId)
    }

    final class HoldView: NSView {
        private var first: String?
        private var last: String?
        /// Rows were added above and the content has not grown for them yet.
        private var prependPending = false
        /// A message was added at the end and the content has not grown for it yet.
        private var arrivalPending = false
        private var contentHeight: CGFloat = 0
        private weak var observed: NSView?

        func rowsChanged(first: String?, last: String?) {
            if TranscriptOffsetPolicy.isPrepend(
                oldFirst: self.first, oldLast: self.last, first: first, last: last
            ) { prependPending = true }
            if let first, let last, first == self.first, last != self.last { arrivalPending = true }
            self.first = first
            self.last = last
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let document = window == nil ? nil : enclosingScrollView?.documentView
            guard document !== observed else { return }
            if let observed {
                NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: observed)
            }
            observed = document
            guard let document else { return }
            contentHeight = document.frame.height
            document.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(contentResized), name: NSView.frameDidChangeNotification, object: document
            )
        }

        @objc private func contentResized() {
            guard let scrollView = enclosingScrollView, let document = observed else { return }
            let previous = contentHeight
            contentHeight = document.frame.height
            guard contentHeight != previous else { return }
            if arrivalPending {
                arrivalPending = false
                slideIn(contentHeight - previous, from: previous, in: scrollView.contentView)
            }
            guard prependPending else { return }
            prependPending = false
            let clip = scrollView.contentView
            guard case .hold(let y) = TranscriptOffsetPolicy.afterPrepend(
                contentHeight: contentHeight, previousContentHeight: previous,
                viewportHeight: clip.bounds.height, currentOffsetY: clip.bounds.minY
            ) else { return }
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
            scrollView.reflectScrolledClipView(clip)
        }

        /// Points from the end within which the newest message counts as on screen.
        private static let nearEnd: CGFloat = 60

        /// Show the rows arriving at where the scroll view has already put them. The picture alone
        /// moves, as on iOS (`ChatTranscriptScrollView`): the offset is final, and nothing that
        /// reads it sees a place in between.
        private func slideIn(_ grown: CGFloat, from previous: CGFloat, in clip: NSClipView) {
            guard grown > 0, grown < clip.bounds.height, previous > clip.bounds.height,
                  clip.bounds.maxY >= previous - Self.nearEnd,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  let document = observed, let layer = document.layer else { return }
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.isAdditive = true
            slide.fromValue = document.isFlipped ? grown : -grown
            slide.toValue = 0
            slide.duration = ChatUIConstants.Shell.settleDuration
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            // No key: a second arrival adds to the first rather than cutting it off.
            layer.add(slide, forKey: nil)
        }
    }
}
