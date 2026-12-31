//
//  CropGeometry.swift
//  Construct Messenger
//
//  What an edit of a photo is, and the arithmetic of its frame, kept away from the gestures that
//  drive it.
//

import CoreGraphics
import Foundation

// MARK: - Aspect

/// The shape the frame keeps while it is dragged. `free` keeps none.
enum CropAspect: String, CaseIterable, Identifiable, Sendable {
    case free
    case square
    case fourThree
    case sixteenNine

    var id: String { rawValue }

    /// Long side ÷ short side, or nil when the frame takes any shape.
    var ratio: CGFloat? {
        switch self {
        case .free:        return nil
        case .square:      return 1
        case .fourThree:   return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }

    /// Shown on the button. The ratios are notation, not words, and read the same in every locale.
    func label(upright: Bool) -> String {
        switch self {
        case .free:        return NSLocalizedString("editor_aspect_free", comment: "")
        case .square:      return "1:1"
        case .fourThree:   return upright ? "3:4" : "4:3"
        case .sixteenNine: return upright ? "9:16" : "16:9"
        }
    }
}

// MARK: - Orientation

/// Quarter turns and a mirror, accumulated before any pixels move: the picture is mirrored first
/// and turned after.
struct CropOrientation: Equatable, Sendable {
    /// Clockwise quarter turns, always normalised to 0…3.
    private(set) var quarterTurns: Int = 0
    private(set) var mirrored: Bool = false

    static let identity = CropOrientation()

    var isIdentity: Bool { quarterTurns == 0 && !mirrored }

    mutating func rotateClockwise() {
        quarterTurns = (quarterTurns + 1) % 4
    }

    /// Left and right change places as the picture is seen now. The mirror comes before the turns,
    /// so the turns go the other way: without that a picture on its side was flipped top to bottom.
    mutating func mirror() {
        quarterTurns = (4 - quarterTurns) % 4
        mirrored.toggle()
    }

    /// Whether the visible width and height are swapped relative to the source.
    var swapsAxes: Bool { quarterTurns % 2 == 1 }

    /// Source size as it appears after the turns.
    func apply(to size: CGSize) -> CGSize {
        swapsAxes ? CGSize(width: size.height, height: size.width) : size
    }
}

// MARK: - The edit

/// What was done to a photo, apart from the photo: opened again, the editor goes on from here and
/// what was cut away is still there.
struct PhotoEdit: Equatable, Sendable {
    /// The picture before any turn, in pixels as it is seen.
    let sourceSize: CGSize
    private(set) var orientation: CropOrientation = .identity
    /// The part kept, in pixels of the picture as turned.
    private(set) var crop: CGRect
    private(set) var aspect: CropAspect = .free
    /// The ratio stands on its short side: 3:4, not 4:3.
    private(set) var isUpright: Bool

    init(sourceSize: CGSize) {
        self.sourceSize = sourceSize
        crop = CGRect(origin: .zero, size: sourceSize)
        isUpright = sourceSize.height > sourceSize.width
    }

    /// The whole picture as turned.
    var size: CGSize { orientation.apply(to: sourceSize) }

    /// Width ÷ height the frame keeps.
    var ratio: CGFloat? {
        aspect.ratio.map { isUpright ? 1 / $0 : $0 }
    }

    /// The photo as it was. Encoding it again would cost a JPEG generation for nothing, and a
    /// transparent PNG its transparency.
    var changesNothing: Bool {
        orientation.isIdentity && cut == CGRect(origin: .zero, size: size)
    }

    /// `crop` on whole pixels, inside the picture.
    var cut: CGRect {
        let minX = crop.minX.rounded(), minY = crop.minY.rounded()
        let rect = CGRect(
            x: minX, y: minY,
            width: max(1, crop.maxX.rounded() - minX), height: max(1, crop.maxY.rounded() - minY)
        ).intersection(CGRect(origin: .zero, size: size))
        return rect.isEmpty ? CGRect(origin: .zero, size: size) : rect
    }

    /// The frame turns with the picture and goes on holding the same part of it.
    mutating func turn() {
        let height = size.height
        orientation.rotateClockwise()
        crop = CGRect(x: height - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
        isUpright.toggle()
    }

    mutating func mirror() {
        orientation.mirror()
        crop.origin.x = size.width - crop.maxX
    }

    /// Chosen again, a ratio stands on its other side.
    mutating func choose(_ aspect: CropAspect) {
        if aspect == self.aspect {
            isUpright.toggle()
        } else {
            self.aspect = aspect
            isUpright = size.height > size.width
        }
        guard let ratio else { return }
        crop = CropGeometry.largest(ratio: ratio, in: size, around: CGPoint(x: crop.midX, y: crop.midY))
    }

    /// - Parameter distance: how far the picture went under the frame, in its pixels.
    mutating func move(by distance: CGSize) {
        crop = CropGeometry.inside(crop.offsetBy(dx: -distance.width, dy: -distance.height), size)
    }

    /// - Parameter anchor: the point of the frame that stays under the fingers, 0…1.
    mutating func zoom(by factor: CGFloat, at anchor: CGPoint) {
        crop = CropGeometry.zoomed(crop, by: factor, at: anchor, in: size)
    }

    mutating func drag(_ handle: CropHandle, by distance: CGSize) {
        crop = CropGeometry.resized(crop, by: handle, distance, ratio: ratio, in: size)
    }
}

/// What a finger took hold of: -1 is the left or top edge, 1 the right or bottom, 0 neither.
struct CropHandle: Equatable, Sendable {
    let x: Int
    let y: Int
}

// MARK: - Geometry

enum CropGeometry {
    /// The shortest side a frame can have, in pixels of the picture.
    static let smallestSide: CGFloat = 64

