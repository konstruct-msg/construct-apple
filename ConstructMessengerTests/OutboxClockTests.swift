//
//  OutboxClockTests.swift
//  ConstructMessengerTests
//
//  A queued message is tried again by itself, and a server that is down is not hammered
//  (vault todo 401).
//

import CoreData
import XCTest
@testable import Construct_Messenger

final class OutboxClockTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func clock() -> OutboxClock {
        var clock = OutboxClock()
        clock.jitter = { 1 }
        return clock
    }

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// The gap this closes: Redis restarts under a live connection, the send comes back queued,
    /// and no network change, reconnect or tap follows.
    func testAQueuedSendGetsAPassOfItsOwn() {
        var c = clock()
        XCTAssertFalse(c.passIsDue(now: at(0)))
        c.ended("m", .queued, now: at(0))
        XCTAssertFalse(c.passIsDue(now: at(4)))
        XCTAssertTrue(c.passIsDue(now: at(5)))
    }

    func testTheWaitDoublesUpToAQuarterOfAnHour() {
        var c = clock()
        c.ended("m", .queued, now: at(0))
        var waits: [TimeInterval] = []
        for _ in 0..<10 {
            c.passRan(stillWaiting: ["m"], now: at(0))
            waits.append(c.nextPass!.timeIntervalSince(start))
        }
        XCTAssertEqual(waits, [10, 20, 40, 80, 160, 320, 640, 900, 900, 900])
    }

    /// A message that fails again while the queue waits does not bring the next pass closer.
    func testAnotherFailureDoesNotShortenTheWait() {
        var c = clock()
        c.ended("m", .queued, now: at(0))
        c.passRan(stillWaiting: ["m"], now: at(0))
        c.ended("m", .queued, now: at(1))
        XCTAssertEqual(c.nextPass, at(10))
    }

    /// A send that went is the sign the path is back: the rest does not sit out a long wait.
    func testASendThatWentBringsTheRestForward() {
        var c = clock()
        c.ended("old", .queued, now: at(0))
        for _ in 0..<8 { c.passRan(stillWaiting: ["old"], now: at(0)) }
        XCTAssertFalse(c.passIsDue(now: at(60)))
        c.ended("new", .sent, now: at(60))
        XCTAssertTrue(c.passIsDue(now: at(60)))
        c.passRan(stillWaiting: ["old"], now: at(60))
        XCTAssertEqual(c.nextPass, at(70), "and the waits start over")
    }

    func testTheNetworkComingBackBringsThePassForward() {
        var c = clock()
        c.pathIsBack(now: at(0))
        XCTAssertNil(c.nextPass, "nothing waits")
        c.ended("m", .queued, now: at(0))
        for _ in 0..<8 { c.passRan(stillWaiting: ["m"], now: at(0)) }
        c.pathIsBack(now: at(60))
        XCTAssertTrue(c.passIsDue(now: at(60)))
    }

    /// Nothing waits, nothing runs.
    func testAQueueThatEmptiedRests() {
        for end in [DeliveryStatus.sent, .delivered, .failed] {
            var c = clock()
            c.ended("m", .queued, now: at(0))
            c.ended("m", end, now: at(1))
            XCTAssertNil(c.nextPass, "\(end)")
            XCTAssertFalse(c.passIsDue(now: at(10_000)), "\(end)")
        }
        var c = clock()
        c.ended("m", .queued, now: at(0))
        c.passRan(stillWaiting: [], now: at(5))
        XCTAssertFalse(c.passIsDue(now: at(10_000)))
    }

    /// The loop this stops: a send that ended stayed "in flight", and from twenty seconds on
    /// every five-second tick ran the queue for it until the app was closed.
    func testASendThatEndedIsNeverReportedLate() {
        for end in [DeliveryStatus.sent, .delivered, .failed, .queued] {
            var c = clock()
            c.began("m", now: at(0))
            c.ended("m", end, now: at(1))
            XCTAssertEqual(c.takeTimedOut(after: 20, now: at(100)), [], "\(end)")
        }
    }

    func testASendInFlightTooLongIsReportedOnce() {
        var c = clock()
        c.began("m", now: at(0))
        XCTAssertEqual(c.takeTimedOut(after: 20, now: at(19)), [])
        XCTAssertEqual(c.takeTimedOut(after: 20, now: at(21)), ["m"])
        XCTAssertEqual(c.takeTimedOut(after: 20, now: at(26)), [])
    }

    /// Phones a restart cut off together do not come back together.
    func testTheWaitIsSpread() {
        let waits = Set((0..<20).map { _ -> Date? in
            var c = OutboxClock()
            c.ended("m", .queued, now: start)
            return c.nextPass
        })
        XCTAssertGreaterThan(waits.count, 10)
        for wait in waits {
            XCTAssertTrue((3.75..<6.25).contains(wait!.timeIntervalSince(start)))
        }
    }
}

