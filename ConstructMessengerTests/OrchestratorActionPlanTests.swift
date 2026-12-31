//
//  OrchestratorActionPlanTests.swift
//  ConstructMessengerTests
//
//  What an answer of the core says of one message: read by its id, never by position, length or the
//  first action that looks like a verdict.
//
//  2026-08-01: an answer with two actions was read by `actions.count == 1`, the message was ACKed
//  without being decrypted, and the sender's next one diverged the ratchet. Since core 0.108 an
//  answer may also carry earlier messages, whose write had to wait for the store.
//

import XCTest
@testable import Construct_Messenger

final class OrchestratorActionPlanTests: XCTestCase {

    private let device = "6f5e37ac6f5e37ac6f5e37ac6f5e37ac"
    private let id = "88c0835f-98a6-498a-a3d0-732c149eb242"

    private func verdict(_ actions: CfeAction...) -> IncomingRoutingVerdict {
        OrchestratorActionPlan.routingVerdict(on: id, from: device, in: actions)
    }

    private func opened(_ id: String, by device: String) -> CfeAction {
        .messageDecrypted(contactId: device, messageId: id, part: messageParts(Data("hi".utf8), size: 2)[0], envelope: facts())
    }

    private let chore = CfeAction.scheduleTimer(timerId: "gc", delayMs: 1)

    func testEveryKindOfOpenedMessageIsOpened() {
        for action in [
            opened(id, by: device),
            .callSignalDecrypted(contactId: device, messageId: id, protoBytes: Data(), envelope: facts()),
            .controlFrameDecrypted(contactId: device, messageId: id, control: .profile, body: Data(), envelope: facts()),
            .unsupportedMessage(contactId: device, messageId: id, e2eMessageId: "e", contentType: 31, envelope: facts()),
        ] {
            XCTAssertEqual(verdict(chore, action), .opened, "\(action)")
        }
    }

    /// An unread message is a verdict whichever way the core states it: with the error it built, or
    /// with only its reason — an unsealed message names no writer to answer.
    func testAnUnreadMessageIsUnreadable() {
        let reason = CfeAction.notifyError(code: OrchestratorActionPlan.decryptFailedCode, message: "AEAD decryption failed")
        XCTAssertEqual(
            verdict(chore, .sendDecryptionError(contactId: device, messageId: id, payload: Data([1]), enveloped: false), reason),
            .unreadable
        )
        XCTAssertEqual(verdict(reason), .unreadable)
    }

    func testWhatTheCoreDropsHasItsReason() {
        XCTAssertEqual(verdict(.duplicateDropped(messageId: id, recorded: true)), .duplicate(recorded: true))
        XCTAssertEqual(verdict(.duplicateDropped(messageId: id, recorded: false)), .duplicate(recorded: false))
        XCTAssertEqual(
            verdict(.malformedDropped(messageId: id), .notifyError(code: "MALFORMED_WIRE_PAYLOAD", message: "suite 3 is retired")),
            .malformed
        )
    }

    /// A full queue took nothing: the message is still only on the server. Until todo 428 this was
    /// "no decision", and the cursor passed it.
    ///
    /// Mutation: drop the `QUEUE_FULL` case — this reddens.
    func testAQueuedMessageWaits() {
        XCTAssertEqual(verdict(.openReceiving(contactId: device)), .openReceiving)
        XCTAssertEqual(verdict(.messageQueuedPendingInit(contactId: device, queuedCount: 2)), .waiting)
        XCTAssertEqual(verdict(.notifyError(code: "QUEUE_FULL", message: "")), .waiting)
    }

    /// Mutations: drop the id from any case — `.opened` or `.duplicate` for a message that waits,
    /// and the cursor passes it; drop the device from the queue cases.
    func testAnEarlierMessageInTheAnswerDoesNotSpeakForThisOne() {
        let open = CfeAction.openReceiving(contactId: device)
        for earlier in [
            opened("m0", by: "other"),
            .callSignalDecrypted(contactId: "other", messageId: "m0", protoBytes: Data(), envelope: facts()),
            .controlFrameDecrypted(contactId: "other", messageId: "m0", control: .profile, body: Data(), envelope: facts()),
            .unsupportedMessage(contactId: "other", messageId: "m0", e2eMessageId: "e", contentType: 31, envelope: facts()),
            .sendDecryptionError(contactId: "other", messageId: "m0", payload: Data(), enveloped: false),
            .duplicateDropped(messageId: "m0", recorded: true),
            .malformedDropped(messageId: "m0"),
            .openReceiving(contactId: "other"),
            .messageQueuedPendingInit(contactId: "other", queuedCount: 1),
        ] {
            XCTAssertEqual(verdict(earlier, open), .openReceiving, "\(earlier)")
            XCTAssertEqual(verdict(earlier), .none, "\(earlier)")
        }
    }

    func testChoresAloneAreNoVerdict() {
        XCTAssertEqual(verdict(chore), .none)
        XCTAssertEqual(verdict(), .none)
    }
}
