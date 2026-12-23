//
//  AnimatedPictureTests.swift
//  ConstructMessengerTests
//
//  A GIF or animated WebP left as a JPEG of its first frame, and nothing played one that arrived
//  (2026-12-23). The GIFs here are written block by block, the WebP by libwebp: ImageIO writes
//  neither comments nor a frame that covers part of the canvas, and no WebP at all. How a file is
//  taken apart is the core's and tested there (`media::picture`).
//

import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Construct_Messenger

final class AnimatedPictureTests: XCTestCase {

    // MARK: - The file

    /// The system decodes what the core left of the file to the same frames.
    func testMetadataGoesAndEveryFrameStays() throws {
        for (type, source) in Samples.animated {
            XCTAssertNotNil(source.range(of: Samples.secret), "\(type): the source must carry the secret")
            let file = try XCTUnwrap(pictureFile(data: source), type)
            XCTAssertEqual(file.mimeType, type)
            XCTAssertNil(file.bytes.range(of: Samples.secret), type)

            let before = try XCTUnwrap(CGImageSourceCreateWithData(source as CFData, nil))
            let after = try XCTUnwrap(CGImageSourceCreateWithData(file.bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetCount(after), 3, type)
            for index in 0..<3 {
                XCTAssertEqual(try pixels(before, index), try pixels(after, index), "\(type) frame \(index)")
            }
        }
    }

    /// ImageIO writes no WebP, so an original one could not be sent. Orientation 6 is what turns
    /// this one upright; the camera's name goes.
    @MainActor
    func testAnOriginalStillWebPIsSentUprightAndClean() throws {
        let data = Samples.stillWebP
        XCTAssertNotNil(data.range(of: Data("CAMERA".utf8)))
        let photo = try MediaManager.preparePhoto(MediaAttachment(
            originalData: data, mimeType: "image/webp", displayImage: PlatformImage(data: data), quality: .original))
        XCTAssertEqual(photo.mimeType, "image/webp")
        XCTAssertNil(photo.bytes.range(of: Data("CAMERA".utf8)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(photo.bytes as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertEqual(properties?[kCGImagePropertyOrientation] as? Int, 6)
    }

    // MARK: - Sending

    @MainActor
    func testItIsSentWithItsFramesAtEitherQuality() throws {
        for (type, data) in Samples.animated {
            for quality in [MediaQuality.compressed, .original] {
                // The library names it by the type it was stored under; the bytes decide.
                let attachment = MediaAttachment(
                    originalData: data, mimeType: "image/jpeg", displayImage: PlatformImage(data: data), quality: quality)
                let photo = try MediaManager.preparePhoto(attachment)
                XCTAssertEqual(photo.mimeType, type, "\(quality)")
                XCTAssertEqual(pictureFile(data: photo.bytes)?.delaysMs.count, 3, "\(type) \(quality)")
                XCTAssertNil(photo.bytes.range(of: Samples.secret), "\(type) \(quality)")
                XCTAssertEqual([photo.width, photo.height], [8, 4])
                XCTAssertNotNil(photo.thumbnail)
            }
        }
    }

    /// An original still GIF was refused: ImageIO's copy keeps the GIF dictionary, which is
    /// nobody's metadata, and the check did not know it.
    @MainActor
    func testAStillGIFGoesAsAPhotoAndItsOriginalIsClean() throws {
        let data = GIFBytes.still()
        XCTAssertNotNil(data.range(of: Samples.secret))
        let compressed = try MediaManager.preparePhoto(
            MediaAttachment(originalData: data, mimeType: "image/gif", displayImage: PlatformImage(data: data)))
        XCTAssertNotEqual(compressed.mimeType, "image/gif")
        let original = try MediaManager.preparePhoto(MediaAttachment(
            originalData: data, mimeType: "image/gif", displayImage: PlatformImage(data: data), quality: .original))
        XCTAssertNil(original.bytes.range(of: Samples.secret))
        XCTAssertNotNil(PlatformImage(data: original.bytes))
    }

    @MainActor
    func testWhatArrivesIsKnownForAnAnimation() throws {
        for (type, data) in Samples.animated {
            let photo = try MediaManager.preparePhoto(
                MediaAttachment(originalData: data, mimeType: type, displayImage: PlatformImage(data: data)))
            let album = MediaWireCodec.albumContent(mediaList: [photo.descriptor()], caption: "", quoted: nil).mediaAlbum
            XCTAssertEqual(album.items.first?.mediaType, type == "image/gif" ? .animated : .image)
            let media = try XCTUnwrap(parseMediaContent(from: XCTUnwrap(MediaWireCodec.mediaJSON(from: album))))
            XCTAssertNotNil(AnimatedPictureSource(item: try XCTUnwrap(media.mediaItems.first)), type)
        }
        XCTAssertNil(AnimatedPictureSource(
            item: ["mediaType": "image/png", "mediaId": "a", "mediaUrl": "b", "mediaKey": "AA=="]))
    }

    /// Sharing and saving hand over the file, not the frame on screen.
    @MainActor
    func testAnAnimationIsSharedAsAFileAndAStillWebPAsAPicture() throws {
        func item(_ data: Data, _ type: String) -> [String: Any] {
            let id = "share-test-\(UUID().uuidString)"
            MediaManager.shared.storeInMemoryCache(data, mediaId: id)
            return ["mediaId": id, "mediaType": type]
        }
        for (type, data) in Samples.animated {
            let url = try XCTUnwrap(AnimatedPictureSource.localFile(for: item(data, type)), type)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertEqual(url.pathExtension, type == "image/gif" ? "gif" : "webp")
            XCTAssertEqual(pictureFile(data: try Data(contentsOf: url))?.delaysMs.count, 3)
        }
        XCTAssertNil(AnimatedPictureSource.localFile(for: item(Samples.stillWebP, "image/webp")))
    }

    func testADroppedAnimationKeepsItsBytes() throws {
        for (type, data) in Samples.animated {
            let dropped = try XCTUnwrap(DroppedPicture(data: data), type)
            XCTAssertTrue(dropped.attachment.isAnimated, type)
            XCTAssertEqual(dropped.attachment.mimeType, type)
        }
        XCTAssertFalse(try XCTUnwrap(DroppedPicture(data: GIFBytes.still())).attachment.isAnimated)
        XCTAssertNil(DroppedPicture(data: Data("text".utf8)))
        XCTAssertEqual(DroppedPicture.preferredType { [.gif, .image, .tiff].contains($0) }, .gif)
        XCTAssertEqual(DroppedPicture.preferredType { [.webP, .image].contains($0) }, .webP)
        XCTAssertEqual(DroppedPicture.preferredType { $0 == .image }, .image)
        XCTAssertNil(DroppedPicture.preferredType { _ in false })
    }

    // MARK: - Playing

    /// The second frame covers the left half only: the right half is still the first frame's.
    func testAPartialFrameIsDrawnOverTheOneBefore() async throws {
        for (type, data) in Samples.animated {
            let animation = try XCTUnwrap(PictureAnimation(data, maxPixelSize: 1024), type)
            let decoded = await animation.frame(1)
            let frame = try pixels(try XCTUnwrap(decoded, type))
            XCTAssertEqual(Array(frame[0..<3]), GIFBytes.green, type)
            XCTAssertEqual(Array(frame[7 * 4..<7 * 4 + 3]), GIFBytes.red, type)
        }
    }

    func testFramesAreDecodedAtTheSizeTheyAreDrawn() async throws {
        let animation = try XCTUnwrap(PictureAnimation(GIFBytes.animated(), maxPixelSize: 4))
        let frame = await animation.frame(0)
        XCTAssertEqual(frame?.width, 4)
    }

    func testWhatIsNotPlayed() {
        XCTAssertNil(PictureAnimation(GIFBytes.still(), maxPixelSize: 1024))
        XCTAssertNil(PictureAnimation(Samples.stillWebP, maxPixelSize: 1024))
        XCTAssertNil(PictureAnimation(Data("text".utf8), maxPixelSize: 1024))
        XCTAssertEqual(PictureAnimation(GIFBytes.animated(delays: [5, 0, 120]), maxPixelSize: 8)?.delays, [0.05, 0.1, 1.2])
        XCTAssertNil(PictureAnimation(GIFBytes.animated(claiming: (60_000, 60_000)), maxPixelSize: 1024),
                     "a canvas of 14 GB must not be decoded")
        // ImageIO itself refuses the size above; these two are on either side of our own limit.
        XCTAssertNotNil(PictureAnimation(GIFBytes.animated(claiming: (4096, 4096)), maxPixelSize: 64))
        XCTAssertNil(PictureAnimation(GIFBytes.animated(claiming: (4097, 4096)), maxPixelSize: 64))
    }

    @MainActor
    func testFramesChangeOnScreenAndOnlyThere() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        let animation = try XCTUnwrap(PictureAnimation(GIFBytes.animated(delays: [3, 3, 3]), maxPixelSize: 1024))

        let shown = AnimatedFrameView()
        shown.frame = CGRect(x: 0, y: 100, width: 80, height: 40)
        window.addSubview(shown)
        shown.play(animation, gravity: .resizeAspectFill)

        let below = AnimatedFrameView()
        below.frame = CGRect(x: 0, y: window.bounds.height + 500, width: 80, height: 40)
        window.addSubview(below)
        below.play(animation, gravity: .resizeAspectFill)

        var firstPixels: [[UInt8]] = []
        let end = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < end, Set(firstPixels).count < 3 {
            try await Task.sleep(for: .milliseconds(10))
            guard let contents = shown.frameLayer.contents else { continue }
            firstPixels.append(Array(try pixels(contents as! CGImage)[0..<3]))
        }
        XCTAssertEqual(Set(firstPixels), [GIFBytes.red, GIFBytes.green, GIFBytes.blue])
        XCTAssertNil(below.frameLayer.contents, "decoded below the screen")
        XCTAssertEqual(shown.frameLayer.frame, shown.bounds)

        shown.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(100))
        let last = shown.frameLayer.contents as! CGImage
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(last === (shown.frameLayer.contents as! CGImage), "plays after leaving the window")
    }

    /// The bubble, the album tile and the full-screen page each start the animation by themselves:
    /// a GIF and a WebP side by side in the album.
    @MainActor
    func testEveryPlaceThatShowsAMessagesAnimationPlaysIt() async throws {
        let items: [[String: Any]] = Samples.animated.map { type, data in
            let id = "animation-test-\(UUID().uuidString)"
            MediaManager.shared.storeInMemoryCache(data, mediaId: id)
            return ["mediaId": id, "mediaUrl": "", "mediaKey": Data(repeating: 1, count: 32).base64EncodedString(),
                    "mediaType": type, "size": 100, "width": 8, "height": 4]
        }
        func message(_ items: [[String: Any]]) -> some View {
            MediaMessageView(
                mediaContent: MediaMessageContent(caption: "", mediaItems: items), message: row(),
                isSelected: false, onTapFullScreen: nil)
        }
        try await assertPlays(1, "bubble") { message([items[0]]) }
        try await assertPlays(2, "album") { message(items) }
        try await assertPlays(1, "full screen") {
            MediaGalleryPage(
                message: row(), itemIndex: 0, mediaItem: items[0], dismissOffset: .constant(0), onDismiss: {})
        }
    }

    // MARK: - Helpers

    private func row() -> TranscriptRow {
        let id = UUID().uuidString
        return TranscriptRow(MessageRecord(
            id: id, chatId: "c", fromUserId: "peer", toUserId: "me",
            isSentByMe: false, timestamp: Date(), orderKey: id, body: Data(), contentType: .regular,
            deliveryStatus: .delivered, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
            replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), revision: 0)
    }

    @MainActor
    private func assertPlays(
        _ count: Int, _ place: String, @ViewBuilder _ view: () -> some View,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func playing(in view: UIView) -> [AnimatedFrameView] {
            ((view as? AnimatedFrameView).map { [$0] } ?? []) + view.subviews.flatMap(playing)
        }
        var seen: [ObjectIdentifier: Set<[UInt8]>] = [:]
        let end = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < end, seen.values.filter({ $0.count == 3 }).count < count {
            try await Task.sleep(for: .milliseconds(10))
            for view in playing(in: window) where view.bounds.width > 0 {
                guard let contents = view.frameLayer.contents else { continue }
                seen[ObjectIdentifier(view), default: []].insert(Array(try pixels(contents as! CGImage)[0..<3]))
            }
        }
        XCTAssertEqual(seen.values.filter { $0.count == 3 }.count, count, place, file: file, line: line)
    }

    private func pixels(_ source: CGImageSource, _ index: Int) throws -> [UInt8] {
        try pixels(try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil)))
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}

private enum Samples {
    static let secret = Data("taken at 40.1792 44.4991".utf8)
    /// Both have the same three frames, the secret beside them, and 30 ms a frame.
    static let animated = [("image/gif", GIFBytes.animated(delays: [3, 3, 3])), ("image/webp", webP)]

