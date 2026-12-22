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
        private var contentHeight: CGFloat = 0
        private weak var observed: NSView?

        func rowsChanged(first: String?, last: String?) {
            if TranscriptOffsetPolicy.isPrepend(
                oldFirst: self.first, oldLast: self.last, first: first, last: last
            ) { prependPending = true }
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
            guard prependPending, contentHeight != previous else { return }
            prependPending = false
            let clip = scrollView.contentView
            guard case .hold(let y) = TranscriptOffsetPolicy.afterPrepend(
                contentHeight: contentHeight, previousContentHeight: previous,
                viewportHeight: clip.bounds.height, currentOffsetY: clip.bounds.minY
            ) else { return }
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
            scrollView.reflectScrolledClipView(clip)
        }
    }
}
