//
//  ScrollWheelReader.swift
//  Construct Messenger
//
//  Two fingers on a trackpad, or a mouse wheel, over a view that is not a scroll view: the cloud of
//  Synapses on the Mac, which until 2026-12-28 moved only while the button was held.
//

#if os(macOS)
import AppKit
import SwiftUI

struct ScrollWheelReader: NSViewRepresentable {
    /// How far to move what is under the pointer, in points: right and down are positive.
    let onScroll: (CGSize) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView() }
    func updateNSView(_ view: ReaderView, context: Context) { view.onScroll = onScroll }
    static func dismantleNSView(_ view: ReaderView, coordinator: ()) { view.stop() }

    final class ReaderView: NSView {
        var onScroll: (CGSize) -> Void = { _ in }
        private var monitor: Any?
        /// A wheel counts lines, a trackpad points; `NSScrollView` moves ten points a line.
        private static let pointsPerLine: CGFloat = 10

        /// A monitor, not `scrollWheel(with:)`: the circles lie over this view, and an event over
        /// one of them goes to the hosting view, never down to a view behind.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.take(event) else { return event }
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// Whether the event was over this view, in its own window: a sheet or a popover has another.
        func take(_ event: NSEvent) -> Bool {
            guard event.window === window, bounds.contains(convert(event.locationInWindow, from: nil)) else { return false }
            let unit = event.hasPreciseScrollingDeltas ? 1 : Self.pointsPerLine
            onScroll(CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit))
            return true
        }
    }
}
#endif
