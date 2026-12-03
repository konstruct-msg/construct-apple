//
//  ReactionStoreTests.swift
//  ConstructMessengerTests
//
//  `Reactions` over `ReactionStore` (messages B3): a reaction is a Reaction row, never a Message.
//  Orphans (target missing) stay until the target arrives or the 7-day TTL — the store decides
//  which reaction is an orphan, as the crate's `expire_reactions` does. Run on both
//  implementations — Core Data here, `LocalStore` in the subclass below; the two hooks are how
//  each holds a target message.
//

import XCTest
import CoreData
@testable import Construct_Messenger

@MainActor
class ReactionStoreTests: XCTestCase {

    /// The store, a way to hold a target message under the id given as given, and the number of
    /// transcript rows.
    func makeStore() -> (
        reactions: any ReactionStore, holdMessage: (String) throws -> Void, messageCount: () throws -> Int
    ) {
        let container = PersistenceController(inMemory: true).container
        let context = container.viewContext
        return (
            CoreDataReactionStore(container: container),
            { id in
                // A raw row, as rows were written before ids were lowercased at the seam.
                let msg = Message(context: context)
                msg.id = id
                msg.fromUserId = "11111111-2222-4333-8444-555555555555"
                msg.toUserId = "00000000-0000-4000-8000-000000000000"
                msg.timestamp = Date(timeIntervalSince1970: 1_700_000_000)
                msg.isSentByMe = false
                msg.encryptedContent = Data()
                msg.retryCount = 0
                try context.save()
            },
            { try context.count(for: Message.fetchRequest()) }
        )
    }

    private var store: (any ReactionStore)!
    private var holdMessage: ((String) throws -> Void)!
    private var messageCount: (() throws -> Int)!
    private let day: Int64 = 24 * 60 * 60 * 1000

    private let target = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    private let reactor = "11111111-2222-4333-8444-555555555555"
    private let t0: Int64 = 1_700_000_000_000
    private let t1: Int64 = 1_700_000_000_500

    override func setUp() async throws {
        try await super.setUp()
        (store, holdMessage, messageCount) = makeStore()
    }

    override func tearDown() async throws {
        store = nil
        holdMessage = nil
        messageCount = nil
        try await super.tearDown()
    }

    @discardableResult
    private func apply(
        emoji: String,
        action: Int,
        ts: Int64,
        now: Int64? = nil,
        target: String? = nil,
        reactor: String? = nil
    ) -> ReactionDecision {
        Reactions.applyIncoming(
            targetMessageId: target ?? self.target,
            reactorUserId: reactor ?? self.reactor,
            actionRawValue: action,
            emoji: emoji,
            payloadTimestampMs: ts,
            fallbackTimestampMs: 0,
            nowMs: now ?? ts,
            store: store
        )
    }

    private func stored() -> ReactionRecord? {
        try? store.reaction(on: target, by: reactor)
    }

    private func insertTargetMessage(id: String? = nil) {
        XCTAssertNoThrow(try holdMessage(id ?? target))
    }

    func testAddCreatesRow_NotAMessage() {
        XCTAssertEqual(apply(emoji: "❤️", action: 1, ts: t0), .set(emoji: "❤️", timestampMs: t0))
        let row = stored()
        XCTAssertEqual(row?.emoji, "❤️")
        XCTAssertEqual(row?.timestampMs, t0)
        XCTAssertEqual(row?.targetMessageId, target)
        XCTAssertEqual(row?.reactorUserId, reactor)

        XCTAssertEqual(try messageCount(), 0, "a reaction must never become a transcript row")
    }

    func testNewerAddReplacesEmoji() {
        apply(emoji: "😂", action: 1, ts: t0)
        XCTAssertEqual(apply(emoji: "🔥", action: 1, ts: t1), .set(emoji: "🔥", timestampMs: t1))
        XCTAssertEqual(stored()?.emoji, "🔥")
        XCTAssertEqual(try store.reactions(on: target).count, 1,
                       "one row per (message, reactor) — replace, do not insert a second")
    }

    func testStaleAddDoesNotOverwrite() {
        apply(emoji: "❤️", action: 1, ts: t1)
        XCTAssertEqual(apply(emoji: "😂", action: 1, ts: t0), .keepExisting)
        XCTAssertEqual(stored()?.emoji, "❤️")
    }

    func testRemoveDeletesRow() {
        apply(emoji: "❤️", action: 1, ts: t0)
        XCTAssertEqual(apply(emoji: "", action: 2, ts: t1), .clear)
        XCTAssertNil(stored())
    }