    /// webpmux: three lossless frames, the second 4×4 at the left, the secret as XMP.
    private static let webP = hex(
        "52494646d400000057454250565038580a00000006000000070000030000414e494d06000000000000000000414e4d46" +
        "280000000000000000000700000300001e0000005650384c0f0000002f07c000000710fd8ffe0722a2ff0100414e4d46" +
        "280000000000000000000300000300001e0000005650384c0f0000002f03c0000007d0ff88fe0722a2ff0100414e4d46" +
        "280000000000000000000700000300001e0000005650384c0f0000002f07c000000710d1fffe0722a2ff0100584d5020" +
        "1800000074616b656e2061742034302e313739322034342e34393931")

    /// 60×30 with EXIF: orientation 6, made by CAMERA.
    static let stillWebP = hex(
        "524946469200000057454250565038580a000000080000003b00001d0000565038203e0000005003009d012a3c001e00" +
        "3e6d369748a4232221240800800d896700760000469428996000fef0e8f7ffeb6bdb786507fffdc1c7fd838ffb071faf" +
        "00000000455849462e0000004d4d002a000000080002010f000200000007000000260112000300000001000600000000" +
        "000043414d4552410000")

    private static func hex(_ text: String) -> Data {
        let digits = Array(text)
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
    }
}

/// GIFs of 8×4: red, then the left half green, then all blue.
private enum GIFBytes {
    static let red: [UInt8] = [255, 0, 0], green: [UInt8] = [0, 255, 0], blue: [UInt8] = [0, 0, 255]

