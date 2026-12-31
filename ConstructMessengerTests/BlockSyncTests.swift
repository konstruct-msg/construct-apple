//
//  BlockSyncTests.swift
//  ConstructMessengerTests
//
//  TODO 378/B4: the rule is tested in construct-rules. These drive Swift's persistence and
//  network wiring through real BlockWishes, including the lost unblock of TODO 170.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

final class BlockSyncTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var storage: any KeyValueStore = LocalStoreKeyValueStore(session: .inMemoryForTesting())

    override func setUpWithError() throws {
        suite = "BlockSyncTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        storage = LocalStoreKeyValueStore(session: .inMemoryForTesting())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    @MainActor private func queue() -> BlockSync {
        BlockSync(store: { self.storage }, defaults: defaults)
    }

    /// Exactly the JSON earlier builds wrote, including the nullable reason.
    @discardableResult private func seedEarlier() -> Data {
        let earlier = Data(#"{"u1":{"blocked":false},"u2":{"blocked":true,"reason":"spam"}}"#.utf8)
        defaults.set(earlier, forKey: BlockSync.earlierKey)
        return earlier
    }

    @MainActor
    func testEarlierWishesMoveWholeIntoCfeAndLeaveDefaults() throws {
        seedEarlier()
        let wishes = try queue().pending()
        XCTAssertEqual(Set(wishes), [
            BlockWish(accountId: "u1", blocked: false, reason: nil),
            BlockWish(accountId: "u2", blocked: true, reason: "spam"),
        ])
        XCTAssertNil(defaults.object(forKey: BlockSync.earlierKey))
        let kept = try XCTUnwrap(storage.get(BlockSync.storageKey))
        XCTAssertEqual(Set(BlockWishes.fromBytes(kept: kept).pending()), Set(wishes))
        XCTAssertEqual(Set(try queue().pending()), Set(wishes), "a new queue reads CFE")
        XCTAssertNil(defaults.object(forKey: BlockSync.storageKey), "contact ids stay out of defaults")
    }

    @MainActor
    func testCfeWinsOverJsonLeftByAnInterruptedMoveEvenAfterSettlement() throws {
        let queue = queue()
        try queue.record("u1", blocked: true, reason: "new reason")
        seedEarlier()
        let sent = try XCTUnwrap(queue.pending().first)
        XCTAssertEqual(sent, BlockWish(accountId: "u1", blocked: true, reason: "new reason"))
        XCTAssertNil(defaults.object(forKey: BlockSync.earlierKey))
        try queue.settled(sent)
        seedEarlier()
        XCTAssertEqual(try self.queue().pending(), [], "old JSON cannot resurrect a settled wish")
        XCTAssertNil(defaults.object(forKey: BlockSync.earlierKey))
    }

    @MainActor
    func testARefusedMigrationKeepsTheOnlyCopyAndSendsNothing() async throws {
        let earlier = seedEarlier()
        let refusing = BlockSyncRefusingStore(inner: storage)
        storage = refusing
        let queue = queue()
        var sent: [BlockWish] = []
        let service = BlockSyncService(queue: queue, send: { sent.append($0) })
        do {
            _ = try await service.flush()
            XCTFail("a refused CFE write must be reported")
        } catch {}
        XCTAssertEqual(sent, [])
        XCTAssertEqual(defaults.data(forKey: BlockSync.earlierKey), earlier)
        XCTAssertNil(try storage.get(BlockSync.storageKey))
        refusing.refusesPut = false
        XCTAssertEqual(try queue.pending().count, 2, "the next attempt recovers both wishes")
        XCTAssertNil(defaults.object(forKey: BlockSync.earlierKey))
    }

    @MainActor
    func testAClosedStoreDoesNotConsumeEarlierWishes() throws {
        let earlier = seedEarlier()
        storage = LocalStoreKeyValueStore(session: .closed())
        XCTAssertThrowsError(try queue().pending())
        XCTAssertEqual(defaults.data(forKey: BlockSync.earlierKey), earlier)
    }

    @MainActor
    func testAnInstallWithoutEncryptedStorageDoesNotWriteBackToDefaults() throws {
        let earlier = seedEarlier()
        storage = DefaultsKeyValueStore(defaults: defaults)
        XCTAssertThrowsError(try queue().record("u3", blocked: true))
        XCTAssertEqual(defaults.data(forKey: BlockSync.earlierKey), earlier)
        XCTAssertNil(defaults.object(forKey: BlockSync.storageKey))
    }

    @MainActor
    func testUnreadableEarlierWishesAreReportedAndKept() throws {
        let unreadable = Data("not json".utf8)
        defaults.set(unreadable, forKey: BlockSync.earlierKey)
        XCTAssertThrowsError(try queue().pending())
        XCTAssertEqual(defaults.data(forKey: BlockSync.earlierKey), unreadable)
        XCTAssertNil(try storage.get(BlockSync.storageKey))
    }

    func testTheEarlierReadHasAnEndDate() {
        XCTAssertEqual(BlockSync.earlierReadUntil.timeIntervalSince1970, 1_803_859_200)
        XCTAssertLessThan(Date(), BlockSync.earlierReadUntil, "2027-03-01: remove the earlier block-wishes JSON reader")
    }

    /// This test was red on the earlier Swift rule (four assertions): it dropped the unblock
    /// for each of these errors, leaving the server's block in place (TODO 170).
    func testTransientGrpcAndUnrecognisedFailuresKeepTheUnblock() {
        for code: RPCError.Code in [.unknown, .aborted, .resourceExhausted] {
            XCTAssertEqual(BlockSync.disposition(after: RPCError(code: code, message: "")), .retry)
        }
        struct Interrupted: Error {}
        XCTAssertEqual(BlockSync.disposition(after: Interrupted()), .retry)
    }

    /// Statuses retain their exact number; an unfamiliar platform error is not invented UNKNOWN.
    func testOnlyGrpcAnswersCarryAStatusToTheCore() {
        for code: RPCError.Code in [.cancelled, .unknown, .permissionDenied, .unauthenticated, .resourceExhausted] {
            XCTAssertEqual(BlockSync.failureKind(RPCError(code: code, message: "")), .status(code: UInt32(code.rawValue)))
        }
        struct Interrupted: Error {}
        for error: Error in [Interrupted(), VeilTunnelNotUp(), GRPCClientError.clientSideTimeout] {
            XCTAssertEqual(BlockSync.failureKind(error), .noAnswer)
        }
    }

    @MainActor
    func testTheServiceKeepsAnUnansweredWishAndSettlesAServerRefusal() async throws {
        let queue = queue()
        try queue.record("u1", blocked: false)
        let sent = BlockWish(accountId: "u1", blocked: false, reason: nil)
        var attempts: [BlockWish] = []
        var code: RPCError.Code = .resourceExhausted
        let service = BlockSyncService(queue: queue, send: { wish in
            attempts.append(wish)
            throw RPCError(code: code, message: "")
        })
        let interrupted = try await service.flush()
        XCTAssertNotNil(interrupted)
        XCTAssertEqual(try self.queue().pending(), [sent], "retry survives a new queue")
        code = .permissionDenied
        let refused = try await service.flush()
        XCTAssertNil(refused)
        XCTAssertEqual(attempts, [sent, sent])
        XCTAssertEqual(try self.queue().pending(), [])
    }

    @MainActor
    func testANewerWishRecordedInFlightSurvivesTheOldAnswer() async throws {
        let queue = queue()
        try queue.record("u1", blocked: true, reason: "spam")
        var sent: [BlockWish] = []
        let service = BlockSyncService(queue: queue, send: { wish in
            sent.append(wish)
            try queue.record("u1", blocked: false)
        })
        _ = try await service.flush()
        XCTAssertEqual(sent, [.init(accountId: "u1", blocked: true, reason: "spam")])
        XCTAssertEqual(try self.queue().pending(), [.init(accountId: "u1", blocked: false, reason: nil)])
        let next = BlockSyncService(queue: queue, send: { sent.append($0) })
        _ = try await next.flush()
        XCTAssertEqual(sent.last, .init(accountId: "u1", blocked: false, reason: nil))
        XCTAssertEqual(try self.queue().pending(), [])
    }

    @MainActor
    func testAQueueReadsTheInstalledStoreAgainAfterAccountReplacement() throws {
        LocalRepositories.useKeyValueForTesting(storage)
        defer { LocalRepositories.useKeyValueForTesting(nil) }
        let queue = BlockSync(defaults: defaults)
        try queue.record("u1", blocked: true)
        XCTAssertNotNil(try storage.get(BlockSync.storageKey), "the default queue writes the app's encrypted store")
        XCTAssertEqual(try queue.pending().count, 1)
        LocalRepositories.useKeyValueForTesting(LocalStoreKeyValueStore(session: .inMemoryForTesting()))
        XCTAssertEqual(try queue.pending(), [], "the next account inherits no wishes")
    }

    @MainActor
    func testServerReconciliationUsesTheCoreWithPendingWishesAndLocalBlocks() throws {
        let queue = queue()
        try queue.record("queued", blocked: false)
        let adopted = try queue.toAdopt(
            serverBlocked: ["stale", "queued", "known", "", "stale"], blockedHere: ["known"]
        )
        XCTAssertEqual(adopted, ["stale"])
    }
}

private final class BlockSyncRefusingStore: KeyValueStore, @unchecked Sendable {
    private struct Refused: Error {}
    let inner: any KeyValueStore
    var refusesPut = true
    init(inner: any KeyValueStore) { self.inner = inner }
    func put(_ key: String, _ value: Data) throws {
        if refusesPut { throw Refused() }
        try inner.put(key, value)
    }
    func get(_ key: String) throws -> Data? { try inner.get(key) }
    func remove(_ key: String) throws { try inner.remove(key) }
    func entries(withPrefix prefix: String) throws -> [(key: String, value: Data)] {
        try inner.entries(withPrefix: prefix)
    }
}
