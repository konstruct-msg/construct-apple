//
//  ControlSignalNotAChatRowTests.swift
//  ConstructMessengerTests
//
//  A handshake ping must never become a chat bubble.
//
//  It did. When ping/ready moved into KNST byte 5 (`cf157f64`) the envelope started carrying
//  `.unspecified` for them — the point of the change, since the server should learn nothing. But
//  `SessionCoordinator.saveMessage`, the session-init persistence path, still asked the envelope
//  what the message was. It got "ordinary message" for every ping and persisted the binary
//  `SessionControl` payload as a row. `MessageRouter` was updated to read the frame; this second
//  dispatch site was not, and nothing failed — the same one-fact-two-carriers shape the frame move
//  was supposed to end.
//
//  Two independent defences, because one of them had been silently load-bearing: the type must be
//  readable from the frame when the envelope says nothing, and a control payload that reaches
//  storage anyway must still be classified as control rather than text.
//

import XCTest
@testable import Construct_Messenger

final class ControlSignalNotAChatRowTests: XCTestCase {

    /// The envelope says nothing — the point of the frame, since the server should learn nothing —
    /// and the core still hands a ping or a ready over as a control frame, never as a message.
    @MainActor
    func testPingAndReadyComeAsControlFrames() throws {
        let (writer, writerId) = try makeTestDevice()
        let (reader, readerId) = try makeTestDevice()
        _ = try writer.initSession(contactId: readerId, recipientBundle: try reader.pqxdhTestBundle())
        _ = try reader.pqxdhTestReceive(from: writer, first: try writer.encryptToWire(contactId: readerId, plaintext: Data("first".utf8)))
        for (op, type, control) in [(SessionControlCodec.Op.ping, UInt8(25), ControlType.sessionPing), (.ready, 26, .sessionReady)] {
            let payload = SessionControlCodec.encodePayload(op: op, nonce: "n")
            let frame = ChunkedMessageCodec.frameWhole(payload, contentType: type, messageId: UUID())
            let id = UUID().uuidString
            var actions = try reader.handleEvent(event: .messageReceived(
                messageId: id, from: writerId, data: try writer.encryptToWire(contactId: readerId, plaintext: frame),
                senderCertificate: nil, envelopeSession: nil
            ))
            if actions == [.checkAckInDb(messageId: id)] {
                actions = try reader.handleEvent(event: .ackDbResult(messageId: id, isProcessed: false))
            }
            XCTAssertEqual(OrchestratorActionPlan.routingVerdict(from: actions), .controlFrameDecrypted)
            let frames = MessageRouter.controlFrames(in: actions)
            XCTAssertEqual(frames.map(\.control), [control])
            XCTAssertEqual(frames.map(\.body), [payload])
            XCTAssertEqual(SessionControlCodec.op(forContentType: Int(type)), op)
        }
        XCTAssertNil(SessionControlCodec.op(forContentType: 0), "a site that asks only the envelope sees an ordinary message")
    }

    /// Second line of defence. The at-rest classifier used to recognise control payloads by their
    /// magic-string prefixes; `SessionControl` is not a string, so once the strings were gone it
    /// was blind. A leaked ping was therefore stamped `.regular` and rendered.
    func testBinaryControlPayloadIsClassifiedAsControlNotText() {
        let ping = SessionControlCodec.encodePayload(op: .ping, nonce: UUID().uuidString)
        XCTAssertEqual(MessageContentType.infer(from: ping), .sessionPing,
                       "a bare SessionControl body must never be stamped .regular — .regular renders")

        let ready = SessionControlCodec.encodePayload(op: .ready, nonce: "n")
        XCTAssertEqual(MessageContentType.infer(from: ready), .sessionReady)
    }

    /// And the classifier must not start eating ordinary messages: `.regular` is what makes a
    /// message visible, so a false positive here silently deletes user text from the transcript.
    /// That is a worse failure than the leak it guards against.
    func testOrdinaryTextIsStillRegular() {
        for text in ["Привет", "hello", "9", "", "{\"type\":\"voice\"}", String(repeating: "a", count: 500)] {
            XCTAssertEqual(MessageContentType.infer(from: Data(text.utf8)), .regular,
                           "\(text.prefix(20)) must stay visible")
        }
    }

    /// A CTM1-wrapped text body whose bytes happen to look protobuf-ish must also stay visible —
    /// the binary check is deliberately confined to raw, unwrapped bodies.
    func testWrappedTextIsNeverMistakenForControl() {
        let wrapped = LocalMessagePayload.encodeText("\u{08}\u{01}\u{12}$not-a-control-signal")
        XCTAssertEqual(MessageContentType.infer(from: wrapped), .regular)
    }
}