/// Where the sends meet the clock.
@MainActor
final class OutboxClockWiringTests: XCTestCase {
    private var context: NSManagedObjectContext!
    private var chat: Chat!
    private var savedUserId: String?

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId("me")
        let container = PersistenceController(inMemory: true).container
        context = container.viewContext
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        let peer = User(context: context)
        peer.id = "peer"
        peer.username = ""
        peer.displayName = ""
        chat = Chat(context: context)
        chat.id = UUID().uuidString
        chat.otherUser = peer
        MessageQueueManager.shared.clockForTesting = OutboxClock()
        MessageRetryManager.shared.useRouteForTesting(isRouted: { false }, waitForRoute: { false })
    }

    override func tearDown() async throws {
        await Task.yield()
        MessageRetryManager.shared.useRouteForTesting(isRouted: nil, waitForRoute: nil)
        MessageQueueManager.shared.clockForTesting = OutboxClock()
        MessageQueueManager.shared.useCanSendForTesting(nil)
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        chat = nil
        context = nil
        try await super.tearDown()
    }

    private func message(_ status: DeliveryStatus) throws -> String {
        let id = "clock-\(UUID().uuidString.lowercased())"
        let message = Message(context: context)
        message.id = id
        message.fromUserId = "me"
        message.toUserId = "peer"
        message.timestamp = Date()
        message.deliveryStatus = status
        message.retryCount = 1
        message.isSentByMe = true
        message.contentType = .regular
        message.encryptedContent = Data()
        message.decryptedContent = "hello"
        message.serverOrderKey = ServerMessageOrder.pending(localMessageId: id, composedAt: Date(timeIntervalSince1970: 0))
        message.chat = chat
        try context.save()
        return id
    }

    /// A first send's outcome.
    func testAFirstSendThatIsQueuedWaitsForAPass() throws {
        let id = try message(.sending)
        MessageQueueManager.shared.markMessageAsSending(id)
        MessagePersistenceService().updateMessageStatus(messageId: id, status: .queued, in: context)
        XCTAssertEqual(MessageQueueManager.shared.clockForTesting.waiting, [id])
        XCTAssertTrue(MessageQueueManager.shared.clockForTesting.sending.isEmpty)
    }

    /// A retry's outcome: the one that never told the clock.
    func testARetryThatIsQueuedWaitsForAPassAndIsNoLongerInFlight() throws {
        let id = try message(.failed)
        MessageQueueManager.shared.markMessageAsSending(id)
        let stored = try XCTUnwrap(try LocalRepositories.messages.message(id))
        MessageRetryManager.shared.retryMessage(TranscriptRow(stored, revision: 0), recipientId: "peer") { _ in }
        XCTAssertEqual(MessageQueueManager.shared.clockForTesting.waiting, [id])
        XCTAssertTrue(MessageQueueManager.shared.clockForTesting.sending.isEmpty)
    }

    /// A clock whose pass is due for `ids`.
    private func due(_ ids: String...) -> OutboxClock {
        var clock = OutboxClock()
        for id in ids { clock.ended(id, .queued) }
        clock.pathIsBack()
        return clock
    }

    /// The tick runs a due pass, and what the pass found gone is not waited for.
    func testTheTickRunsADuePass() {
        MessageQueueManager.shared.useCanSendForTesting { true }
        MessageQueueManager.shared.clockForTesting = due("deleted")
        MessageQueueManager.shared.checkForStuckMessages()
        XCTAssertTrue(MessageQueueManager.shared.clockForTesting.waiting.isEmpty)
        XCTAssertNil(MessageQueueManager.shared.clockForTesting.nextPass)
    }

    /// Offline, or before the core is up, the pass stays due and no wait grows.
    func testAPassThatCannotSendStaysDue() {
        MessageQueueManager.shared.useCanSendForTesting { false }
        MessageQueueManager.shared.clockForTesting = due("m")
        MessageQueueManager.shared.checkForStuckMessages()
        XCTAssertEqual(MessageQueueManager.shared.clockForTesting.waiting, ["m"])
        XCTAssertTrue(MessageQueueManager.shared.clockForTesting.passIsDue())
    }

    /// The stream opening is the path coming back.
    func testTheStreamOpeningMakesThePassDue() {
        MessageQueueManager.shared.useCanSendForTesting { false }
        MessageQueueManager.shared.sendEnded("m", .queued)
        XCTAssertFalse(MessageQueueManager.shared.clockForTesting.passIsDue())
        MessageQueueManager.shared.pathIsBack()
        XCTAssertTrue(MessageQueueManager.shared.clockForTesting.passIsDue())
    }

    private func payload(for id: String) {
        OutgoingWirePayloadStore.shared.saveChunk(
            baseMessageId: id, chunkMessageId: id, wirePayload: Data([0x01]), recipientDeviceId: nil
        )
        addTeardownBlock { OutgoingWirePayloadStore.shared.remove(baseMessageId: id) }
    }

    /// With no route a queued message stays for the next pass; what left, failed or is gone does
    /// not bring one.
    func testAPassKeepsWhatIsStillQueuedAndForgetsTheRest() throws {
        let queued = try message(.queued)
        payload(for: queued)
        let sent = try message(.sent)
        let failed = try message(.failed)
        let still = MessageRetryManager.shared.processQueued(
            [queued, sent, failed, "deleted"], currentUserId: "me"
        )
        XCTAssertEqual(still, [queued])
    }

    /// No session with the peer: opening one drains the queue, a pass each few seconds would
    /// only fetch its bundles again.
    func testAChatWithoutASessionIsLeftToTheSessionsOwnTrigger() throws {
        MessageRetryManager.shared.useRouteForTesting(isRouted: { true }, waitForRoute: { true })
        let queued = try message(.queued)
        payload(for: queued)
        XCTAssertEqual(MessageRetryManager.shared.processQueued([queued], currentUserId: "me"), [])
    }
}
