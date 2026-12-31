import Foundation
import SwiftProtobuf

struct ChunkedMessagePlan {
    let messageId: UUID
    let payloads: [Data]
    let originalLength: Int

    /// One frame holding the whole payload — a control carrier, never split. The frame is
    /// `ChunkedMessageCodec.frameWhole`; this is only the shape the pipeline sends.
    static func whole(_ payload: Data, contentType: UInt8, messageId: UUID) -> ChunkedMessagePlan {
        ChunkedMessagePlan(
            messageId: messageId,
            payloads: [ChunkedMessageCodec.frameWhole(payload, contentType: contentType, messageId: messageId)],
            originalLength: payload.count
        )
    }
}

final class ChunkedMessageSender: Sendable {
    static let shared = ChunkedMessageSender()

    private init() {}

    func buildPlan(plaintext: Data, messageId: UUID, contentType: UInt8 = Shared_Proto_Core_V1_ContentType.e2EeSignal.byte) -> ChunkedMessagePlan {
        let payloads = ChunkedMessageCodec.encodeChunks(
            plaintext: plaintext, messageId: messageId, contentType: contentType
        )
        return ChunkedMessagePlan(messageId: messageId, payloads: payloads, originalLength: plaintext.count)
    }

    // Sending lives in `OutboundMessagePipeline.sendToRecipientDevices` — one copy per device of
    // the recipient. The per-account `sendChunks` that was here encrypted to whichever device the
    // pinned key named and left the rest to a fan-out with different guarantees; see the pipeline.
}

enum ChunkedMessageCodec {
    /// `plaintext` as KNST frames — the core's `knst_encode_chunks` since core 0.31, the one
    /// writer of the frame for every client (TODO 94). The core reads them too, and hands over a
    /// `MessagePart` (core 0.98). Empty when the body needs more than `maxChunks` frames.
    static func encodeChunks(plaintext: Data, messageId: UUID, contentType: UInt8) -> [Data] {
        guard let frames = knstEncodeChunks(payload: plaintext, contentType: contentType, messageId: messageId.uuidString) else {
            Log.error("Chunked message exceeds max chunks (\(plaintext.count) bytes)", category: "ChunkedDelivery")
            return []
        }
        return frames
    }

    /// One frame holding the whole payload, whatever its size (`totalChunks == 1`).
    ///
    /// For control carriers — call signal, delivery receipt, ping/ready — which are sent as a
    /// single message and never split. `encodeChunks` would cut a large SDP offer into several
    /// frames that these producers have no way to send, so they must not use it.
    ///
    /// The frame exists here only to carry `contentType` in byte 5: inside the ciphertext, where
    /// the server cannot read it, unlike `SealedInner.content_type`.
    static func frameWhole(_ payload: Data, contentType: UInt8, messageId: UUID) -> Data {
        // A UUID's string is always a valid message id, so the core's null cannot happen here.
        knstFrameWhole(payload: payload, contentType: contentType, messageId: messageId.uuidString) ?? Data()
    }
}
