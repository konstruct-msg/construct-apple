//
//  MessagePartsTests.swift
//  ConstructMessengerTests
//
//  A long message arrives in parts, each its own envelope. The core's store puts them together
//  (its own tests cover that); these cover what this app does around it: which messages reach the
//  store, what happens to an envelope whose part waits, and how a message that never completes is
//  reported. Real router, real cores.
//

import CoreData
import SwiftProtobuf
import XCTest
@testable import Construct_Messenger

/// `body` cut in parts as the core hands them over, `size` bytes each.
func messageParts(
    _ body: Data, size: Int, id: String = UUID().uuidString.lowercased(),
    contentType: UInt8 = Shared_Proto_Core_V1_ContentType.e2EeSignal.byte
) -> [MessagePart] {
    let pieces = stride(from: 0, to: body.count, by: size).map { Data(body.dropFirst($0).prefix(size)) }
    return pieces.enumerated().map { index, piece in
        MessagePart(
            contentType: contentType, e2eMessageId: id, index: UInt16(index), total: UInt16(pieces.count),
            length: UInt32(body.count), body: piece
        )
    }
}

/// A store that keeps nothing, as a closed one.
private struct RefusingPartStore: MessagePartStore {
    struct Closed: Error {}
    func accept(senderId: String, part: MessagePart, receivedAt: Date) throws -> LocalPartOutcome { throw Closed() }
    func giveUp(now: Date) throws -> [LocalLostMessage] { throw Closed() }
}

/// Counts how often the store is asked what was lost.
private final class CountingPartStore: MessagePartStore, @unchecked Sendable {
    private(set) var asked: [Date] = []
    func accept(senderId: String, part: MessagePart, receivedAt: Date) throws -> LocalPartOutcome { .waiting }
    func giveUp(now: Date) throws -> [LocalLostMessage] { asked.append(now); return [] }
}

@MainActor
final class MessagePartsTests: XCTestCase {
    private let alice = "a11ce000-0000-4000-8000-000000000001"
    private var parts: MessageParts!
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() async throws {
        try await super.setUp()
        LocalRepositories.useMessagePartsForTesting(LocalStoreMessagePartStore(session: .inMemoryForTesting()))
        parts = MessageParts()
    }

    override func tearDown() async throws {
        LocalRepositories.useLocalStoreForTesting(nil)
        try await super.tearDown()
    }

    /// Mutation: hand the store one sender for everybody — the intruder's part completes the message.
    func testTheLastPartGivesTheWholeBodyAndOnlyFromItsSender() throws {
        let body = Data((0..<250).map { UInt8($0) })
        let p = messageParts(body, size: 100)
        XCTAssertNil(try parts.accept(senderId: alice, part: p[0], now: t0))
        XCTAssertNil(try parts.accept(senderId: alice, part: p[2], now: t0))
        XCTAssertNil(try parts.accept(senderId: "intruder", part: p[1], now: t0))
        XCTAssertEqual(try parts.accept(senderId: alice, part: p[1], now: t0), body)
    }

    /// Two parts that say more bytes than they bring. Mutation: do not count the refusal.
    func testADamagedPartIsDroppedAndCounted() throws {
        var damaged = messageParts(Data(repeating: 1, count: 10), size: 5)
        damaged[0].length = 11
        damaged[1].length = 11
        let before = PerformanceMetrics.shared.count(event: .undeliveredNoReceipt)
        XCTAssertNil(try parts.accept(senderId: alice, part: damaged[0], now: t0))
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .undeliveredNoReceipt), before, "waiting is no loss")
        XCTAssertNil(try parts.accept(senderId: alice, part: damaged[1], now: t0))
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .undeliveredNoReceipt), before + 1)
    }

    /// Any later message makes a loss known, not only another part of the lost one.
    ///
    /// Mutation: do not record the lost message — the last assertion reddens.
    func testAMessageThatNeverCompletedIsReportedByTheNextOne() throws {
        let before = PerformanceMetrics.shared.count(event: .chunkReassemblyExpired)
        _ = try parts.accept(senderId: alice, part: messageParts(Data(repeating: 1, count: 20), size: 10)[0], now: t0)
        let whole = messageParts(Data("hi".utf8), size: 10)[0]
        _ = try parts.accept(senderId: "bob", part: whole, now: t0.addingTimeInterval(6 * 24 * 3600))
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .chunkReassemblyExpired), before, "it may still come")
        _ = try parts.accept(senderId: "bob", part: whole, now: t0.addingTimeInterval(8 * 24 * 3600))
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .chunkReassemblyExpired), before + 1)
    }

    /// Mutation: look on every message — the count is 4.
    func testTheStoreIsAskedForLossesOncePerHour() throws {
        let store = CountingPartStore()
        LocalRepositories.useMessagePartsForTesting(store)
        let part = messageParts(Data(repeating: 1, count: 20), size: 10)[0]
        let hour = MessageParts.giveUpInterval
        for after in [0, 1, hour - 1, hour] {
            _ = try parts.accept(senderId: alice, part: part, now: t0.addingTimeInterval(after))
        }
        XCTAssertEqual(store.asked, [t0, t0.addingTimeInterval(hour)])
    }

    /// Mutation: give the id back as it is — the first assertion reddens.
    func testAnAllZeroIdIsNoRowId() {
        let body = Data([1])
        XCTAssertNil(messageParts(body, size: 1, id: "00000000-0000-0000-0000-000000000000")[0].rowId)
        XCTAssertEqual(messageParts(body, size: 1, id: "6f9619ff-8b86-d011-b42d-00cf4fc964ff")[0].rowId, "6f9619ff-8b86-d011-b42d-00cf4fc964ff")
    }
}

