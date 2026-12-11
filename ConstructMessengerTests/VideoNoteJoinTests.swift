//
//  VideoNoteJoinTests.swift
//  ConstructMessengerTests
//
//  A note recorded with both cameras: every stretch keeps the way it lay when it was recorded.
//  The simulator has no camera, so the segments are made here: white on the left, black on the
//  right, with the transform a camera writes.
//

import XCTest
import AVFoundation
@testable import Construct_Messenger

@MainActor
final class VideoNoteJoinTests: XCTestCase {
    private static let size = CGSize(width: 320, height: 240)
    /// What the recorder writes for a mirrored front camera, without the rotation.
    private static let mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0)
    private var made: [URL] = []

    override func tearDown() async throws {
        for url in made { try? FileManager.default.removeItem(at: url) }
        made = []
        try await super.tearDown()
    }

    private func join(_ transforms: [CGAffineTransform]) async throws -> URL {
        var segments: [URL] = []
        for transform in transforms { segments.append(try await writeSegment(transform)) }
        made += segments
        let joined = try await VideoNoteJoin.join(segments)
        made.append(joined)
        return joined
    }

    /// Mutation: one transform for the whole file — the second half comes out turned over.
    func testEachCameraKeepsItsWay() async throws {
        let front = try await join([Self.mirror, .identity])
        try await assertWhiteOnTheRight(front, at: 0.5, true)
        try await assertWhiteOnTheRight(front, at: 1.5, false)

        let back = try await join([.identity, Self.mirror])
        try await assertWhiteOnTheRight(back, at: 0.5, false)
        try await assertWhiteOnTheRight(back, at: 1.5, true)
    }

    /// Mutation: always render — a note of one camera loses quality to an encode it did not need.
    func testOneCameraIsCopiedAsItIs() async throws {
        let joined = try await join([Self.mirror, Self.mirror])
        let loaded = try await AVURLAsset(url: joined).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(loaded.first)
        let (transform, formats) = try await track.load(.preferredTransform, .formatDescriptions)
        XCTAssertEqual(transform, Self.mirror)
        XCTAssertEqual(formats.first?.mediaSubType, .h264, "the segments were H.264 and were not encoded again")
        try await assertWhiteOnTheRight(joined, at: 1.5, true)
    }

    /// A turned picture fills an upright canvas, its middle in the middle.
    func testAPictureIsPlacedOnTheCanvas() {
        let rotated = CGAffineTransform(rotationAngle: .pi / 2)
        let canvas = CGSize(width: 1080, height: 1920)
        let full = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            .applying(VideoNoteJoin.placement(of: CGSize(width: 1920, height: 1080), transform: rotated, on: canvas))
        XCTAssertEqual(full.minX, 0, accuracy: 0.01)
        XCTAssertEqual(full.minY, 0, accuracy: 0.01)
        XCTAssertEqual(full.width, 1080, accuracy: 0.01)
        XCTAssertEqual(full.height, 1920, accuracy: 0.01)

        let small = CGRect(x: 0, y: 0, width: 1280, height: 720)
            .applying(VideoNoteJoin.placement(of: CGSize(width: 1280, height: 720), transform: rotated, on: canvas))
        XCTAssertEqual(small.width, 1080, accuracy: 0.01, "a smaller camera fills the canvas")
        XCTAssertEqual(small.midX, 540, accuracy: 0.01)
        XCTAssertEqual(small.midY, 960, accuracy: 0.01)
    }

    // MARK: -

    private func assertWhiteOnTheRight(
        _ url: URL, at seconds: Double, _ expected: Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        // Exactly this frame: left to itself the generator may answer with one from the next stretch.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let (left, right) = (try brightness(image, x: 0.25), try brightness(image, x: 0.75))
        XCTAssertGreaterThan(abs(left - right), 100, "no edge in the frame at \(seconds)", file: file, line: line)
        XCTAssertEqual(right > left, expected, "at \(seconds) s: left \(left), right \(right)", file: file, line: line)
    }

    private func brightness(_ image: CGImage, x: CGFloat) throws -> Int {
        let point = CGRect(x: (CGFloat(image.width) * x).rounded(), y: CGFloat(image.height / 2), width: 1, height: 1)
        let pixel = try XCTUnwrap(image.cropping(to: point))
        var byte: UInt8 = 0
        let context = try XCTUnwrap(CGContext(data: &byte, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(byte)
    }

    /// One second at 30 fps, white on the left half and black on the right.
    private func writeSegment(_ transform: CGAffineTransform) async throws -> URL {
        let (width, height) = (Int(Self.size.width), Int(Self.size.height))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("segment-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                for x in 0..<width { for c in 0..<4 { base[y * row + x * 4 + c] = x < width / 2 ? 255 : 0 } }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }
}
