//
//  PhotoPixels.swift
//  Construct Messenger
//
//  The photo editor's work on the picture itself: upright, turned, mirrored, cut. Written once over
//  CoreGraphics; what differs between `UIImage` and `NSImage` is at the end.
//

import CoreGraphics
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

extension PlatformImage {
    /// The same picture, upright, its longest side no more than `longestSide` pixels.
    func uprightCopy(longestSide: CGFloat) -> PlatformImage {
        let pixels = pixelSize
        let factor = min(1, longestSide / max(pixels.width, pixels.height, 1))
        guard factor < 1 || !isUpright else { return self }
        let target = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
        return redrawn(target) { self.drawAsSeen(in: CGRect(origin: .zero, size: target), $0) }
    }

    /// Cut `rect` — in display-space pixels — out of the picture.
    ///
    /// Normalises first, so the rect and the buffer are measured the same way whoever calls it.
    func cropped(to rect: CGRect) -> PlatformImage {
        let up = normalizedUp()
        guard let cut = up.pixels?.cropping(to: rect) else { return up }
        return up.holding(cut)
    }

    /// Bake accumulated turns and the mirror into pixels.
    func applying(_ orientation: CropOrientation) -> PlatformImage {
        guard !orientation.isIdentity else { return self }
        guard let cg = normalizedUp().pixels else { return self }

        let source = CGSize(width: CGFloat(cg.width), height: CGFloat(cg.height))
        let target = orientation.apply(to: source)
        return redrawn(target) { c in
            c.translateBy(x: target.width / 2, y: target.height / 2)
            c.rotate(by: CGFloat(orientation.quarterTurns) * .pi / 2)
            if orientation.mirrored { c.scaleBy(x: -1, y: 1) }
            // The y axis here runs down and CoreGraphics' runs up; without this the drawing
            // comes out upside down after an odd number of transforms.
            c.scaleBy(x: 1, y: -1)
            c.draw(cg, in: CGRect(
                x: -source.width / 2, y: -source.height / 2,
                width: source.width, height: source.height
            ))
        }
    }
}

// MARK: - iPhone

#if canImport(UIKit)
extension UIImage {
    /// Redraw so that `cgImage` and `size` describe the same picture.
    ///
    /// A `UIImage` carries the picture in two spaces at once: the raw `cgImage` buffer, and an
    /// `imageOrientation` saying how to turn that buffer for display. `size` is measured in the
    /// display space; `cgImage` lives in the buffer space; for anything shot on a phone the two
    /// differ by a quarter turn. Every measurement in this editor — the window, the offsets,
    /// the crop rect — is in display space, and `CGImage.cropping(to:)` reads buffer space, so
    /// handing one to the other cut the wrong region out of the wrong picture and then
    /// `UIImage(cgImage:scale:orientation: .up)` discarded the turn on the way back: a 1:1 crop
    /// of a camera photo returned rotated and looking uncropped. Rotation was unaffected and
    /// appeared to work, which is what made the report read as "cropping does not save".
    ///
    /// The space is decided once, here, on the way in. `opaque = false` keeps a sticker's
    /// transparency through the redraw.
    func normalizedUp() -> UIImage {
        guard imageOrientation != .up else { return self }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// The size in pixels, as it is seen.
    var pixelSize: CGSize {
        CGSize(width: size.width * scale, height: size.height * scale)
    }

    fileprivate var isUpright: Bool { imageOrientation == .up }

    /// The buffer. The picture as it is seen only when it is upright.
    fileprivate var pixels: CGImage? { cgImage }

    fileprivate func holding(_ pixels: CGImage) -> UIImage {
        UIImage(cgImage: pixels, scale: scale, orientation: .up)
    }

    fileprivate func drawAsSeen(in rect: CGRect, _ context: CGContext) {
        draw(in: rect)
    }

    /// A picture of `size` pixels; the y axis runs down.
    ///
    /// `opaque = false` is load-bearing: a sticker edited on the way out must still be a
    /// sticker, and an opaque backing would flatten its transparency to black — the same
    /// defect the send path carried until 2026-08-19.
    fileprivate func redrawn(_ size: CGSize, _ draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { draw($0.cgContext) }
    }
}

// MARK: - Mac

#else
extension NSImage {
    /// An `NSImage` turns a photo as its file says when it opens it: what it holds is upright.
    fileprivate var isUpright: Bool { true }

    func normalizedUp() -> NSImage { self }

    /// The size in pixels. `size` is in points: a screenshot has two pixels in each.
    var pixelSize: CGSize {
        pixels.map { CGSize(width: $0.width, height: $0.height) } ?? size
    }

    /// The largest of the pictures it holds.
    fileprivate var pixels: CGImage? {
        let largest = representations.compactMap { $0 as? NSBitmapImageRep }.max { $0.pixelsWide < $1.pixelsWide }
        return largest?.cgImage ?? cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    fileprivate func holding(_ pixels: CGImage) -> NSImage {
        NSImage(cgImage: pixels, size: CGSize(width: pixels.width, height: pixels.height))
    }

    fileprivate func drawAsSeen(in rect: CGRect, _ context: CGContext) {
        guard let pixels else { return }
        context.translateBy(x: 0, y: rect.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(pixels, in: rect)
    }

    /// A picture of `size` pixels, in the colours of this one; the y axis runs down.
    fileprivate func redrawn(_ size: CGSize, _ draw: (CGContext) -> Void) -> NSImage {
        let own = pixels?.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        let context = [own, CGColorSpace(name: CGColorSpace.sRGB)].lazy.compactMap { $0 }.compactMap {
            CGContext(
                data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                space: $0, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }.first
        guard let context else { return self }
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        draw(context)
        return context.makeImage().map(holding) ?? self
    }
}
#endif
