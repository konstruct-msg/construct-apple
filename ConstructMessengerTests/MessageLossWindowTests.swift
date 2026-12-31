//
//  MessageLossWindowTests.swift
//  ConstructMessengerTests
//
//  Between the spent key and the row nothing is lost (todo 428,
//  `decisions/opened-message-is-stored-before-its-key-is-spent.md`). Real router, real cores, the
//  real store. Until core 0.108 a message whose row was refused was gone: its key was spent, and
//  the server's next copy read as a duplicate.
//

import XCTest
import SwiftProtobuf
@testable import Construct_Messenger

@MainActor
final class MessageLossWindowTests: XCTestCase {
    private let me = "d0d3d4a1-0000-4000-8000-0000000000aa"
    private let contactAccount = "d0d3d4a1-0000-4000-8000-0000000000bb"

    private var mine: OrchestratorCore!
    private var mineId = ""
    private var coreBefore: OrchestratorCore?
    private var savedUserId: String?
    private var savedKey: Data?
    private var savedCursor: String?
    private var session: LocalStoreSession!
    private var router: MessageRouter!

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId(me)
        session = .inMemoryForTesting()
        LocalRepositories.useLocalStoreForTesting(session)
        (mine, mineId) = try makeTestDevice()
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = mine
        // The router hands the core the server keys from here before each event.
        savedKey = UserDefaults.standard.data(forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        UserDefaults.standard.set(TestCertificateServer.shared.verifyingKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        savedCursor = StreamCursorStore.load()
        StreamCursorTracker.shared.reset()
        router = MessageRouter()
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        LocalRepositories.useLocalStoreForTesting(nil)
        UserDefaults.standard.set(savedKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        StreamCursorTracker.shared.reset()
        if let savedCursor { StreamCursorStore.save(savedCursor) } else { StreamCursorStore.clear() }
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        try await super.tearDown()
    }

    /// The store refuses the row once and the message comes again: it is in the transcript, counted
    /// as nothing lost, and the sender is not told "delivered" before it is there.
    ///
    /// Mutation: call `openedHandled` when the write failed — no row.
    func testAMessageWhoseRowWasRefusedIsSavedWhenItComesAgain() throws {
        let (message, rowId) = try incomingMessage()
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        refusingRows { route(message) }
        XCTAssertNil(try LocalRepositories.messages.message(rowId), "the fixture")
        route(message)

        XCTAssertEqual(try text(of: rowId), "hi")
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before)
    }

    /// The server need not send it again: the next launch brings it, with the account, the time and
    /// the place its envelope gave it.
    ///
    /// Mutations: drop the answer to `AppLaunched`; leave the order key out of the facts.
    func testAMessageWhoseRowWasRefusedIsSavedOnTheNextLaunch() throws {
        let (message, rowId) = try incomingMessage(orderKey: "0001765990000000-0001")
        refusingRows { route(message) }
        // As after a restart: another core on the same store, with the sessions saved so far.
        let restarted = try createOrchestratorCoreFromKeys(keysData: try mine.exportPrivateKeys(), myUserId: mineId)
        CryptoManager.shared.orchestratorCore = restarted

        SessionActionExecutor.shared.execute(try CryptoManager.shared.handleOrchestratorEvent(.appLaunched))

        let row = try XCTUnwrap(try LocalRepositories.messages.message(rowId))
        XCTAssertEqual(LocalMessagePayload.decode(row.body).plainText, "hi")
        XCTAssertEqual(row.fromUserId, contactAccount)
        XCTAssertEqual(row.orderKey, "0001765990000000-0001")
        XCTAssertEqual(row.timestamp, Date(timeIntervalSince1970: TimeInterval(message.timestamp)))
        // Handled now: it does not come a third time.
        let again = try CryptoManager.shared.handleOrchestratorEvent(.appLaunched)
        XCTAssertFalse(again.contains { if case .messageDecrypted = $0 { return true }; return false })
    }

    /// The store takes nothing at all: the key is not spent, the cursor is held, and the server's
    /// next copy is read.
    ///
    /// Mutation: treat `StoreUnavailable` as any other refusal of the event — the message is marked
    /// and dropped.
    func testAMessageTheStoreCouldNotTakeIsLeftToItsRedelivery() throws {
        let (message, rowId) = try incomingMessage()
        StreamCursorTracker.shared.track(messageId: message.id, cursor: "1-0")
        mine.keepOpenedIn(store: LocalStoreSession.closed().store)

        route(message)
        XCTAssertEqual(StreamCursorTracker.shared.headBlocker()?.state, "deferred")
        XCTAssertFalse(PersistentACKStore.shared.isProcessed(message.id))

        mine.keepOpenedIn(store: session.store)
        route(message)
        XCTAssertEqual(try text(of: rowId), "hi")
        XCTAssertNil(StreamCursorTracker.shared.headBlocker(), "and the stream goes on past it")
    }

    /// A message we did handle is left before its seal is opened, and is not counted as a loss.
    ///
    /// Mutation: open it all the same.
    func testARedeliveryOfASavedMessageIsLeftUnopenedAndNotCounted() throws {
        let (message, rowId) = try incomingMessage()
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        route(message)
        XCTAssertNotNil(try LocalRepositories.messages.message(rowId), "the fixture")
        let skipped = PerformanceMetrics.shared.count(event: .redeliverySkippedBeforeUnseal)
        route(message)

        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before)
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .redeliverySkippedBeforeUnseal), skipped + 1)
    }

    /// A key spent with nothing saying what for is counted.
    ///
    /// Mutation: do not count.
    func testAKeySpentWithNoRecordIsCounted() throws {
        let (message, _) = try incomingMessage()
        _ = try mine.decryptWirePayload(contactId: message.senderDeviceId, wirePayload: message.rawPayload)
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        route(message)

        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before + 1)
    }

    /// A duplicate the app did not know (its record could not be read) and the core did: nothing is lost.
    ///
    /// Mutation: count every duplicate.
    func testADuplicateTheCoreHasARecordOfIsNotCounted() {
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        SessionActionExecutor.shared.execute([.duplicateDropped(messageId: "known", recorded: true)])
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before)
        SessionActionExecutor.shared.execute([.duplicateDropped(messageId: "unknown", recorded: false)])
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before + 1)
    }

    // MARK: - Helpers

    private func route(_ message: ChatMessage) {
        router.routeIncomingMessage(message)
    }

    /// `body` with a store that takes no row, the rest of it working.
    private func refusingRows(_ body: () -> Void) {
        LocalRepositories.useMessagesForTesting(RefusingMessageStore())
        body()
        LocalRepositories.useMessagesForTesting(LocalStoreMessageStore(session: session))
    }

    private func text(of rowId: String) throws -> String? {
        try LocalRepositories.messages.message(rowId).flatMap { LocalMessagePayload.decode($0.body).plainText }
    }

    /// A contact's text on a session both sides have spoken on. The envelope id is not the row's:
    /// the server assigns its own.
    private func incomingMessage(orderKey: String? = nil) throws -> (message: ChatMessage, rowId: String) {
        let (peer, peerId) = try makeTestDevice()
        _ = try peer.reopenSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        let first = try peer.encryptToWire(contactId: mineId, plaintext: Data("first".utf8))
        _ = try mine.pqxdhTestReceive(from: peer, first: first)
        let reply = try mine.encryptToWire(contactId: peerId, plaintext: Data("reply".utf8))
        _ = try peer.decryptWirePayload(contactId: mineId, wirePayload: reply)

        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.text = .with { $0.text = "hi" }
        let id = UUID()
        let plan = ChunkedMessageSender.shared.buildPlan(plaintext: try content.serializedData(), messageId: id)
        let wire = try peer.encryptToWire(contactId: mineId, plaintext: try XCTUnwrap(plan.payloads.first))
        var message = ChatMessage(
            id: UUID().uuidString, from: contactAccount, to: me, timestamp: UInt64(Date().timeIntervalSince1970),
            senderDeviceId: peerId,
            senderCertificate: try TestCertificateServer.shared.certificate(for: peer, account: contactAccount),
            rawPayload: wire
        )
        message.serverOrderKey = orderKey
        return (message, id.uuidString.lowercased())
    }
}
