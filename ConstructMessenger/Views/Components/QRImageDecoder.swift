//
//  QRImageDecoder.swift
//  Construct Messenger
//
//  QR codes read out of a picture: a photo, a screenshot, the PNG `provision-link.sh` writes
//  for a VEIL front. The strings go to `QRScanRouter.resolve(scanned:)` exactly as a camera
//  scan does (vault todo 376), so a code from a file is never parsed a second way.
//
//  A picture the person chose is an explicit act, as pointing the camera is. The device-link
//  scanner still takes no pictures (`QRScannerView.acceptsImages`) until todo 248 decides
//  linking from a file.
//

import CoreImage
import ImageIO

enum QRImageDecoder {

    /// The longest side a picture is decoded at. A 48 MP photo decoded whole is ~190 MB of
    /// pixels; at 2048 a code that fills a tenth of the frame still has ~5 px per module at
    /// version 10.
    static let maxPixelSize = 2048

    /// Every QR code found in the image's bytes (PNG, JPEG, HEIC…), in the detector's order.
    /// Empty for bytes that are not an image or an image without a code.
    static func codes(inImageData data: Data) -> [String] {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return [] }
        return codes(in: image)
    }

    static func codes(in image: CGImage) -> [String] {
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: CIImage(cgImage: image)) ?? []
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.filter { !$0.isEmpty }
    }
}
