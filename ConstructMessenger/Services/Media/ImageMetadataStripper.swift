//
//  ImageMetadataStripper.swift
//  Construct Messenger
//
//  An original-quality photo is sent as the library's file, and the library's file carries EXIF:
//  GPS position, capture time, camera and lens. Until 2026-09-30 it went out as it was. This
//  keeps the pixels and the orientation and nothing else.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageMetadataStripper {

    /// `data` with every metadata item removed except the orientation. The compressed image is
    /// copied as it is where that leaves nothing behind (JPEG); otherwise it is decoded and
    /// written again at full quality. Each result is read back and checked against
    /// `carriesNothingButThePicture` — ImageIO's "replace the metadata" is not honoured by every
    /// format (PNG kept all of it, HEIC the capture time). `nil` when no result passes: the
    /// caller must not send the original then.
    static func strip(_ data: Data) -> Data? {
        // ImageIO keeps a GIF's comments on a copy and one frame on a re-encode, and writes no WebP.
        if let file = pictureFile(data: data) { return file.bytes }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let orientation = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[
            kCGImagePropertyOrientation
        ]
        if let copied = copyWithoutMetadata(source, type: type, orientation: orientation),
           carriesNothingButThePicture(copied) {
            return copied
        }
        if let written = reencode(source, type: type, orientation: orientation),
           carriesNothingButThePicture(written) {
            return written
        }
        // Names only. A system update that adds one stops this format from being sent, and the
        // person sees a failed photo with nothing to say why.
        let unknown = reencode(source, type: type, orientation: orientation).map(foreignKeys) ?? []
        Log.error("Photo not sent: \(type) keeps \(unknown.isEmpty ? "nothing: it did not encode" : unknown.joined(separator: ", "))", category: "ImageMetadataStripper")
        return nil
    }

    /// Every property ImageIO reads from `data` describes the pixels — size, depth, colour,
    /// orientation, resolution — and nothing else. An allowlist: a key this does not know is
    /// treated as metadata.
    static func carriesNothingButThePicture(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return foreignKeys(properties).isEmpty
    }

    private static func foreignKeys(_ data: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return [] }
        return foreignKeys(properties)
    }

    /// The keys that describe something other than the pixels, an inner one as `outer.inner`.
    static func foreignKeys(_ properties: [CFString: Any]) -> [String] {
        properties.flatMap { key, value -> [String] in
            guard let allowed = pictureKeysInside[key] else {
                return pictureKeys.contains(key) ? [] : [key as String]
            }
            guard let inner = value as? [CFString: Any] else { return [key as String] }
            return inner.keys.filter { !allowed.contains($0) }.map { "\(key).\($0)" }
        }.sorted()
    }

    nonisolated(unsafe) private static let pictureKeys: Set<CFString> = [
        kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth,
        kCGImagePropertyColorModel, kCGImagePropertyProfileName, kCGImagePropertyHasAlpha,
        kCGImagePropertyOrientation, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight,
        kCGImagePropertyIsFloat, kCGImagePropertyIsIndexed, kCGImagePropertyPrimaryImage,
        kCGImagePropertyFileSize, kCGImagePropertyNamedColorSpace,
        "ImageCount" as CFString, "Images" as CFString, "ThumbnailImages" as CFString,
        "Headroom" as CFString,
    ]

    nonisolated(unsafe) private static let resolution: Set<CFString> = [
        kCGImagePropertyTIFFOrientation, kCGImagePropertyTIFFXResolution,
        kCGImagePropertyTIFFYResolution, kCGImagePropertyTIFFResolutionUnit,
        kCGImagePropertyTIFFTileWidth, kCGImagePropertyTIFFTileLength,
    ]

    nonisolated(unsafe) private static let pictureKeysInside: [CFString: Set<CFString>] = [
        kCGImagePropertyTIFFDictionary: resolution,
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
            kCGImagePropertyExifColorSpace,
        ],
        kCGImagePropertyJFIFDictionary: [
            kCGImagePropertyJFIFVersion, kCGImagePropertyJFIFXDensity,
            kCGImagePropertyJFIFYDensity, kCGImagePropertyJFIFDensityUnit,
            kCGImagePropertyJFIFIsProgressive,
        ],
        kCGImagePropertyPNGDictionary: [
            kCGImagePropertyPNGInterlaceType, kCGImagePropertyPNGGamma, kCGImagePropertyPNGsRGBIntent,
            kCGImagePropertyPNGXPixelsPerMeter, kCGImagePropertyPNGYPixelsPerMeter,
            kCGImagePropertyPNGChromaticities, "ColorType" as CFString, "Width" as CFString,
            "Height" as CFString, "BitDepth" as CFString, "Compression" as CFString,
            "Filter" as CFString,
        ],
        kCGImagePropertyHEICSDictionary: [],
        // How bright the pixels are, written into every HEIC since iOS and macOS 27.2. Until
        // 2026-12-10 it was unknown here, and an original HEIC could not be sent at all.
        "ContentLightLevelInfo" as CFString: [
            "MaxContentLightLevel" as CFString, "MaxPicAverageLightLevel" as CFString,
        ],
    ]

    private static func copyWithoutMetadata(_ source: CGImageSource, type: CFString, orientation: Any?) -> Data? {
        let metadata = CGImageMetadataCreateMutable()
        if let orientation {
            CGImageMetadataSetValueMatchingImageProperty(
                metadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyOrientation, orientation as CFTypeRef
            )
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata,
            kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: true,
            kCGImageMetadataShouldExcludeXMP: true,
        ]
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil) else { return nil }
        return out as Data
    }

    private static func reencode(_ source: CGImageSource, type: CFString, orientation: Any?) -> Data? {
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 1.0]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}
