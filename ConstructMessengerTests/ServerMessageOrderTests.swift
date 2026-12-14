import XCTest
@testable import Construct_Messenger

final class ServerMessageOrderTests: XCTestCase {
    func testPendingDateIsPassedAsMilliseconds() {
        XCTAssertEqual(
            ServerMessageOrder.pending(localMessageId: "AbC", composedAt: Date(timeIntervalSince1970: 1.2)),
            transcriptPendingKey(composedAtMs: 1_200, messageId: "AbC")
        )
    }

    func testStreamParserCarriesEnvelopeMetadataAndCursorIntoChatMessage() {
        var envelope = Shared_Proto_Core_V1_Envelope()
        envelope.messageID = "message-id"
        envelope.sender.userID = "sender"
        envelope.recipient.userID = "recipient"
        envelope.timestamp = 1
        envelope.contentType = .sessionReset
        envelope.serverMetadata.serverTimestamp = 1_700_000_001_001
        envelope.serverMetadata.messageNumber = 7

        var response = Shared_Proto_Services_V1_MessageStreamResponse()
        response.message = envelope
        response.streamCursor = "1700000001001-42"

        guard case .message(let message, let cursor)? = MessageStreamParser.parse(response) else {
            return XCTFail("expected a parsed message event")
        }

        XCTAssertEqual(cursor, "1700000001001-42")
        XCTAssertEqual(
            message.serverOrderKey,
            transcriptServerKey(timestampMs: 1_700_000_001_001, sequence: 7, legacyCursor: "1700000001001-42")
        )
    }
}
