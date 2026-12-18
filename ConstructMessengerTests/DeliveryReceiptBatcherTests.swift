//
//  DeliveryReceiptBatcherTests.swift
//  ConstructMessengerTests
//
//  The clock, the store and the sending around the core's `OwedReceiptsState` (todo 426). What
//  one receipt names and when it leaves is the core's and tested there; here, that this client
//  keeps what it owes, sends it, and answers the core with the devices that missed it.
//
//  Acceptance is mutation-based; each test names the mutation that must redden it.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class DeliveryReceiptBatcherTests: XCTestCase {

    private let alice = "7574fdec-2c1a-4a0f-9d3e-1b0b6f2c9a41"
    private let bob = "0c3d9a52-77e1-4b8e-9f20-5a6b1c2d3e4f"
    private let t0: Int64 = 1_800_000_000_000

    private var suite: String!
    private var store: DefaultsKeyValueStore!
    private var clock: Int64 = 0
    private var sent: [OwedReceipt] = []
    /// What the next sends answer with, in order; then nobody misses it.
    private var missedAnswers: [[String]] = []
    private var enabled = true
    private var blockedPeers: Set<String> = []
    private var online = true

    override func setUp() async throws {
        try await super.setUp()
        suite = "DeliveryReceiptBatcherTests.\(UUID().uuidString)"
        store = DefaultsKeyValueStore(defaults: UserDefaults(suiteName: suite)!)
        clock = t0
        sent = []
        missedAnswers = []
        enabled = true
        blockedPeers = []
        online = true
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeBatcher() -> DeliveryReceiptBatcher {
        let store = self.store!
        return DeliveryReceiptBatcher(
            store: { store },
            send: { [unowned self] receipt in
                sent.append(receipt)
                return missedAnswers.isEmpty ? [] : missedAnswers.removeFirst()
            },
            enabled: { [unowned self] in enabled },
            blocked: { [unowned self] in blockedPeers.contains($0) },
            canSend: { [unowned self] in online },
            watchedPath: { false },
            now: { [unowned self] in clock },
            wakes: false
        )
    }

    private func isKept() throws -> Bool {
        try store.get(DeliveryReceiptBatcher.storageKey) != nil
    }

    /// Sends spawned by `flushPiggyback`/`flushNow` run in a task; yield until they land.
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<50 {
            if done() { return }
            await Task.yield()
        }
    }

    // MARK: - Together

    /// Mutation: in `pass`, send each id on its own, or skip `takeDue` — this reddens.
    func testWhatOnePersonIsOwedLeavesAsOneReceipt() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        batcher.owe(messageId: "m2", to: alice)
        batcher.owe(messageId: "m3", to: alice)

        clock = t0 + 600
        await batcher.pass()

        XCTAssertEqual(sent.map(\.messageIds), [["m1", "m2", "m3"]])
        XCTAssertEqual(sent.map(\.peerId), [alice])
        XCTAssertFalse(try isKept(), "nobody missed it: nothing is kept")
    }

    /// Mutation: drop the `save` in `changing` (state only in memory) — this reddens: a new
    /// process must still owe what the old one did.
    func testWhatIsOwedOutlivesTheProcess() async throws {
        makeBatcher().owe(messageId: "m1", to: alice)
        XCTAssertTrue(try isKept())

        clock = t0 + 600
        await makeBatcher().pass()

        XCTAssertEqual(sent.map(\.messageIds), [["m1"]])
    }

    // MARK: - Again

    /// Mutation: settle with `[]` instead of what `send` answered — this reddens.
    func testARefusedReceiptGoesAgainOnlyToTheDevicesThatMissedIt() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        missedAnswers = [["alice-phone"]]

        clock = t0 + 600
        await batcher.pass()
        XCTAssertEqual(sent.map(\.onlyDevices), [[]], "the first attempt is to every device")
        XCTAssertTrue(try isKept(), "a device missed it: it is kept")

        clock = t0 + 600 + 30_000
        await batcher.pass()
        XCTAssertEqual(sent.count, 1, "the server's limit is a minute: not again at once")

        clock = t0 + 600 + 61_000
        await batcher.pass()
        XCTAssertEqual(sent.map(\.messageIds), [["m1"], ["m1"]], "it goes again")
        XCTAssertEqual(sent.map(\.onlyDevices), [[], ["alice-phone"]], "to the device that missed it")
        XCTAssertFalse(try isKept(), "taken the second time: gone")
    }

    /// Mutation: drop the `canSend` guard in `pass` — this reddens: without a path an attempt
    /// would be spent on a receipt that cannot leave, and it would wait a minute after the path
    /// came back.
    func testWithoutAPathNothingIsSpent() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        online = false

        clock = t0 + 600
        await batcher.pass()
        XCTAssertEqual(sent.count, 0)

        online = true
        clock = t0 + 1_000
        await batcher.pass()
        XCTAssertEqual(sent.map(\.messageIds), [["m1"]], "goes as soon as there is a path")
    }

    // MARK: - Not at all

    /// Mutation: drop `enabled()` or `blocked(...)` from `sendAll` — this reddens: switched off or
    /// blocked after the message came, the receipt must not go, and must not be kept either.
    func testSwitchedOffOrBlockedSinceItCameItIsNeitherSentNorKept() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        batcher.owe(messageId: "m2", to: bob)
        blockedPeers = [bob]

        clock = t0 + 600
        await batcher.pass()
        XCTAssertEqual(sent.map(\.peerId), [alice], "blocked since: not to bob")
        XCTAssertFalse(try isKept())

        batcher.owe(messageId: "m3", to: alice)
        enabled = false
        clock = t0 + 1_300
        await batcher.pass()
        XCTAssertEqual(sent.count, 1, "switched off since: not sent")
        XCTAssertFalse(try isKept(), "and not kept to go later")
    }

    // MARK: - Beside our own

    /// Mutation: in `flushPiggyback`, `takeDue` instead of `takeFor`, or drop the call — this
    /// reddens: beside a message to alice only alice's receipt goes, at once.
    func testBesideAMessageOfOursOnlyThatPersonsReceiptGoesAtOnce() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        batcher.owe(messageId: "m2", to: bob)

        batcher.flushPiggyback(to: alice)
        await settle { !sent.isEmpty }

        XCTAssertEqual(sent.map(\.peerId), [alice])
        XCTAssertEqual(batcher.owedIdsForTesting(to: bob), ["m2"], "bob's waits for its time")
    }

    /// Mutation: drop the body of `flushNow`, or clear `owedPeers` before reading it — this
    /// reddens: leaving the app sends what waits, for everyone heard from.
    func testLeavingTheAppSendsWhatWaits() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        batcher.owe(messageId: "m2", to: bob)

        batcher.flushNow()
        await settle { sent.count == 2 }

        XCTAssertEqual(Set(sent.map(\.peerId)), [alice, bob])
        XCTAssertFalse(try isKept())
    }

    /// Mutation: drop the `remove` in `removeAll` — this reddens: what the last account owed must
    /// not go as whoever signs in next.
    func testTheLastAccountsReceiptsAreForgotten() async throws {
        let batcher = makeBatcher()
        batcher.owe(messageId: "m1", to: alice)
        batcher.removeAll()

        clock = t0 + 600
        await batcher.pass()
        XCTAssertEqual(sent.count, 0)
        XCTAssertFalse(try isKept())
    }
}