    func testInvalidDoesNotInsert() {
        XCTAssertEqual(apply(emoji: "❤️", action: 1, ts: t0, target: ""), .dropInvalid)
        XCTAssertTrue(try store.reactions(on: target).isEmpty)
    }

    func testOrphanIsStoredWhenTargetMissing() {
        apply(emoji: "😮", action: 1, ts: t0)
        XCTAssertNotNil(stored(), "a reaction that beat its message must still land")
        XCTAssertEqual(try messageCount(), 0)
    }

    /// Mutation: `>=` for `<=` on `receivedAt` in `expireOrphans` — the six-day orphan goes and
    /// the seven-day one stays.
    func testOrphanEvictedAfterSevenDaysIfTargetNeverArrives() {
        apply(emoji: "😢", action: 1, ts: t0, now: t0)
        Reactions.sweepOrphans(nowMs: t0 + 6 * day, store: store)
        XCTAssertNotNil(stored(), "six days is not yet the TTL")
        Reactions.sweepOrphans(nowMs: t0 + 7 * day, store: store)
        XCTAssertNil(stored(), "an orphan whose target never arrived must not grow forever")
    }

    /// Mutation: drop the message check in `expireOrphans` — every old reaction goes, the bug
    /// construct-core 0.37.0 shipped.
    func testReactionOnExistingMessageSurvivesSevenDays() {
        insertTargetMessage()
        apply(emoji: "😠", action: 1, ts: t0, now: t0)
        Reactions.sweepOrphans(nowMs: t0 + 7 * day, store: store)
        XCTAssertEqual(stored()?.emoji, "😠",
                       "TTL is for missing targets, not for old reactions on live messages")
    }

    /// A message stored under an upper-case id still holds its reactions. Mutation: compare ids
    /// exactly in `messageExists` — the reaction is swept as an orphan.
    func testAMessageWithAnUpperCaseIdIsHeld() {
        insertTargetMessage(id: target.uppercased())
        apply(emoji: "👍", action: 1, ts: t0, now: t0)
        Reactions.sweepOrphans(nowMs: t0 + 7 * day, store: store)
        XCTAssertEqual(stored()?.emoji, "👍")
    }

    /// Ids are stored lowercased, as the crate stores them, and read without case. Mutation: drop
    /// `lowercased()` in `upsert` — the stored target keeps its case.
    func testIdsAreLowercasedAtTheSeam() throws {
        try store.upsert(ReactionRecord(
            targetMessageId: target.uppercased(), reactorUserId: reactor.uppercased(),
            emoji: "🔥", timestampMs: t0, receivedAt: nil
        ))
        let row = try XCTUnwrap(store.reaction(on: target, by: reactor))
        XCTAssertEqual(row.targetMessageId, target)
        XCTAssertEqual(row.reactorUserId, reactor)
    }

    /// A message's reactions come oldest first. Mutation: sort descending.
    func testAMessagesReactionsComeOldestFirst() throws {
        apply(emoji: "🔥", action: 1, ts: t1, reactor: "22222222-2222-4333-8444-555555555555")
        apply(emoji: "❤️", action: 1, ts: t0)
        XCTAssertEqual(try store.reactions(on: target).map(\.emoji), ["❤️", "🔥"])
    }

    func testEnvelopeSecondsAreConvertedToMilliseconds() {
        XCTAssertEqual(Reactions.envelopeTimestampMs(1_700_000_000), 1_700_000_000_000)
        XCTAssertEqual(Reactions.envelopeTimestampMs(1_700_000_000_000), 1_700_000_000_000)
        XCTAssertEqual(Reactions.envelopeTimestampMs(0), 0)
    }

    /// Our tap: on, then the same emoji off, on a row id as a caller may hand it — upper-case (iOS
    /// ids are upper-case UUIDs) and padded; the rule's are trimmed and lower-case. Mutations: look
    /// up our current emoji under the id as given, or plan without it — the second tap adds again;
    /// return no `previous` — this reddens.
    func testATapPutsItOnAndTheSameTapTakesItOff() throws {
        let row = " \(target.uppercased()) "
        let on = try XCTUnwrap(Reactions.tap(targetMessageId: row, reactorUserId: reactor, emoji: "🔥", nowMs: t0, store: store))
        XCTAssertEqual(on.plan.incoming, .add(emoji: "🔥"))
        XCTAssertEqual(on.plan.targetMessageId, target)
        XCTAssertNil(on.previous)
        XCTAssertEqual(stored()?.emoji, "🔥")

        let off = try XCTUnwrap(Reactions.tap(targetMessageId: row, reactorUserId: reactor, emoji: "🔥", nowMs: t1, store: store))
        XCTAssertEqual(off.plan.incoming, .remove)
        XCTAssertEqual(off.previous, ReactionRow(emoji: "🔥", timestampMs: t0))
        XCTAssertNil(stored())
    }

