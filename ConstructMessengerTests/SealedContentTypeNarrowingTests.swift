//
//  SealedContentTypeNarrowingTests.swift
//  ConstructMessengerTests
//
//  Call signal (12), delivery receipt (14) and ping/ready (25/26) stopped announcing themselves
//  on `SealedInner.content_type` on 2026-08-03. The type now rides in KNST header byte 5, inside
//  the ciphertext, so the destination server can no longer tell a receipt from a message body or
//  see that a call is being set up.
//
//  Two types deliberately stay on `SealedInner`, and that residue is not an oversight:
//  END_SESSION (21) carries no ciphertext to hide a frame in, and SESSION_RESET_INIT (24) is
//  wire-identical to an ordinary X3DH carrier, so the receiver must know before it decrypts.
//  `testOnlyPostDecryptOpsAreFramed` is what keeps someone from "finishing the job" and making
//  either one unroutable.
//
//  See decisions/sealed-content-type-inside-the-plaintext-frame.md.
//

import XCTest
@testable import Construct_Messenger

final class SealedContentTypeNarrowingTests: XCTestCase {

    /// Every type that moved off `SealedInner` rides in the frame — type and payload both. If byte 5
    /// were written as a constant, this goes red.
    func testHiddenTypesRideInTheFrame() {
        for contentType: UInt8 in [12, 14, 25, 26] {
            let payload = Data((0..<200).map { UInt8($0 % 251) })
            let framed = ChunkedMessageCodec.frameWhole(payload, contentType: contentType, messageId: UUID())
            XCTAssertEqual(framed[5], contentType, "ct=\(contentType)")
            XCTAssertEqual(framed.suffix(payload.count), payload, "ct=\(contentType) payload must be exact")
        }
    }

    /// A WebRTC offer's SDP can exceed `chunkPayloadSize`, and `sendCallSignalProto` sends exactly
    /// one message. `encodeChunks` would split it into frames that producer has no way to send —
    /// the call would simply never connect. `frameWhole` must stay whole at any size.
    func testFrameWholeStaysOneFrameAboveTheChunkSize() {
        let big = Data(repeating: 0x3C, count: ChunkedDeliveryConfig.chunkPayloadSize * 2 + 11)
        let framed = ChunkedMessageCodec.frameWhole(big, contentType: 12, messageId: UUID())

        XCTAssertEqual(framed.count, 30 + big.count)
        XCTAssertEqual(framed.suffix(big.count), big, "a large SDP must arrive whole")
        XCTAssertEqual(Array(framed[24...25]), [0, 1], "one frame, not a first chunk")
    }

    /// Only ops that are acted on *after* decryption may be framed.
    ///
    /// END_SESSION and SESSION_RESET_INIT must return nil: framing either would hide it from the
    /// pre-decrypt dispatch it depends on — END_SESSION has no ciphertext, and an SRI cannot be
    /// distinguished from an ordinary X3DH carrier by its body.
    func testOnlyPostDecryptOpsAreFramed() {
        XCTAssertEqual(SessionControlCodec.frameContentType(for: .ping), 25)
        XCTAssertEqual(SessionControlCodec.frameContentType(for: .ready), 26)

        XCTAssertNil(SessionControlCodec.frameContentType(for: .end),
                     "END_SESSION must keep its pre-decrypt hint — it has no ciphertext to hide in")
        XCTAssertNil(SessionControlCodec.frameContentType(for: .resetInit),
                     "SESSION_RESET_INIT must keep its pre-decrypt hint — it looks like a plain X3DH carrier")
        XCTAssertNil(SessionControlCodec.frameContentType(for: .unspecified))
    }

    /// The framed type and the op table must agree, or a ping would be framed as 25 and then
    /// dispatched as something else on arrival. Same class of defect the frame exists to end.
    func testFramedTypeAgreesWithTheOpTable() {
        for op: SessionControlCodec.Op in [.ping, .ready] {
            let framed = try? XCTUnwrap(SessionControlCodec.frameContentType(for: op))
            XCTAssertEqual(SessionControlCodec.op(forContentType: Int(framed ?? 0)), op,
                           "\(op) must round-trip through the frame byte")
        }
    }
}
