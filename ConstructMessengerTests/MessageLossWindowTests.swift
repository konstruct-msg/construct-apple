//
//  MessageLossWindowTests.swift
//  ConstructMessengerTests
//
//  A message whose row was never written after the core had spent its key (todo 428,
//  `decisions/opened-message-is-stored-before-its-key-is-spent.md`). Real router, real cores.
//

import XCTest
import CoreData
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
    private var container: NSPersistentContainer!
    private var router: MessageRouter!

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId(me)
        (mine, mineId) = try makeTestDevice()
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = mine
        // The router hands the core the server keys from here before each event.
        savedKey = UserDefaults.standard.data(forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        UserDefaults.standard.set(TestCertificateServer.shared.verifyingKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)

        container = PersistenceController(inMemory: true).container
        LocalRepositories.useProcessedMessagesForTesting(CoreDataProcessedMessageStore(container: container))
        LocalRepositories.usePeerDevicesForTesting(CoreDataPeerDeviceStore(container: container))
        LocalRepositories.useContactsForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        LocalRepositories.useMessagesForTesting(container)
        router = MessageRouter()
        router.setContext(container.viewContext)
        ReceiptResendThrottle.shared.resetForTesting()
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        UserDefaults.standard.set(savedKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        LocalRepositories.useProcessedMessagesForTesting(nil)
        LocalRepositories.usePeerDevicesForTesting(nil)
        LocalRepositories.useContactsForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        LocalRepositories.useMessagesForTesting(nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        ReceiptResendThrottle.shared.resetForTesting()
        try await super.tearDown()
    }

    /// The store refuses the row once and the message comes again. It must be in the transcript.
    ///
    /// KNOWN LOSS, todo 428: the first pass spent the key, so the second is a duplicate. When the
    /// core keeps the message until its row is written the row appears and this reddens ("expected
    /// failure but none recorded") — take the wrapper off then.
    ///
    /// Until then the loss is counted and the sender is not told "delivered".
    /// Mutations: mark before asking in `settleDuplicate` — no count; send the receipt either way.
    func testAMessageWhoseRowWasRefusedIsSavedWhenItComesAgain() throws {
        let (message, rowId) = try incomingMessage()
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        LocalRepositories.useMessagesForTesting(RefusingMessageStore())
        route(message)
        LocalRepositories.useMessagesForTesting(container)
        XCTAssertFalse(PersistentACKStore.shared.isProcessedDurably(message.id), "the fixture: no row, no mark")
        route(message)

        let row = try LocalRepositories.messages.message(rowId)
        XCTExpectFailure("todo 428: lost between the spent key and the row") {
            XCTAssertNotNil(row)
        }
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before + 1)
        XCTAssertFalse(ReceiptResendThrottle.shared.isThrottled(messageId: message.id), "no receipt for a message we lost")
    }

    /// A message we did handle is answered as before, and not counted.
    ///
    /// Mutation: count, or hold the receipt, whatever the mark says.
    func testARedeliveryOfASavedMessageIsAnsweredAndNotCounted() throws {
        let (message, rowId) = try incomingMessage()
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        route(message)
        XCTAssertNotNil(try LocalRepositories.messages.message(rowId), "the fixture")
        route(message)

        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before)
        XCTAssertTrue(ReceiptResendThrottle.shared.isThrottled(messageId: message.id), "the receipt went again")
    }

    /// The same verdict for a message that waited in the core's queue, where the drain settles it.
    ///
    /// Mutation: answer it with the receipt alone in `resolveCoreDrain`, as until todo 428.
    func testADrainedDuplicateWithNoMarkIsCountedAndNotAnswered() throws {
        let (writer, writerId) = try makeTestDevice()
        _ = try writer.initSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        let message = ChatMessage(
            id: UUID().uuidString, from: contactAccount, to: me, timestamp: UInt64(Date().timeIntervalSince1970),
            senderDeviceId: writerId,
            senderCertificate: try TestCertificateServer.shared.certificate(for: writer, account: contactAccount),
            rawPayload: try writer.encryptToWire(contactId: mineId, plaintext: Data("first".utf8))
        )
        route(message)
        XCTAssertEqual(CryptoManager.shared.pendingMessageCount(forDevice: writerId), 1, "the fixture: it waits")
        let before = PerformanceMetrics.shared.count(event: .duplicateWithoutMark)

        router.resolveCoreDrain([.duplicateDropped(messageId: message.id)], site: "test")

        XCTAssertEqual(PerformanceMetrics.shared.count(event: .duplicateWithoutMark), before + 1)
        XCTAssertFalse(ReceiptResendThrottle.shared.isThrottled(messageId: message.id))
        XCTAssertTrue(PersistentACKStore.shared.isProcessedDurably(message.id), "the next copy stops at our own check")
    }

    // MARK: - Helpers

    private func route(_ message: ChatMessage) {
        router.routeIncomingMessage(message, in: container.viewContext)
    }

    /// A contact's text on a session both sides have spoken on. The envelope id is not the row's:
    /// the server assigns its own.
    private func incomingMessage() throws -> (message: ChatMessage, rowId: String) {
        let (peer, peerId) = try makeTestDevice()
        _ = try peer.initSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        let first = try peer.encryptToWire(contactId: mineId, plaintext: Data("first".utf8))
        _ = try mine.pqxdhTestReceive(from: peer, first: first)
        let reply = try mine.encryptToWire(contactId: peerId, plaintext: Data("reply".utf8))
        _ = try peer.decryptWirePayload(contactId: mineId, wirePayload: reply)

        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.text = .with { $0.text = "hi" }
        let id = UUID()
        let plan = ChunkedMessageSender.shared.buildPlan(plaintext: try content.serializedData(), messageId: id)
        let wire = try peer.encryptToWire(contactId: mineId, plaintext: try XCTUnwrap(plan.payloads.first))
        let message = ChatMessage(
            id: UUID().uuidString, from: contactAccount, to: me, timestamp: UInt64(Date().timeIntervalSince1970),
            senderDeviceId: peerId,
            senderCertificate: try TestCertificateServer.shared.certificate(for: peer, account: contactAccount),
            rawPayload: wire
        )
        return (message, id.uuidString.lowercased())
    }
}