    /// A received reaction is kept under the rule's form of its target — trimmed, lower-case — so
    /// it is found by the message it is on. Mutation: key it by the id as received — reddens.
    func testAReceivedReactionIsKeptUnderTheRulesFormOfItsTarget() {
        apply(emoji: "🔥", action: 1, ts: t0, target: " \(target.uppercased()) ")
        XCTAssertEqual(stored()?.emoji, "🔥")
    }

    /// A letter is not a reaction: nothing shown, nothing to send. Mutation: plan any tap — reddens.
    func testALetterIsNeitherShownNorSent() {
        XCTAssertNil(Reactions.tap(targetMessageId: target, reactorUserId: reactor, emoji: "H", nowMs: t0, store: store))
        XCTAssertNil(stored())
    }

    /// A send no recipient device took — every device refused, or the send threw — puts the badge
    /// back to what it was; one device taking it keeps the tap. Android's rule. Mutations: keep on
    /// an empty list; keep on a throw (nil); undo when a device took it — each reddens.
    func testASendNoDeviceTookPutsThePreviousReactionBack() throws {
        _ = try XCTUnwrap(Reactions.tap(targetMessageId: target, reactorUserId: reactor, emoji: "❤️", nowMs: t0, store: store))

        for nobody in [[String](), nil] {
            let replaced = try XCTUnwrap(Reactions.tap(targetMessageId: target, reactorUserId: reactor, emoji: "😂", nowMs: t1, store: store))
            XCTAssertEqual(stored()?.emoji, "😂")
            XCTAssertFalse(Reactions.settle(replaced.plan, previous: replaced.previous, reactorUserId: reactor, acceptedBy: nobody, store: store))
            XCTAssertEqual(stored()?.emoji, "❤️", "a reaction nobody received is not shown as sent")
            XCTAssertEqual(stored()?.timestampMs, t0)
        }

        let taken = try XCTUnwrap(Reactions.tap(targetMessageId: target, reactorUserId: reactor, emoji: "🔥", nowMs: t1 + 1, store: store))
        XCTAssertTrue(Reactions.settle(taken.plan, previous: taken.previous, reactorUserId: reactor, acceptedBy: ["device-1"], store: store))
        XCTAssertEqual(stored()?.emoji, "🔥")
    }

    func testRestoreLocal_IgnoresLWWAndPutsThePreviousRowBack() {
        apply(emoji: "😂", action: 1, ts: t0)
        apply(emoji: "❤️", action: 1, ts: t1)
        XCTAssertEqual(stored()?.emoji, "❤️")
        Reactions.restoreLocal(
            targetMessageId: target,
            reactorUserId: reactor,
            previous: ReactionRow(emoji: "😂", timestampMs: t0),
            nowMs: t1,
            store: store
        )
        XCTAssertEqual(stored()?.emoji, "😂")
        XCTAssertEqual(stored()?.timestampMs, t0, "rollback is not LWW — the wire refused the tap")
    }

    func testRestoreLocal_NilPreviousDeletesTheOptimisticRow() {
        apply(emoji: "❤️", action: 1, ts: t1)
        Reactions.restoreLocal(
            targetMessageId: target,
            reactorUserId: reactor,
            previous: nil,
            nowMs: t1,
            store: store
        )
        XCTAssertNil(stored())
    }
}

/// The same cases on the crate. A target is held through the repositories the app will use, which
/// lowercase a message id on the way in.
@MainActor
final class LocalStoreReactionStoreTests: ReactionStoreTests {
    override func makeStore() -> (
        reactions: any ReactionStore, holdMessage: (String) throws -> Void, messageCount: () throws -> Int
    ) {
        let session = LocalStoreSession.inMemoryForTesting()
        let peer = "11111111-2222-4333-8444-555555555555"
        return (
            LocalStoreReactionStore(session: session),
            { id in
                try LocalStoreContactStore(session: session).insert(.new(id: peer, isContact: true, addedAt: nil))
                let chat = try LocalStoreChatStore(session: session).openChat(withPeer: peer).chat
                try LocalStoreMessageStore(session: session).insert(MessageRecord(
                    id: id, chatId: chat.id, fromUserId: peer, toUserId: "me", isSentByMe: false,
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000), orderKey: "k-\(id)", body: Data(),
                    contentType: .regular, deliveryStatus: .delivered, retryCount: 0, suiteId: 4,
                    isEdited: false, editedAt: nil, replyToMessageId: nil, replyQuote: nil,
                    transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
                ), searchText: nil)
            },
            { Int(try session.store.messageCount()) }
        )
    }
}