/// From the envelopes of a contact to the transcript.
@MainActor
final class MessageInPartsReceiveTests: XCTestCase {
    private let me = "a11ce000-0000-4000-8000-0000000000aa"
    private let contactAccount = "a11ce000-0000-4000-8000-0000000000bb"

    private var mine: OrchestratorCore!
    private var mineId = ""
    private var contact: OrchestratorCore!
    private var contactId = ""
    private var certificate: SenderCertificate!
    private var coreBefore: OrchestratorCore?
    private var savedUserId: String?
    private var router: MessageRouter!
    private var partStore: LocalStoreMessagePartStore!

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId(me)
        (mine, mineId) = try makeTestDevice()
        (contact, contactId) = try makeTestDevice()
        _ = try contact.reopenSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        _ = try mine.pqxdhTestReceive(from: contact, first: try contact.encryptToWire(contactId: mineId, plaintext: Data("first".utf8)))
        certificate = try TestCertificateServer.shared.certificate(for: contact, account: contactAccount)
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = mine

        // The store this app runs on, the core's too.
        let session = LocalStoreSession.inMemoryForTesting()
        LocalRepositories.useLocalStoreForTesting(session)
        partStore = LocalStoreMessagePartStore(session: session)
        router = MessageRouter()
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        LocalRepositories.useProcessedMessagesForTesting(nil)
        LocalRepositories.usePeerDevicesForTesting(nil)
        LocalRepositories.useContactsForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useMessagePartsForTesting(nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        try await super.tearDown()
    }

    /// Out of order, each in its own envelope: one row, under the sender's id, and every envelope is
    /// remembered as handled — its key is spent, so a redelivery could not be read.
    ///
    /// Mutations: do not mark the envelope of a waiting part; take the row id from the envelope.
    func testALongMessageBecomesOneRow() throws {
        let text = String(repeating: "the quick brown fox. ", count: 500)
        let id = UUID()
        let frames = ChunkedMessageCodec.encodeChunks(plaintext: Data(text.utf8), messageId: id, contentType: 1)
        XCTAssertEqual(frames.count, 3, "the fixture: a message in three parts")

        var envelopes: [String] = []
        for frame in [frames[2], frames[0], frames[1]] {
            XCTAssertNil(try LocalRepositories.messages.message(id.uuidString.lowercased()), "not before the last part")
            envelopes.append(try receive(frame))
        }

        let row = try XCTUnwrap(try LocalRepositories.messages.message(id.uuidString.lowercased()))
        XCTAssertEqual(LocalMessagePayload.decode(row.body).plainText, text)
        XCTAssertEqual(row.fromUserId, contactAccount)
        for envelope in envelopes {
            XCTAssertTrue(PersistentACKStore.shared.isProcessed(envelope))
        }
        XCTAssertEqual(try partStore.giveUp(now: .distantFuture), [], "nothing is left waiting")
    }

    /// No sender cuts a control frame in parts. One that comes so is dropped before it is kept, or
    /// its last part would become a chat message.
    ///
    /// Mutation: drop the control check before `MessageParts.accept` — the store holds a part.
    func testAPartOfAControlFrameIsNotKept() throws {
        let receipt = Shared_Proto_Core_V1_ContentType.deliveryReceipt.byte
        let frames = ChunkedMessageCodec.encodeChunks(
            plaintext: Data(repeating: 0x41, count: ChunkedDeliveryConfig.chunkPayloadSize + 1), messageId: UUID(), contentType: receipt
        )
        XCTAssertEqual(frames.count, 2, "the fixture")
        let first = try receive(frames[0])
        XCTAssertEqual(try partStore.giveUp(now: .distantFuture), [])
        XCTAssertTrue(PersistentACKStore.shared.isProcessed(first))
    }

    /// A part the store did not take stays with the core, which hands it out on the next launch: the
    /// message is whole then. The core has it, so its envelope is marked all the same.
    ///
    /// Mutation: call `openedHandled` when the part was not kept — no row.
    func testAPartTheStoreDidNotTakeComesAgain() throws {
        let id = UUID()
        let text = String(repeating: "a", count: ChunkedDeliveryConfig.chunkPayloadSize + 1)
        let frames = ChunkedMessageCodec.encodeChunks(plaintext: Data(text.utf8), messageId: id, contentType: 1)
        XCTAssertEqual(frames.count, 2, "the fixture")
        LocalRepositories.useMessagePartsForTesting(RefusingPartStore())
        let refused = try receive(frames[0])
        XCTAssertTrue(PersistentACKStore.shared.isProcessed(refused))
        LocalRepositories.useMessagePartsForTesting(partStore)
        _ = try receive(frames[1])
        XCTAssertNil(try LocalRepositories.messages.message(id.uuidString.lowercased()))

        SessionActionExecutor.shared.execute(try CryptoManager.shared.handleOrchestratorEvent(.appLaunched))

        let row = try XCTUnwrap(try LocalRepositories.messages.message(id.uuidString.lowercased()))
        XCTAssertEqual(LocalMessagePayload.decode(row.body).plainText, text)
    }

    /// One frame as the contact's device sends it. Returns the envelope's id, which is not the
    /// message's.
    private func receive(_ frame: Data) throws -> String {
        let envelope = UUID().uuidString.lowercased()
        router.routeIncomingMessage(ChatMessage(
            id: envelope, from: contactAccount, to: me, timestamp: UInt64(Date().timeIntervalSince1970),
            senderDeviceId: contactId, senderCertificate: certificate,
            rawPayload: try contact.encryptToWire(contactId: mineId, plaintext: frame)
        ))
        return envelope
    }
}
