//
//  LocalStoreSwitchTests.swift
//  ConstructMessengerTests
//
//  What macOS runs on since TODO 137 step 4: every repository on one `LocalStore`. The contract
//  tests check each repository alone; these drive a path across them, and the store a failed open
//  leaves the repositories on.
//

import CoreData
import XCTest
@testable import Construct_Messenger

@MainActor
final class LocalStoreSwitchTests: XCTestCase {

    @MainActor
    override func setUp() async throws {
        try CryptoCoreTestBootstrap.ensureCore(localUserId: "1a2b3c4d-0000-4000-8000-000000000001")
    }

    override func tearDown() async throws {
        LocalRepositories.useLocalStoreForTesting(nil)
        try await super.tearDown()
    }

    /// A received message lands whole on the crate: the sender becomes a row, their chat is opened
    /// and moved, and the message is stored.
    @MainActor
    func testAReceivedMessageLandsWholeOnTheCrate() throws {
        let session = LocalStoreSession.inMemoryForTesting()
        LocalRepositories.useLocalStoreForTesting(session)
        let sender = "14f28d31-aaaa-4bbb-8ccc-000000000001"
        let messageId = "8B403CE9-0000-4000-8000-\(String(UUID().uuidString.suffix(12)))"

        try receive("hello on the crate", id: messageId, from: sender)

        XCTAssertNotNil(try session.store.contact(id: sender), "the sender is a row")
        let chat = try XCTUnwrap(session.store.chatForPeer(peerId: sender), "the sender's chat")
        XCTAssertEqual(chat.unreadCount, 1)
        XCTAssertEqual(chat.lastMessageText, "hello on the crate")
        let stored = try XCTUnwrap(session.store.message(id: messageId.lowercased()))
        XCTAssertEqual(stored.chatId, chat.id)
        XCTAssertEqual(LocalMessagePayload.decode(stored.body).plainText, "hello on the crate")
    }

    /// The store a failed open leaves behind takes nothing: the write throws where it is made, and
    /// the core, which keeps what it opens in the same store, takes no message at all, so the server
    /// delivers it again once the store opens.
    ///
    /// Mutation: open an in-memory store and leave it open in `closed()` — the receive succeeds into
    /// memory, and the message is gone at the next launch.
    @MainActor
    func testAClosedStoreTakesNoReceive() throws {
        LocalRepositories.useLocalStoreForTesting(.closed())
        XCTAssertThrowsError(try receive("nowhere to go", id: "closed-\(UUID().uuidString)", from: "14f28d31-aaaa-4bbb-8ccc-000000000002"))

        let (core, _) = try makeTestDevice()
        core.keepOpenedIn(store: LocalRepositories.coreStore)
        XCTAssertThrowsError(try core.handleEvent(event: .messageReceived(
            messageId: UUID().uuidString, from: "0123456789abcdef0123456789abcdef", data: handBuiltWirePayload(messageNumber: 5, suiteId: 4),
            senderCertificate: nil, envelopeSession: nil, envelope: facts()
        ))) { error in
            guard case CryptoError.StoreUnavailable = error else { return XCTFail("\(error)") }
        }
    }

    @MainActor
    private func receive(_ text: String, id: String, from sender: String) throws {
        let savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId("me")
        defer { AuthSessionManager.shared.restoreUserIdForTesting(savedUserId) }
        try MessageRouter().receiveMessage(
            quotedMessage: nil, mediaAlbum: nil, storagePayload: LocalMessagePayload.encodeText(text),
            e2eMessageId: nil, in: openedEnvelope(id, facts(from: sender, sentAt: Int64(Date().timeIntervalSince1970)))
        )
    }

    /// The service tables are on the crate too: the fan-out retry queue's kv entry, an issued
    /// invite and a waiting part land in the one store, not in `UserDefaults` or in memory.
    ///
    /// Mutation: leave any of the three on its iOS store in `Backing.localStore` — its assertion
    /// reddens.
    @MainActor
    func testTheServiceTablesLandOnTheCrate() throws {
        let session = LocalStoreSession.inMemoryForTesting()
        LocalRepositories.useLocalStoreForTesting(session)

        FanoutRetryQueue().enqueue(baseMessageId: "m-1", recipientUserId: "account-1", senderUserId: "me", owed: ["device-1"])
        XCTAssertNotNil(try session.store.get(key: FanoutRetryQueue.storageKey), "the fan-out queue is in the store's kv")

        InviteJournal().recordCopiedLink(jti: "jti-\(UUID().uuidString.lowercased())", at: Date(), ttl: 600)
        XCTAssertEqual(try session.store.issuedInvites().count, 1, "the invite is a row of the store")

        let messageId = UUID().uuidString.lowercased()
        let part = messageParts(Data(repeating: 1, count: 8), size: 4, id: messageId)[0]
        XCTAssertEqual(try LocalRepositories.messageParts.accept(senderId: "alice", part: part, receivedAt: Date()), .waiting)
        XCTAssertEqual(
            try session.store.giveUpMessageParts(now: Date.distantFuture.unixMs),
            [LocalLostMessage(senderId: "alice", messageId: messageId, held: 1, total: 2)], "the part is in the store"
        )
    }

