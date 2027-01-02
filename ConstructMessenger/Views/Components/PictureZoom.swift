//
//  PictureZoom.swift
//  Construct Messenger
//
//  How near a picture is and where it has been moved, for every viewer of one: the chat's gallery,
//  the Mac's window, a contact's photo. It comes nearer at the point under the fingers or the
//  pointer; until 2027-01-02 always at its middle, and what the reader had pointed at went off
//  the edge.
//

import CoreGraphics

struct PictureZoom: Equatable {
    /// 1 is the whole picture in the container.
    private(set) var scale: CGFloat = 1
    /// From the middle of the container to the middle of the picture.
    private(set) var offset: CGSize = .zero

    static let nearest: CGFloat = 5
    /// What a double tap or a double click gives.
    static let tapScale: CGFloat = 2.5
    /// One press of ⌘+.
    static let step: CGFloat = 1.5

    var isZoomed: Bool { scale > 1 }

    /// - Parameter point: what stays in place, in the container counted from its top left corner.
    mutating func zoom(to target: CGFloat, at point: CGPoint, picture: CGSize, in container: CGSize) {
        let new = min(max(target, 1), Self.nearest)
        let ratio = new / scale
        let fromMiddle = CGSize(width: point.x - container.width / 2, height: point.y - container.height / 2)
        scale = new
        offset = ZoomPanBounds.clamped(
            CGSize(
                width: fromMiddle.width - (fromMiddle.width - offset.width) * ratio,
                height: fromMiddle.height - (fromMiddle.height - offset.height) * ratio
            ),
            limit: limit(picture, in: container)
        )
    }

    /// Nearer at `point`, or back to the whole picture.
    mutating func toggle(at point: CGPoint, picture: CGSize, in container: CGSize) {
        zoom(to: isZoomed ? 1 : Self.tapScale, at: point, picture: picture, in: container)
    }

    /// Moved by two fingers on a trackpad: up to the edge and no further.
    mutating func move(by distance: CGSize, picture: CGSize, in container: CGSize) {
        offset = ZoomPanBounds.clamped(sum(offset, distance), limit: limit(picture, in: container))
    }

    /// Under a held finger or button: past the edge it follows with resistance, and `settle`
    /// brings it back. `start` is where it was when the drag began.
    mutating func drag(from start: CGSize, by distance: CGSize, picture: CGSize, in container: CGSize) {
        offset = ZoomPanBounds.rubberBanded(
            sum(start, distance), limit: limit(picture, in: container), container: container)
    }

    /// Inside its bounds again: after a drag, and when the window has changed its size.
    mutating func settle(picture: CGSize, in container: CGSize) {
        offset = ZoomPanBounds.clamped(offset, limit: limit(picture, in: container))
    }

    private func limit(_ picture: CGSize, in container: CGSize) -> CGSize {
        ZoomPanBounds.limit(
            fitted: ZoomPanBounds.fittedSize(of: picture, in: container), scale: scale, container: container)
    }

    private func sum(_ a: CGSize, _ b: CGSize) -> CGSize {
        CGSize(width: a.width + b.width, height: a.height + b.height)
    }
}
