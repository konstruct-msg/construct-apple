//
//  SendsLeaveInOrderTests.swift
//  ConstructMessengerTests
//
//  Sends to one person leave one at a time, in the order they were written (todo 423, vault
//  `decisions/sends-to-one-person-leave-in-order.md`). The server orders a chat by arrival, and each
//  send used to run on its own: on the stand of 2026-12-17 a long paste sent as three messages stood
//  3-2-1 for the peer and 2-1-3 for the person who sent it.
//

import CoreData
import XCTest
@testable import Construct_Messenger

@MainActor
final class SendsLeaveInOrderTests: XCTestCase {
    private var container: NSPersistentContainer!
    private var context: NSManagedObjectContext { container.viewContext }
    private let me = UUID().uuidString

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useChatsForTesting(container)
    }

    override func tearDown() async throws {
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        container = nil
        try await super.tearDown()
    }

    private func coordinator() -> (ChatSendCoordinator, chatId: String) {
        let other = User(context: context)
        other.id = UUID().uuidString
        other.username = ""
        other.displayName = "annie"
        let chat = Chat(context: context)
        chat.id = UUID().uuidString
        chat.otherUser = other
        try! context.save()
        return (ChatSendCoordinator(
            conversation: Conversation(chatId: chat.id, peerId: other.id),
            viewContext: context,
            sessionManager: ChatSessionManager(peerId: other.id)
        ), chat.id)
    }

    /// The row of the second is there at once; its send starts when the first has ended.
    /// Mutation: start the send outside the lane.
    func testTheSecondSendWaitsForTheFirst() async throws {
        let (chat, chatId) = coordinator()
        let gate = Gate()
        var events: [String] = []
        let first = try XCTUnwrap(chat.sendTextWithExistingSession(text: "one", senderId: me) { _ in
            events.append("first starts")
            await gate.wait()
            events.append("first ends")
            return false
        })
        let second = try XCTUnwrap(chat.sendTextWithExistingSession(text: "two", senderId: me) { _ in
            events.append("second starts")
            return false
        })
        XCTAssertEqual(try LocalRepositories.messages.messages(inChat: chatId, before: nil, limit: 10).count, 2)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(events, ["first starts"])

        gate.open()
        await first.value
        await second.value
        XCTAssertEqual(events, ["first starts", "first ends", "second starts"])
    }

    /// One person's slow send holds nobody else's, nor the copies to our own devices, and a lane
    /// that is done leaves nothing behind.
    /// Mutations: key the lanes by kind alone, or by person alone; keep the tail.
    func testALaneHoldsOnlyItsOwnKindToItsOwnPerson() async {
        let lanes = SendLanes()
        let gate = Gate()
        var events: [String] = []
        // Not awaited before the gate opens: in one lane with Bob they would hang, not fail.
        let held = lanes.run(.message, to: "Bob") { await gate.wait(); events.append("bob") }
        lanes.run(.message, to: "eve") { events.append("eve") }
        lanes.run(.ownCopy, to: "bob") { events.append("copy") }
        let nextGate = Gate()
        let next = lanes.run(.message, to: "bob") {
            events.append("bob again starts")
            await nextGate.wait()
            events.append("bob again")
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(events, ["eve", "copy"])

        gate.open()
        await held.value
        for _ in 0..<50 { await Task.yield() }
        let last = lanes.run(.message, to: "bob") { events.append("bob last") }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(events, ["eve", "copy", "bob", "bob again starts"], "the one behind a finished send still holds the lane")

        nextGate.open()
        await next.value
        await last.value
        XCTAssertEqual(events, ["eve", "copy", "bob", "bob again starts", "bob again", "bob last"])
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(lanes.isEmpty)
    }

    /// Sends not yet placed by the server stand, and go out again, in the order they were written.
    /// The time a message carries is in whole seconds, so a tie used to be broken by a random id.
    /// Mutations: key the pending row by the message's own time; by the clock alone.
    func testMessagesOfOneSecondKeepTheirOrderWhileTheyWait() async throws {
        let (chat, chatId) = coordinator()
        let texts = (0..<12).map { "part \($0)" }
        for text in texts {
            await chat.sendTextWithExistingSession(text: text, senderId: me) { _ in false }?.value
        }
        let queued = try LocalRepositories.messages.pendingSends(inChat: chatId, retryCeiling: 1, limit: 100)
        XCTAssertEqual(queued.map { String(decoding: $0.body, as: UTF8.self) }, texts)

        let keys = (0..<1_000).map { _ in ServerMessageOrder.composing(localMessageId: UUID().uuidString) }
        XCTAssertEqual(keys, keys.sorted())
    }
}

/// Holds whoever waits until it is opened.
@MainActor
private final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
