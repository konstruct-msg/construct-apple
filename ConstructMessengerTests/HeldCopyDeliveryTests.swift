//
//  HeldCopyDeliveryTests.swift
//  ConstructMessengerTests
//
//  A copy whose answer was lost is sent again as it was encrypted, so the server knows it for the
//  same message (todo 435). Real store; the encryption and the network are scripts.
//

import CryptoKit
import SwiftProtobuf
import XCTest
@testable import Construct_Messenger

@MainActor
final class HeldCopyDeliveryTests: XCTestCase {

    private struct NoAnswer: Error {}
    private struct RefusingStore: HeldCopyStore {
        struct Closed: Error {}
        func hold(messageId: String, deviceId: String, frames: [Data], now: Date) throws { throw Closed() }
        func held(messageId: String, deviceId: String, now: Date) throws -> [LocalHeldFrame] { throw Closed() }
        func done(messageId: String, deviceId: String, index: UInt32) throws { throw Closed() }
    }
    private struct Sent: Equatable {
        let payload: Data
        let index: Int
        let count: Int
        init(_ payload: Data, _ index: Int, _ count: Int) { self.payload = payload; self.index = index; self.count = count }
    }

    private let message = "d4c1e7f2-6f31-4d6c-9c58-6c1c0f7d2a11"
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var session: LocalStoreSession!
    private var store: (any HeldCopyStore)!
    /// How many times the copy was encrypted; each time gives other bytes, as a ratchet does.
    private var encryptions: UInt8 = 0
    private var sent: [Sent] = []
    private var pauses = 0
    /// What the next sends come to; `nil` is an accepted one.
    private var script: [Result<SendMessageResponse, Error>?] = []

    override func setUp() async throws {
        try await super.setUp()
        session = .inMemoryForTesting()
        store = LocalStoreHeldCopyStore(session: session)
    }

    private func answer(_ status: String, retryable: Bool = true, errorCode: String = "") -> Result<SendMessageResponse, Error> {
        .success(SendMessageResponse(messageId: "server", status: status, retryable: retryable, errorCode: errorCode))
    }

    private func held(_ device: String = "devA", now: Date? = nil) throws -> [Data] {
        try store.held(messageId: message, deviceId: device, now: now ?? t0).map(\.payload)
    }

    @discardableResult
    private func deliver(
        frames: Int = 1, device: String = "devA", row: Bool = true, encryptAgain: Bool = false, now: Date? = nil,
        onSend: @escaping () throws -> Void = {}
    ) async throws -> [SendMessageResponse] {
        try await HeldCopyDelivery(
            messageId: row ? message : nil, deviceId: device, store: store,
            encrypt: {
                self.encryptions += 1
                return (0..<frames).map { Data([self.encryptions, UInt8($0)]) }
            },
            send: { payload, index, count in
                try onSend()
                self.sent.append(Sent(payload, index, count))
                let next = self.script.isEmpty ? nil : self.script.removeFirst()
                return try (next ?? self.answer("sent")).get()
            },
            pause: { self.pauses += 1 }
        ).deliver(encryptAgain: encryptAgain, now: now ?? t0)
    }

    /// Mutation: hold after the send.
    func testACopyIsHeldBeforeItLeavesAndNotAfterItIsTaken() async throws {
        var atSend: [Data] = []
        try await deliver { atSend = try self.held() }
        XCTAssertEqual(atSend, [Data([1, 0])])
        XCTAssertEqual(try held(), [])
    }

    /// The defect: the answer was lost, the retry encrypted again, and the peer had two messages.
    /// Mutation: ignore what is held.
    func testARetryAfterALostAnswerSendsTheSameBytes() async throws {
        script = [.failure(NoAnswer())]
        do { try await deliver(); XCTFail("the lost answer must reach the caller") } catch is NoAnswer {}
        try await deliver()
        XCTAssertEqual(sent, [Sent(Data([1, 0]), 0, 1), Sent(Data([1, 0]), 0, 1)])
        XCTAssertEqual(encryptions, 1)
        XCTAssertEqual(try held(), [])
    }

    /// Mutations: number the rest from 0; count what is left instead of what there was; keep a
    /// taken frame; go on after a failure; no pause, or one before the first frame.
    func testOnlyTheFramesNotTakenGoAgainUnderTheirOwnNumbers() async throws {
        script = [nil, answer("failed", errorCode: "rateLimit")]
        let first = try await deliver(frames: 3)
        XCTAssertEqual(first.map(\.status), ["sent", "failed"], "a partial copy never reassembles: the rest waits")
        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(try held(), [Data([1, 1]), Data([1, 2])])

        sent = []
        let second = try await deliver(frames: 3)
        XCTAssertEqual(sent, [Sent(Data([1, 1]), 1, 3), Sent(Data([1, 2]), 2, 3)])
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(encryptions, 1)
        XCTAssertEqual(pauses, 2)
    }

    /// The server holds it and will deliver it, but the row stays queued: the retry must not make
    /// a second message of it. Mutation: let go of a frame on any answer.
    func testACopyTheServerQueuedIsSentAgainAsItWas() async throws {
        script = [answer("queued")]
        try await deliver()
        try await deliver()
        XCTAssertEqual(sent.map(\.payload), [Data([1, 0]), Data([1, 0])])
    }