    /// A store that would not open takes no service write either: it throws, rather than the
    /// write going to `UserDefaults` or a file while the screen says the store is unreadable.
    ///
    /// Mutation: build the three from their iOS stores in `Backing.localStore` — the writes succeed
    /// and this reddens.
    func testAClosedStoreTakesNoServiceWrite() {
        LocalRepositories.useLocalStoreForTesting(.closed())
        let key = "closed-store-probe-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        XCTAssertThrowsError(try LocalRepositories.keyValue.put(key, Data([1])))
        XCTAssertThrowsError(try LocalRepositories.issuedInvites.record(IssuedInviteRecord(
            jti: key, kind: IssuedInviteRecord.link, issuedAt: Date(), ttlSeconds: 600, sitting: nil
        )))
        XCTAssertThrowsError(try LocalRepositories.messageParts.accept(
            senderId: "alice", part: messageParts(Data([1, 2]), size: 1)[0], receivedAt: Date()
        ))
    }

    /// A journal that outlives its store (`InviteJournal.shared`) forgets the last account's codes
    /// when the store is replaced, rather than showing them to the next one until a restart.
    ///
    /// Mutation: drop the journal's `.localStoreReplaced` observer — the old code stays listed and
    /// this reddens.
    @MainActor
    func testAReplacedStoreLeavesTheJournalWithNothingOfTheLastAccount() {
        LocalRepositories.useLocalStoreForTesting(.inMemoryForTesting())
        let journal = InviteJournal()
        journal.recordCopiedLink(jti: UUID().uuidString.lowercased(), at: Date(), ttl: 600)
        XCTAssertEqual(journal.live().count, 1, "fixture: one act held")

        LocalRepositories.useLocalStoreForTesting(.inMemoryForTesting())
        NotificationCenter.default.post(name: .localStoreReplaced, object: nil)

        XCTAssertEqual(journal.live().count, 0, "the new store holds no code, and neither does the journal")
    }

    /// A wiped store ends the streams the screens read: a list waiting on the old store's changes
    /// is not left waiting forever after the store under it was replaced.
    ///
    /// Mutation: drop `feed.finishAll()` from `wipe()` — the loop never ends and this times out.
    func testAWipeEndsEveryChangeStream() async throws {
        let session = LocalStoreSession.inMemoryForTesting()
        let changes = session.changes(of: .chats)
        let ended = Task { for await _ in changes {}; return true }
        try session.wipe()
        let didEnd = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await ended.value }
            group.addTask { try? await Task.sleep(nanoseconds: 2_000_000_000); return false }
            let first = await group.next() ?? false
            // A stream that did not end is ended here, or the group waits on it.
            ended.cancel()
            group.cancelAll()
            return first
        }
        XCTAssertTrue(didEnd)
    }
}

/// The files Core Data builds left go; the store that replaced them and anything else stay.
@MainActor
final class LegacyStoreRemovalTests: XCTestCase {

    /// Mutation: drop the `-wal` name — the transcript's latest writes stay on disk and this
    /// reddens.
    func testTheOldStoreAndItsKeysGoAndNothingElse() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir.appendingPathComponent("ct_secure"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent(".ConstructMessenger_SUPPORT/_EXTERNAL_DATA"),
                               withIntermediateDirectories: true)
        for name in ["ConstructMessenger.sqlite", "ConstructMessenger.sqlite-wal", "ConstructMessenger.sqlite-shm",
                     "ct_secure/message_keys.sqlite", "construct.db", "whisper-models"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }

        XCTAssertEqual(PersistenceController.removeLegacyStore(in: dir), 5)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), ["construct.db", "ct_secure", "whisper-models"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("ct_secure").path), [])
        XCTAssertEqual(PersistenceController.removeLegacyStore(in: dir), 0, "nothing left to remove")
    }
}
