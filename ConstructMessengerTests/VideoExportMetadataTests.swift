//
//  VideoExportMetadataTests.swift
//  ConstructMessengerTests
//
//  A sent video carries the picture and nothing about where or when it was shot. The source
//  here is written with a location and a capture date, as a camera writes them; the exported
//  file must hold neither, at every quality — passthrough included — and keep the orientation,
//  which is the track's transform rather than metadata. Passthrough keeps the transform; the
//  compressed qualities render the picture upright, so what is checked is the picture's shape.
//
//  And since 2026-10-04 the compressed qualities are HEVC, scaled to fit their box, SDR, at most
//  30 frames a second — about half the bytes H.264 took.
//

import XCTest
import AVFoundation
import CoreVideo
@testable import Construct_Messenger

@MainActor
final class VideoExportMetadataTests: XCTestCase {

    func testExportCarriesNoSourceMetadata() async throws {
        let source = try await Self.writeSourceVideo()
        let sourceMetadata = try await AVURLAsset(url: source).load(.metadata)
        XCTAssertFalse(sourceMetadata.isEmpty, "the source must carry metadata, or this proves nothing")

        for quality in VideoQuality.allCases {
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("export-\(quality.rawValue)-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: out) }
            _ = try await MediaManager.transcodeVideo(
                asset: AVURLAsset(url: source), to: out, quality: quality, onProgress: nil)

            let exported = AVURLAsset(url: out)
            let items = try await exported.load(.metadata)
            XCTAssertTrue(items.isEmpty, "\(quality): \(items.map { $0.identifier?.rawValue ?? "?" })")
            // The container stamps its own creation time — the moment of export, which the send
            // already reveals. What must not survive is the moment of capture.
            let creationDate = try await exported.load(.creationDate)?.load(.dateValue)
            XCTAssertNotEqual(creationDate, Self.captured, "\(quality): the capture date survived")
            let (width, height) = try await Self.uprightSize(of: exported)
            XCTAssertLessThan(width, height, "\(quality): the portrait picture must stay portrait")
        }
    }

    func testCompressedQualitiesAreHEVCInTheirBoxAt30fpsSDR() async throws {
        let source = try await Self.writeSourceVideo(width: 1920, height: 1080, fps: 60)
        for (quality, box) in [(VideoQuality.p720, (1280, 720)), (.p1080, (1920, 1080))] {
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("hevc-\(quality.rawValue)-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: out) }
            _ = try await MediaManager.transcodeVideo(
                asset: AVURLAsset(url: source), to: out, quality: quality, onProgress: nil)

            let track = try await XCTUnwrapAsync(await AVURLAsset(url: out).loadTracks(withMediaType: .video).first)
            let (formats, fps) = try await track.load(.formatDescriptions, .nominalFrameRate)
            let format = try XCTUnwrap(formats.first)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC, "\(quality)")
            let primaries = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
            XCTAssertEqual(primaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String, "\(quality)")
            XCTAssertLessThanOrEqual(fps, MediaManager.maxSentFrameRate + 0.5, "\(quality)")

            // Source is 1920×1080 turned a quarter: upright it is 1080×1920, fitted to the box.
            let (width, height) = try await Self.uprightSize(of: AVURLAsset(url: out))
            XCTAssertEqual(height, box.0, "\(quality): the long edge fills the box")
            XCTAssertLessThanOrEqual(width, box.1, "\(quality)")
            XCTAssertEqual(width % 2, 0, "\(quality): even dimensions")
        }
    }

    /// A video note keeps the centre 3:4 of the frame — what the viewfinder showed — at 720×960.
    func testVideoNoteIsTheCentreThreeByFourAt720x960() async throws {
        let source = try await Self.writeSourceVideo(width: 1920, height: 1080, fps: 30)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("note-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        _ = try await MediaManager.transcodeVideo(
            asset: AVURLAsset(url: source), to: out, render: MediaManager.videoNoteRender, onProgress: nil)

        let (width, height) = try await Self.uprightSize(of: AVURLAsset(url: out))
        XCTAssertEqual(width, 720)
        XCTAssertEqual(height, 960)
        let tracks = try await AVURLAsset(url: out).loadTracks(withMediaType: .video)
        let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC)
    }