    /// A DECRYPTION_ERROR: the device has the bytes and could not read them.
    /// Mutations: ignore `encryptAgain`; do not hold the new copy.
    func testACopyTheDeviceCouldNotReadIsEncryptedAgainAndHeldAnew() async throws {
        script = [.failure(NoAnswer()), .failure(NoAnswer())]
        try? await deliver()
        try? await deliver(encryptAgain: true)
        XCTAssertEqual(sent.map(\.payload), [Data([1, 0]), Data([2, 0])])
        XCTAssertEqual(try held(), [Data([2, 0])])
    }

    /// Until 2026-12-20 this waited in the queue for good: the session was replaced and the bytes
    /// could never be sealed again. Mutation: let the error through.
    func testAHeldFirstFlightThatCannotBeSealedIsEncryptedAgain() async throws {
        script = [.failure(NoAnswer()), .failure(FirstFlightNotSealed(reason: "other handshake"))]
        try? await deliver()
        try await deliver()
        XCTAssertEqual(sent.map(\.payload), [Data([1, 0]), Data([1, 0]), Data([2, 0])])
        XCTAssertEqual(try held(), [])
    }

    /// Just encrypted and not sealable: once, not in a loop.
    func testANewCopyThatCannotBeSealedIsTheCallersError() async throws {
        script = [.failure(FirstFlightNotSealed(reason: "no session"))]
        do { try await deliver(); XCTFail("must reach the caller") } catch is FirstFlightNotSealed {}
        XCTAssertEqual(encryptions, 1)
    }

    /// Mutations: keep a copy refused for good; let go of one that may be tried again; let go of
    /// the refused frame only.
    func testOnlyACopyRefusedForGoodIsEncryptedAgain() async throws {
        script = [answer("failed", retryable: true, errorCode: "rateLimit")]
        try await deliver(frames: 2)
        XCTAssertEqual(try held(), [Data([1, 0]), Data([1, 1])])

        script = [answer("blocked", retryable: false)]
        try await deliver(frames: 2)
        XCTAssertEqual(try held(), [])

        // The ratchet that wrote it is retired, so these bytes are dead even if the server allows
        // another try.
        script = [answer("failed", retryable: true, errorCode: "encryptionFailed")]
        try await deliver(frames: 2)
        XCTAssertEqual(try held(), [])
    }

    func testEachDeviceHasItsOwnCopy() async throws {
        script = [.failure(NoAnswer()), .failure(NoAnswer())]
        try? await deliver(device: "devA")
        try? await deliver(device: "devB")
        XCTAssertEqual(try held("devA"), [Data([1, 0])])
        XCTAssertEqual(try held("devB"), [Data([2, 0])])
    }

    /// A receipt or a key has no row and no retry. Mutation: hold it anyway.
    func testAControlIsNotHeld() async throws {
        var atSend: [Data] = [Data()]
        try await deliver(row: false) { atSend = try self.held() }
        XCTAssertEqual(atSend, [])
    }

    /// Past the server's memory of it the same bytes would be a second message as well; the core's
    /// rule, seven days.
    func testACopyTooOldIsEncryptedAgain() async throws {
        script = [.failure(NoAnswer())]
        try? await deliver()
        try await deliver(now: t0.addingTimeInterval(7 * 24 * 3600))
        XCTAssertEqual(sent.map(\.payload), [Data([1, 0]), Data([2, 0])])
    }

    /// A receipt or a DECRYPTION_ERROR names the server's id. Known before the send, it finds the
    /// message even when no answer came.
    func testTheServersIdIsKnownWhenTheAnswerIsLost() async throws {
        script = [.failure(NoAnswer())]
        try? await deliver()
        let serverId = try sealedCopyName(message: Data([1, 0])).messageId
        XCTAssertEqual(try LocalStoreServerMessageIdStore(session: session).localId(forServerId: serverId), message)
    }

    /// A store that does not write costs the protection, not the message.
    func testAMessageGoesEvenWhenItCannotBeHeld() async throws {
        store = RefusingStore()
        let answers = try await deliver()
        XCTAssertEqual(answers.map(\.status), ["sent"])
    }
}

/// The name of a sealed copy on the wire.
@MainActor
final class SealedCopyTagTests: XCTestCase {

    private let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation

    private func tag(payload: Data, envelope: Data? = nil) async throws -> Data {
        let bytes = try await StealthSenderService.shared.buildSealedInner(
            recipientUserId: "14f28d31-0000-0000-0000-000000000001",
            certBytes: Data([0x01]), recipientIdentityKey: key, encryptedPayload: payload,
            contentType: .generic, sessionEnvelope: envelope
        )
        return try Shared_Proto_Core_V1_SealedInner(serializedBytes: bytes).deliveryTag
    }

    /// Mutations: a random tag; the tag of the envelope, which is sealed anew each time.
    func testTheTagIsOfTheEncryptedBytesNotOfTheirSeal() async throws {
        let payload = Data([0xAA, 0xBB])
        let expected = try sealedCopyName(message: payload).deliveryTag
        let direct = try await tag(payload: payload)
        let first = try await tag(payload: payload, envelope: Data([1]))
        let second = try await tag(payload: payload, envelope: Data([2]))
        XCTAssertEqual([direct, first, second], [expected, expected, expected])
        let other = try await tag(payload: Data([0xAA, 0xBC]))
        XCTAssertNotEqual(other, expected)
    }

    /// Mutation: name it by its empty payload — nothing to name, and the error is never sent.
    func testADecryptionErrorIsNamedByItsEnvelope() async throws {
        let named = try await tag(payload: Data(), envelope: Data([7, 7]))
        XCTAssertEqual(named, try sealedCopyName(message: Data([7, 7])).deliveryTag)
    }
}
