//
//  ProcessedMessageStoreTests.swift
//  ConstructMessengerTests
//
//  What any `ProcessedMessageStore` must do, and that `PersistentACKStore` answers from it across a
//  restart. Core Data here; the `LocalStore` implementation runs the same tests by overriding
//  `makeStore()`. The crate states the same rules in `construct-core/store/tests/store_test.rs`
//  (`processed_messages`).
//

import XCTest
@testable import Construct_Messenger

class ProcessedMessageStoreTests: XCTestCase {

    func makeStore() -> any ProcessedMessageStore {
        CoreDataProcessedMessageStore(container: PersistenceController(inMemory: true).container)
    }

    override func tearDown() {
        LocalRepositories.useProcessedMessagesForTesting(nil)
        super.tearDown()
    }

    /// A second mark is not a second row and says it was not new.
    func testAMarkIsHeldOnceAndSaysWhetherItWasNew() throws {
        let store = makeStore()
        XCTAssertFalse(try store.isProcessed("envelope-1"))
        XCTAssertTrue(try store.markProcessed("envelope-1", senderId: "sender", at: Date()))
        XCTAssertFalse(try store.markProcessed("envelope-1", senderId: "sender", at: Date()))
        XCTAssertTrue(try store.isProcessed("envelope-1"))
    }

    /// Envelope ids are compared exactly, as received.
    func testIdsAreExact() throws {
        let store = makeStore()
        try store.markProcessed("Envelope-A", senderId: "sender", at: Date())
        XCTAssertTrue(try store.isProcessed("Envelope-A"))
        XCTAssertFalse(try store.isProcessed("envelope-a"))
    }

    /// A mark `PersistentACKStore` makes is in the store, and one the store holds — the core's, or an
    /// earlier launch's — is a duplicate. A store that does not answer says nothing was processed:
    /// the core catches a duplicate, and nothing would bring back a live message dropped here.
    ///
    /// Mutation: answer `true` when the store throws — the last assertion reddens.
    func testTheAckStoreIsTheStoresAnswer() throws {
        let store = makeStore()
        LocalRepositories.useProcessedMessagesForTesting(store)
        let mine = "ack-\(UUID().uuidString)"
        let earlier = "ack-\(UUID().uuidString)"

        PersistentACKStore.shared.markProcessed(mine, senderId: "sender")
        XCTAssertTrue(try store.isProcessed(mine))

        try store.markProcessed(earlier, senderId: "sender", at: Date())
        XCTAssertTrue(PersistentACKStore.shared.isProcessed(earlier))
        XCTAssertFalse(PersistentACKStore.shared.isProcessed("ack-never-seen"))

        LocalRepositories.useProcessedMessagesForTesting(SilentProcessedMessageStore())
        XCTAssertFalse(PersistentACKStore.shared.isProcessed(earlier))
    }
}

/// A store that does not answer.
private struct SilentProcessedMessageStore: ProcessedMessageStore {
    struct Closed: Error {}
    func markProcessed(_ messageId: String, senderId: String, at date: Date) throws -> Bool { throw Closed() }
    func isProcessed(_ messageId: String) throws -> Bool { throw Closed() }
}

/// The same cases on the crate.
final class LocalStoreProcessedMessageStoreTests: ProcessedMessageStoreTests {
    override func makeStore() -> any ProcessedMessageStore {
        LocalStoreProcessedMessageStore(session: .inMemoryForTesting())
    }
}