    private static func smallest(in size: CGSize) -> CGFloat {
        min(smallestSide, size.width, size.height)
    }

    /// `rect` moved so that it lies in a picture of `size`; it is never larger than that.
    static func inside(_ rect: CGRect, _ size: CGSize) -> CGRect {
        var rect = rect
        rect.origin.x = max(0, min(rect.minX, size.width - rect.width))
        rect.origin.y = max(0, min(rect.minY, size.height - rect.height))
        return rect
    }

    /// The largest frame of that shape, as near to `center` as the picture lets it be.
    static func largest(ratio: CGFloat, in size: CGSize, around center: CGPoint) -> CGRect {
        let width = min(size.width, size.height * ratio)
        let height = width / ratio
        return inside(CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height), size)
    }

    static func zoomed(_ crop: CGRect, by factor: CGFloat, at anchor: CGPoint, in size: CGSize) -> CGRect {
        guard factor > 0, crop.width > 0, crop.height > 0 else { return crop }
        let closest = max(1, min(crop.width, crop.height) / smallest(in: size))
        let farthest = max(crop.width / size.width, crop.height / size.height)
        let factor = min(max(factor, farthest), closest)
        let width = crop.width / factor, height = crop.height / factor
        return inside(CGRect(
            x: crop.minX + anchor.x * (crop.width - width),
            y: crop.minY + anchor.y * (crop.height - height),
            width: width, height: height
        ), size)
    }

    /// The frame after its edge or corner went by `distance`. The opposite edge or corner stays; a
    /// frame that keeps its shape and is dragged by an edge grows on both sides of the other axis.
    static func resized(
        _ crop: CGRect, by handle: CropHandle, _ distance: CGSize, ratio: CGFloat?, in size: CGSize
    ) -> CGRect {
        let least = smallest(in: size)
        let dx = CGFloat(handle.x), dy = CGFloat(handle.y)
        guard let ratio else {
            let left = handle.x < 0 ? max(0, min(crop.minX + distance.width, crop.maxX - least)) : crop.minX
            let right = handle.x > 0 ? min(size.width, max(crop.maxX + distance.width, crop.minX + least)) : crop.maxX
            let top = handle.y < 0 ? max(0, min(crop.minY + distance.height, crop.maxY - least)) : crop.minY
            let bottom = handle.y > 0 ? min(size.height, max(crop.maxY + distance.height, crop.minY + least)) : crop.maxY
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }

        let byWidth = crop.width + dx * distance.width
        let byHeight = (crop.height + dy * distance.height) * ratio
        let wanted = handle.y == 0 ? byWidth : handle.x == 0 ? byHeight : max(byWidth, byHeight)

        /// The room from the edge that stays, or to both sides of the middle.
        func room(_ side: Int, _ low: CGFloat, _ high: CGFloat, _ total: CGFloat) -> CGFloat {
            side > 0 ? total - low : side < 0 ? high : 2 * min((low + high) / 2, total - (low + high) / 2)
        }
        let widest = min(
            room(handle.x, crop.minX, crop.maxX, size.width),
            room(handle.y, crop.minY, crop.maxY, size.height) * ratio
        )
        let width = min(widest, max(wanted, least, least * ratio))
        let height = width / ratio
        return CGRect(
            x: handle.x > 0 ? crop.minX : handle.x < 0 ? crop.maxX - width : crop.midX - width / 2,
            y: handle.y > 0 ? crop.minY : handle.y < 0 ? crop.maxY - height : crop.midY - height / 2,
            width: width, height: height
        )
    }

    /// What a finger put down at `point` takes hold of; nil is the picture itself.
    static func handle(at point: CGPoint, frame: CGRect, reach: CGFloat) -> CropHandle? {
        guard frame.insetBy(dx: -reach, dy: -reach).contains(point) else { return nil }
        func side(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> Int {
            let toLow = abs(value - low), toHigh = abs(value - high)
            return min(toLow, toHigh) > reach ? 0 : toLow < toHigh ? -1 : 1
        }
        let handle = CropHandle(
            x: side(point.x, frame.minX, frame.maxX), y: side(point.y, frame.minY, frame.maxY)
        )
        return handle.x == 0 && handle.y == 0 ? nil : handle
    }
}

/// Where a picture is drawn so that `viewport`, a part of it, fills `stage`.
struct CropMap: Equatable {
    let scale: CGFloat
    private let origin: CGPoint

    init(viewport: CGRect, stage: CGRect) {
        let fits = min(stage.width / max(viewport.width, 1), stage.height / max(viewport.height, 1))
        scale = max(fits, 0.0001)
        origin = CGPoint(x: stage.midX - viewport.midX * scale, y: stage.midY - viewport.midY * scale)
    }

    func toStage(_ rect: CGRect) -> CGRect {
        CGRect(
            x: origin.x + rect.minX * scale, y: origin.y + rect.minY * scale,
            width: rect.width * scale, height: rect.height * scale
        )
    }

    func toPicture(_ distance: CGSize) -> CGSize {
        CGSize(width: distance.width / scale, height: distance.height / scale)
    }
}