    /// What is sent has the size its quality names, whole. Mutation: no limit — the preset's own
    /// rate, several times that.
    func testACompressedVideoKeepsToItsRate() async throws {
        let source = try await Self.writeSourceVideo(width: 1280, height: 720, fps: 30, seconds: 4, busy: true, bitRate: 16_000_000)
        let natural = try await Self.rate(of: source)
        XCTAssertGreaterThan(natural, 6_000_000, "the source must be larger than the limit, or this proves nothing")

        for render in [MediaManager.videoNoteRender, try XCTUnwrap(VideoQuality.p720.render)] {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("rate-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: out) }
            _ = try await MediaManager.transcodeVideo(asset: AVURLAsset(url: source), to: out, render: render, onProgress: nil)
            let rate = try await Self.rate(of: out)
            XCTAssertLessThan(rate, render.bitsPerSecond * 1.5, "this picture is hard to encode; without a limit it takes three times as much")
            let duration = try await AVURLAsset(url: out).load(.duration).seconds
            XCTAssertEqual(duration, 4, accuracy: 0.1, "the limit cut the video short")
        }
    }

    /// Encoding a small video again must not make it larger.
    func testTheLimitIsTheLowerOfTheQualitysAndTheSources() {
        XCTAssertEqual(MediaManager.lengthLimit(bitsPerSecond: 2_000_000, sourceRate: 8_000_000, seconds: 10), 2_500_000)
        XCTAssertEqual(MediaManager.lengthLimit(bitsPerSecond: 2_000_000, sourceRate: 800_000, seconds: 10), 1_000_000)
        XCTAssertEqual(MediaManager.lengthLimit(bitsPerSecond: 2_000_000, sourceRate: 0, seconds: 10), 2_500_000)
    }

    private static func rate(of url: URL) async throws -> Double {
        let bytes = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        return try await Double(bytes) * 8 / AVURLAsset(url: url).load(.duration).seconds
    }

    /// The displayed size: the track's natural size through its transform.
    private static func uprightSize(of asset: AVURLAsset) async throws -> (Int, Int) {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let upright = size.applying(transform)
        return (Int(abs(upright.width).rounded()), Int(abs(upright.height).rounded()))
    }

    /// A coarse pattern that moves: every block changes every frame, and stays soft enough for an
    /// encoder to trade its quality for size, which pure noise is not.
    private static func fill(_ buffer: CVPixelBuffer, frame: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt32.self) else { return }
        let row = CVPixelBufferGetBytesPerRow(buffer) / 4
        for y in 0..<CVPixelBufferGetHeight(buffer) {
            for x in 0..<CVPixelBufferGetWidth(buffer) {
                let cell = UInt32(truncatingIfNeeded: ((x + frame * 5) / 5) &* 73_856_093 ^ ((y + frame * 3) / 5) &* 19_349_663)
                base[y * row + x] = (cell &* 2_654_435_761) & 0x007F_7F7F | 0xFF40_4040
            }
        }
    }

    private static let captured = ISO8601DateFormatter().date(from: "2026-09-30T12:00:00+04:00")

    private static let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)

    private func XCTUnwrapAsync<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    /// A 0.5 s H.264 file — 64×32 by default, wider than tall — turned a quarter so it displays
    /// portrait, with a location and a creation date. `busy`: something to encode in every frame.
    private static func writeSourceVideo(
        width: Int = 64, height: Int = 32, fps: Int32 = 30, seconds: Double = 0.5,
        busy: Bool = false, bitRate: Int? = nil
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("source-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let location = AVMutableMetadataItem()
        location.identifier = .quickTimeMetadataLocationISO6709
        location.value = "+40.1792+044.4991/" as NSString
        let created = AVMutableMetadataItem()
        created.identifier = .quickTimeMetadataCreationDate
        created.value = "2026-09-30T12:00:00+0400" as NSString
        writer.metadata = [location, created]

        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ]
        if let bitRate { settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: bitRate] }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        input.transform = rotation
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<Int(Double(fps) * seconds) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            if busy, let buffer { fill(buffer, frame: frame) }
            adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }
}
