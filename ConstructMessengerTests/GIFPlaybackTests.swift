//
//  GIFPlaybackTests.swift
//  ConstructMessengerTests
//
//  A GIF left as a JPEG of its first frame, and nothing played one that arrived (2026-12-23).
//  The files here are written block by block: ImageIO writes neither comments nor a frame that
//  covers part of the canvas.
//

import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Construct_Messenger

final class GIFPlaybackTests: XCTestCase {

    // MARK: - The file

    func testMetadataGoesAndEveryFrameStays() throws {
        let source = GIFBytes.animated()
        XCTAssertNotNil(source.range(of: GIFBytes.secret), "the source must carry the secret, or this proves nothing")

        let file = try XCTUnwrap(GIFFile(source))
        XCTAssertNil(file.bytes.range(of: GIFBytes.secret))
        XCTAssertNil(file.bytes.range(of: Data("XMP".utf8)))
        XCTAssertEqual(file.bytes.last, 0x3B, "what follows the end of the file must go")
        XCTAssertNotNil(file.bytes.range(of: Data("NETSCAPE2.0".utf8)), "it must still repeat in other apps")

        let before = try XCTUnwrap(CGImageSourceCreateWithData(source as CFData, nil))
        let after = try XCTUnwrap(CGImageSourceCreateWithData(file.bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(after), 3)
        for index in 0..<3 {
            XCTAssertEqual(try pixels(before, index), try pixels(after, index), "frame \(index)")
        }
    }

    func testSizeAndDelays() throws {
        let file = try XCTUnwrap(GIFFile(GIFBytes.animated(delays: [5, 0, 120])))
        XCTAssertEqual([file.width, file.height], [8, 4])
        XCTAssertEqual(file.delays, [0.05, 0.1, 1.2], "a delay of 0 is a tenth of a second, as in browsers")
        XCTAssertTrue(file.isAnimated)
    }

    func testAStillGIFIsNotAnimated() throws {
        XCTAssertFalse(try XCTUnwrap(GIFFile(GIFBytes.still())).isAnimated)
    }

    func testBrokenFiles() throws {
        let whole = try XCTUnwrap(GIFFile(GIFBytes.animated())).bytes
        XCTAssertEqual(GIFFile(whole.dropLast())?.bytes, whole, "a missing end marker is put back")
        XCTAssertNil(GIFFile(whole.dropLast(4)), "ends inside a frame")
        XCTAssertNil(GIFFile(Data("GIF89a".utf8)))
        XCTAssertNil(GIFFile(Data("not a gif at all".utf8)))
        XCTAssertNil(GIFFile(Data()))
    }

    /// Bytes cut out of a larger buffer do not start at index 0.
    func testASliceIsRead() {
        let slice = (Data([1, 2, 3]) + GIFBytes.animated()).dropFirst(3)
        XCTAssertEqual(GIFFile(slice)?.delays.count, 3)
    }

    // MARK: - Sending

    @MainActor
    func testAGIFIsSentWithItsFramesAtEitherQuality() throws {
        let data = GIFBytes.animated()
        for quality in [MediaQuality.compressed, .original] {
            // The library names it by the type it was stored under; the bytes decide.
            let attachment = MediaAttachment(
                originalData: data, mimeType: "image/jpeg", displayImage: PlatformImage(data: data), quality: quality)
            let photo = try MediaManager.preparePhoto(attachment)
            XCTAssertEqual(photo.mimeType, "image/gif", "\(quality)")
            XCTAssertEqual(GIFFile(photo.bytes)?.delays.count, 3, "\(quality)")
            XCTAssertNil(photo.bytes.range(of: GIFBytes.secret), "\(quality)")
            XCTAssertEqual([photo.width, photo.height], [8, 4])
            XCTAssertNotNil(photo.thumbnail)
        }
    }

    /// An original still GIF was refused: ImageIO's copy keeps the GIF dictionary, which is
    /// nobody's metadata, and the check did not know it.
    @MainActor
    func testAStillGIFGoesAsAPhotoAndItsOriginalIsClean() throws {
        let data = GIFBytes.still()
        XCTAssertNotNil(data.range(of: GIFBytes.secret))
        let compressed = try MediaManager.preparePhoto(
            MediaAttachment(originalData: data, mimeType: "image/gif", displayImage: PlatformImage(data: data)))
        XCTAssertNotEqual(compressed.mimeType, "image/gif")
        let original = try MediaManager.preparePhoto(MediaAttachment(
            originalData: data, mimeType: "image/gif", displayImage: PlatformImage(data: data), quality: .original))
        XCTAssertNil(original.bytes.range(of: GIFBytes.secret))
        XCTAssertNotNil(PlatformImage(data: original.bytes))
    }

    @MainActor
    func testWhatArrivesIsKnownForAGIF() throws {
        let data = GIFBytes.animated()
        let photo = try MediaManager.preparePhoto(
            MediaAttachment(originalData: data, mimeType: "image/gif", displayImage: PlatformImage(data: data)))
        let album = MediaWireCodec.albumContent(mediaList: [photo.descriptor()], caption: "", quoted: nil).mediaAlbum
        XCTAssertEqual(album.items.first?.mediaType, .animated)
        let media = try XCTUnwrap(parseMediaContent(from: XCTUnwrap(MediaWireCodec.mediaJSON(from: album))))
        XCTAssertNotNil(GIFSource(item: try XCTUnwrap(media.mediaItems.first)))
        XCTAssertNil(GIFSource(item: ["mediaType": "image/png", "mediaId": "a", "mediaUrl": "b", "mediaKey": "AA=="]))
    }

    func testADroppedGIFKeepsItsBytes() throws {
        let dropped = try XCTUnwrap(DroppedPicture(data: GIFBytes.animated()))
        XCTAssertTrue(dropped.attachment.isAnimated)
        XCTAssertFalse(try XCTUnwrap(DroppedPicture(data: GIFBytes.still())).attachment.isAnimated)
        XCTAssertNil(DroppedPicture(data: Data("text".utf8)))
        XCTAssertEqual(DroppedPicture.preferredType { [.gif, .image, .tiff].contains($0) }, .gif)
        XCTAssertEqual(DroppedPicture.preferredType { $0 == .image }, .image)
        XCTAssertNil(DroppedPicture.preferredType { _ in false })
    }

    // MARK: - Playing

    /// The second frame covers the left half only: the right half is still the first frame's.
    func testAPartialFrameIsDrawnOverTheOneBefore() async throws {
        let animation = try XCTUnwrap(GIFAnimation(GIFBytes.animated(), maxPixelSize: 1024))
        let decoded = await animation.frame(1)
        let frame = try pixels(try XCTUnwrap(decoded))
        XCTAssertEqual(Array(frame[0..<3]), GIFBytes.green)
        XCTAssertEqual(Array(frame[7 * 4..<7 * 4 + 3]), GIFBytes.red)
    }

    func testFramesAreDecodedAtTheSizeTheyAreDrawn() async throws {
        let animation = try XCTUnwrap(GIFAnimation(GIFBytes.animated(), maxPixelSize: 4))
        let frame = await animation.frame(0)
        XCTAssertEqual(frame?.width, 4)
    }

    func testWhatIsNotPlayed() {
        XCTAssertNil(GIFAnimation(GIFBytes.still(), maxPixelSize: 1024))
        XCTAssertNil(GIFAnimation(Data("text".utf8), maxPixelSize: 1024))
        XCTAssertNil(GIFAnimation(GIFBytes.animated(claiming: (60_000, 60_000)), maxPixelSize: 1024),
                     "a canvas of 14 GB must not be decoded")
        // ImageIO itself refuses the size above; these two are on either side of our own limit.
        XCTAssertNotNil(GIFAnimation(GIFBytes.animated(claiming: (4096, 4096)), maxPixelSize: 64))
        XCTAssertNil(GIFAnimation(GIFBytes.animated(claiming: (4097, 4096)), maxPixelSize: 64))
    }

    @MainActor
    func testFramesChangeOnScreenAndOnlyThere() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        let animation = try XCTUnwrap(GIFAnimation(GIFBytes.animated(delays: [3, 3, 3]), maxPixelSize: 1024))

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

    /// The bubble, the album tile and the full-screen page each start the GIF by themselves.
    @MainActor
    func testEveryPlaceThatShowsAMessagesGIFPlaysIt() async throws {
        let items: [[String: Any]] = (0..<2).map { _ in
            let id = "gif-test-\(UUID().uuidString)"
            MediaManager.shared.storeInMemoryCache(GIFBytes.animated(delays: [3, 3, 3]), mediaId: id)
            return ["mediaId": id, "mediaUrl": "", "mediaKey": Data(repeating: 1, count: 32).base64EncodedString(),
                    "mediaType": "image/gif", "size": 100, "width": 8, "height": 4]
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

/// GIFs of 8×4: red, then the left half green, then all blue.
private enum GIFBytes {
    static let secret = Data("taken at 40.1792 44.4991".utf8)
    static let red: [UInt8] = [255, 0, 0], green: [UInt8] = [0, 255, 0], blue: [UInt8] = [0, 0, 255]

    static func animated(delays: [UInt16] = [5, 5, 5], claiming size: (UInt16, UInt16) = (8, 4)) -> Data {
        var data = header(size)
        data += application("NETSCAPE2.0", [[1, 0, 0]])
        data += comment
        data += application("XMP DataXMP", [[UInt8](secret)])
        data += frame(color: 0, width: 8, delay: delays[0])
        data += frame(color: 1, width: 4, delay: delays[1])
        data += comment
        data += frame(color: 2, width: 8, delay: delays[2])
        data.append(0x3B)
        return data + secret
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
        Data([0x21, 0xFE, UInt8(secret.count)]) + secret + Data([0])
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
