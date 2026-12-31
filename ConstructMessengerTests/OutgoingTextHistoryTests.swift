import CoreData
import CryptoKit
import SwiftProtobuf
import XCTest
@testable import Construct_Messenger

@MainActor
final class OutgoingTextHistoryTests: XCTestCase {
    private let me = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    private let peer = "11111111-2222-4333-8444-555555555555"
    private var folder: URL!
    private var key: SymmetricKey!
    private var session: LocalStoreSession!
    private var container: NSPersistentContainer!
    private var chatId = ""

    private var context: NSManagedObjectContext { container.viewContext }
    private var messages: LocalStoreMessageStore { LocalStoreMessageStore(session: session) }
    private var database: URL { folder.appendingPathComponent("construct.db") }

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        key = SymmetricKey(size: .bits256)
        session = try LocalStoreSession.open(at: database, key: key).get()
        LocalRepositories.useLocalStoreForTesting(session)
        container = PersistenceController(inMemory: true).container
        let contacts = LocalStoreContactStore(session: session)
        XCTAssertTrue(try contacts.insert(.new(id: peer, isContact: true, addedAt: nil)))
        chatId = try LocalStoreChatStore(session: session).openChat(withPeer: peer).chat.id
    }

    override func tearDown() async throws {
        LocalRepositories.useLocalStoreForTesting(nil)
        session = nil
        container = nil
        MessageDisplayCache.shared.evictAll()
        if let folder { try FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    private func coordinator() -> ChatSendCoordinator {
        ChatSendCoordinator(conversation: Conversation(chatId: chatId, peerId: peer),
                            viewContext: context, sessionManager: ChatSessionManager(peerId: peer))
    }

    private func save(_ text: String, sentByMe: Bool) throws -> MessageRecord {
        let message = ChatMessage(id: UUID().uuidString.lowercased(), from: sentByMe ? me : peer,
                                  to: sentByMe ? peer : me, timestamp: 1_700_000_000)
        XCTAssertTrue(try MessagePersistenceService().saveMessage(
            message, decryptedContent: text, isSentByMe: sentByMe, status: .sent, chatId: chatId,
            suiteId: 4, storagePayload: LocalMessagePayload.encodeText(text), in: context
        ))
        return try XCTUnwrap(messages.message(message.id))
    }

    private func exported(_ row: MessageRecord) throws -> Construct_Client_History_V1_HistoryMessage {
        guard case .record(let proto, _) = historyExportMessage(message: row.local, ownAccountId: me, chatPeerId: peer) else {
            XCTFail("Rust history projection skipped the stored text")
            throw CocoaError(.coderInvalidValue)
        }
        return try Construct_Client_History_V1_HistoryMessage(serializedBytes: proto)
    }

    /// 314: the coordinator saved our reply as legacy UTF-8 and Rust skipped it.
    func testASavedOutgoingReplyReachesHistoryWithItsQuote() async throws {
        let original = try save("the original", sentByMe: false)
        let sender = coordinator()
        let task = try XCTUnwrap(sender.sendTextWithExistingSession(
            text: "ответ", replyTo: TranscriptRow(original, revision: 0),
            replyToContentOverride: "the quoted text", senderId: me, preflight: { _ in false }
        ))
        let before = try XCTUnwrap(messages.messages(inChat: chatId, before: nil, limit: 10).first { $0.isSentByMe })
        XCTAssertEqual(before.deliveryStatus, .sending)
        await task.value
        let pending = try messages.pendingSends(inChat: chatId, retryCeiling: 1, limit: 10)
        XCTAssertEqual(pending.map(\.id), [before.id])

        XCTAssertTrue(try messages.setDeliveryStatus(before.id, .sent))
        let sent = try XCTUnwrap(messages.message(before.id))
        let record = try exported(sent)
        guard case .messageContent(let content)? = record.body, case .text(let text)? = content.content else {
            return XCTFail("The exported record lost its text")
        }
        XCTAssertEqual(text.text, "ответ")
        XCTAssertEqual(record.id, before.id)
        XCTAssertEqual(record.timestampUnixMs, before.timestamp.unixMs)
        XCTAssertEqual(record.replyToMessageID, original.id)
        XCTAssertTrue(record.replyToContent.contains("the quoted text"))
    }

    func testTextWaitingForTheFirstSessionKeepsItsIDAndPlaintextAcrossStoreReopen() throws {
        coordinator().enqueueUntilSessionExistsForTesting(text: "still waiting", recipientId: peer, currentUserId: me)
        let queued = try XCTUnwrap(messages.pendingSends(inChat: chatId, retryCeiling: 1, limit: 10).first)

        LocalRepositories.useLocalStoreForTesting(nil)
        session = nil
        session = try LocalStoreSession.open(at: database, key: key).get()
        let pending = try messages.pendingSends(inChat: chatId, retryCeiling: 1, limit: 10)
        XCTAssertEqual(pending.map(\.id), [queued.id])
        let reopened = try XCTUnwrap(pending.first)
        XCTAssertEqual(reopened.payload, .text("still waiting"))
        let bytes = try XCTUnwrap(MessageRetryManager.recoverWirePlaintext(for: reopened))
        let content = try Shared_Proto_Messaging_V1_MessageContent(serializedBytes: bytes)
        XCTAssertEqual(content.text.text, "still waiting")
    }

    func testALocalTextEditStaysExportableAndUpdatesSearch() throws {
        let original = try save("original", sentByMe: true)
        let editedAt = original.timestamp.addingTimeInterval(60)
        MessagePersistenceService().updateMessageContent(
            messageId: original.id, newContent: "corrected", isEdited: true, editedAt: editedAt, in: context
        )
        let row = try XCTUnwrap(messages.message(original.id))
        let record = try exported(row)
        guard case .messageContent(let content)? = record.body, case .text(let text)? = content.content else {
            return XCTFail("The exported edit lost its text")
        }
        XCTAssertEqual(text.text, "corrected")
        XCTAssertEqual(record.id, original.id)
        XCTAssertEqual(record.timestampUnixMs, original.timestamp.unixMs)
        XCTAssertEqual(record.editedAtUnixMs, editedAt.unixMs)
        XCTAssertTrue(record.isEdited)
        XCTAssertEqual(row.deliveryStatus, original.deliveryStatus)
        XCTAssertEqual(try messages.search("corrected", limit: 10).map(\.messageId), [original.id])
        XCTAssertTrue(try messages.search("original", limit: 10).isEmpty)
    }
}
