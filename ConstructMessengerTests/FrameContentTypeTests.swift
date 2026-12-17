//
//  FrameContentTypeTests.swift
//  ConstructMessengerTests
//
//  The KNST frame carries the content type in header byte 5, inside the ciphertext, so that the
//  precise type stops riding in `SealedInner.content_type` where the destination server reads it.
//  See decisions/sealed-content-type-inside-the-plaintext-frame.md.
//
//  Acceptance is mutation-based: frame with a constant instead of the argument, and
//  testContentTypeSurvivesTheFrame must go red.
//

import XCTest
@testable import Construct_Messenger

final class FrameContentTypeTests: XCTestCase {

    private let headerSize = 30

    private func frames(_ plaintext: Data, contentType: UInt8, id: UUID = UUID()) -> [Data] {
        ChunkedMessageCodec.encodeChunks(plaintext: plaintext, messageId: id, contentType: contentType)
    }

    /// 21 and 24 are here too: they keep a pre-decrypt hint on `SealedInner`, but the frame must
    /// still be able to carry them.
    func testContentTypeSurvivesTheFrame() {
        for contentType: UInt8 in [0, 1, 12, 13, 14, 21, 23, 24, 25, 26] {
            let payload = Data(repeating: 0x5A, count: 64)
            let framed = frames(payload, contentType: contentType)
            XCTAssertEqual(framed.count, 1)
            XCTAssertEqual(framed[0][5], contentType, "ct=\(contentType)")
            XCTAssertEqual(framed[0].dropFirst(headerSize), payload, "ct=\(contentType) payload must be intact")
        }
    }

    /// Every chunk carries the type, so a lost first chunk cannot leave the message untyped.
    func testEveryChunkCarriesTheType() {
        let big = Data(repeating: 0x11, count: ChunkedDeliveryConfig.chunkPayloadSize * 3 + 7)
        let framed = frames(big, contentType: 14)
        XCTAssertGreaterThan(framed.count, 1, "payload must actually span several chunks")
        XCTAssertEqual(framed.map { $0[5] }, framed.map { _ in 14 })
    }

    /// The type is byte 5 and nothing else; the frame version stays 0x01, because no reader ever
    /// interpreted that byte before.
    func testNothingElseInTheFrameDependsOnTheType() {
        let id = UUID()
        let a = frames(Data(repeating: 0x77, count: 100), contentType: 0, id: id)[0]
        var b = frames(Data(repeating: 0x77, count: 100), contentType: 26, id: id)[0]
        XCTAssertNotEqual(a, b)
        b[5] = 0
        XCTAssertEqual(a, b)
        XCTAssertEqual(a[4], 0x01)
    }
}
