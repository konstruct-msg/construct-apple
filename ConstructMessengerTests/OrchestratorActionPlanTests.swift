//
//  OrchestratorActionPlanTests.swift
//  ConstructMessengerTests
//
//  The composition nothing covered: an orchestrator action list carrying MORE than one
//  instruction.
//
//  Every message in the field logs of 2026-08-01 returned exactly one action — nine of ten. The
//  tenth was an X3DH carrier arriving on an existing session, where the core emitted
//  `applyPqContribution` *and* `checkAckInDb`. `MessageRouter` gated the ACK round-trip on
//  `actions.count == 1`, so that one message was ACKed as delivered without ever being
//  decrypted, and the sender's next message diverged the ratchet into an END_SESSION cycle.
//  (`applyPqContribution` is gone since PQXDH v2; the core decapsulates itself. The lists below
//  pair the ACK question with actions that still exist — the hazard is the pairing, not which.)
//
//  Acceptance is mutation-based: reintroduce any length or position assumption in
//  OrchestratorActionPlan and this file must go red.
//

import XCTest
@testable import Construct_Messenger

final class OrchestratorActionPlanTests: XCTestCase {

    private let peer = "0a1c609f-b37d-4d67-b7b2-b0f8ec16d167"
    private let messageId = "88c0835f-98a6-498a-a3d0-732c149eb242"

    // MARK: - The regression

    /// An ACK-cache miss that is not the only action. The question must be found — missing it
    /// strands the message undecrypted (the 2026-08-01 defect).
    func testAckMissAmongOtherActions_IsRecovered() {
        let plan = OrchestratorActionPlan(actions: [
            .scheduleTimer(timerId: "cooldown_expired:\(peer)", delayMs: 5068),
            .checkAckInDb(messageId: messageId)
        ])

        XCTAssertEqual(plan.ackCheckMessageId, messageId,
                       "checkAckInDb must be found even when it is not the only action")
    }

    /// Order is the core's business, not ours. The same pair reversed must read identically.
    func testInstructionOrderIsIrrelevant() {
        let forward = OrchestratorActionPlan(actions: [
            .scheduleTimer(timerId: "cooldown_expired:\(peer)", delayMs: 5068),
            .checkAckInDb(messageId: messageId)
        ])
        let reversed = OrchestratorActionPlan(actions: [
            .checkAckInDb(messageId: messageId),
            .scheduleTimer(timerId: "cooldown_expired:\(peer)", delayMs: 5068)
        ])

        XCTAssertEqual(forward.ackCheckMessageId, reversed.ackCheckMessageId)
    }

    // MARK: - The pre-existing single-action shapes must keep working

    /// The shape the old `count == 1` guard handled, and the only one it handled.
    func testLoneAckCheck_StillRecovered() {
        let plan = OrchestratorActionPlan(actions: [.checkAckInDb(messageId: messageId)])

        XCTAssertEqual(plan.ackCheckMessageId, messageId)
    }

    /// An ordinary message on an established session: no ACK question.
    func testPlainDecrypt_AsksNothing() {
        let plan = OrchestratorActionPlan(actions: [
            .messageDecrypted(contactId: peer, messageId: messageId, part: messageParts(Data("hi".utf8), size: 2)[0]),
            .saveToSecureStore(slot: .session(contactId: peer), data: Data(repeating: 1, count: 430)),
            .persistAck(messageId: messageId, timestamp: 1_785_615_000)
        ])

        XCTAssertNil(plan.ackCheckMessageId)
    }

    func testEmptyActions_AskNothing() {
        let plan = OrchestratorActionPlan(actions: [])

        XCTAssertNil(plan.ackCheckMessageId)
    }

    // MARK: - Routing verdict

    /// An unread message is a verdict whichever way the core states it, with the error it built
    /// beside the persist chore, or with only its reason. Read as `.none` it would be logged as
    /// "no routing decision" and the error would not be sent. (Device logs 2026-08-19 show the
    /// shape: a named decision beside a chore read as unknown.)
    func testAnUnreadMessage_IsAnUnreadableVerdict() {
        XCTAssertEqual(OrchestratorActionPlan.routingVerdict(from: [
            .persistAck(messageId: messageId, timestamp: 1),
            .sendDecryptionError(contactId: peer, messageId: messageId, payload: Data([1]), enveloped: false),
            .notifyError(code: OrchestratorActionPlan.decryptFailedCode, message: "AEAD decryption failed")
        ]), .unreadable)
        XCTAssertEqual(OrchestratorActionPlan.routingVerdict(from: [
            .notifyError(code: OrchestratorActionPlan.decryptFailedCode, message: "AEAD decryption failed")
        ]), .unreadable)
    }

    /// A payload that does not parse is a verdict of its own, ahead of the reason the core logs
    /// beside it. Read as `.none` (all it was before core 0.28) it is logged as an undecided
    /// message — an ERROR — and no processed record is written.
    func testAMalformedPayload_IsAMalformedVerdict() {
        XCTAssertEqual(OrchestratorActionPlan.routingVerdict(from: [
            .malformedDropped(messageId: messageId),
            .notifyError(code: "MALFORMED_WIRE_PAYLOAD", message: "suite 3 is retired")
        ]), .malformed(messageId: messageId))
    }

    /// A message of a type this version does not know (core 0.106) is a verdict of its own, with the
    /// frame's id for its placeholder. Read as `.none` it would be logged as an undecided message and
    /// no row would say it came. Mutation: drop the case — this reddens.
    func testAMessageThisVersionCannotShow_IsAnUnsupportedVerdict() {
        XCTAssertEqual(OrchestratorActionPlan.routingVerdict(from: [
            .saveToSecureStore(slot: .session(contactId: peer), data: Data([1])),
            .unsupportedMessage(contactId: peer, messageId: messageId, e2eMessageId: "e2e-1", contentType: 31)
        ]), .unsupported(e2eMessageId: "e2e-1", contentType: 31))
    }

    func testTimerAlone_IsNotARoutingVerdict() {
        let verdict = OrchestratorActionPlan.routingVerdict(from: [
            .scheduleTimer(timerId: "cooldown_expired:\(peer)", delayMs: 100)
        ])
        XCTAssertEqual(verdict, .none, "a timer without a named decision is still nothing to route")
    }

    func testEmptyList_IsNone() {
        XCTAssertEqual(OrchestratorActionPlan.routingVerdict(from: []), .none)
    }

    /// Order is the core's. The first named verdict in the list wins, matching the
    /// scan MessageRouter used to do inline.
    func testFirstNamedVerdictWinsRegardlessOfChores() {
        let decrypted = OrchestratorActionPlan.routingVerdict(from: [
            .scheduleTimer(timerId: "x", delayMs: 1),
            .messageDecrypted(contactId: peer, messageId: messageId, part: messageParts(Data("hi".utf8), size: 2)[0]),
            .sendDecryptionError(contactId: peer, messageId: messageId, payload: Data([1]), enveloped: false)
        ])
        XCTAssertEqual(decrypted, .decrypted)
    }
}