    static func animated(delays: [UInt16] = [5, 5, 5], claiming size: (UInt16, UInt16) = (8, 4)) -> Data {
        var data = header(size)
        data += application("NETSCAPE2.0", [[1, 0, 0]])
        data += comment
        data += application("XMP DataXMP", [[UInt8](Samples.secret)])
        data += frame(color: 0, width: 8, delay: delays[0])
        data += frame(color: 1, width: 4, delay: delays[1])
        data += comment
        data += frame(color: 2, width: 8, delay: delays[2])
        data.append(0x3B)
        return data + Samples.secret
    }

    static func still() -> Data {
        var data = header((8, 4))
        data += comment
        data += frame(color: 0, width: 8, delay: 0)
        data.append(0x3B)
        return data
    }

    private static func header(_ size: (UInt16, UInt16)) -> Data {
        var data = Data("GIF89a".utf8)
        data += little(size.0) + little(size.1)
        data += [0x91, 0, 0]          // a global table of four colours
        data += red + green + blue + [0, 0, 0]
        return data
    }

    private static var comment: Data {
        Data([0x21, 0xFE, UInt8(Samples.secret.count)]) + Samples.secret + Data([0])
    }

    private static func application(_ name: String, _ blocks: [[UInt8]]) -> Data {
        var data = Data([0x21, 0xFF, 11]) + Data(name.utf8)
        for block in blocks { data += [UInt8(block.count)] + block }
        return data + Data([0])
    }

    private static func frame(color: UInt8, width: UInt16, delay: UInt16) -> Data {
        var data = Data([0x21, 0xF9, 4, 0x04])
        data += little(delay)
        data += [0, 0]
        data += [0x2C, 0, 0, 0, 0] + little(width) + little(4) + [0]
        // Codes of 8 bits: 128 clears the table, 129 ends. 32 pixels do not widen the code.
        let codes = [128] + [UInt8](repeating: color, count: Int(width) * 4) + [129]
        data += [7, UInt8(codes.count)] + codes + [0]
        return data
    }

    private static func little(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
}
