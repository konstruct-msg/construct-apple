import CoreData
import XCTest
@testable import Construct_Messenger

/// A message of a type this version does not know stands in its conversation as a row that says so
/// (`UnsupportedMessageRow`, todo 427): theirs, empty, listed, one per message, and the chat list
/// reads its words — never its bytes.
final class UnsupportedMessageRowTests: XCTestCase {

    private var container: NSPersistentContainer!
    private var messages: CoreDataMessageStore!
    private var chats: CoreDataChatStore!
    private let me = "00000000-0000-0000-0000-00000000000a"
    private let peer = "00000000-0000-0000-0000-00000000000b"
    private let id = "11111111-1111-4111-8111-111111111111"
    private let at = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        container = PersistenceController(inMemory: true).container
        messages = CoreDataMessageStore(container: container)
        chats = CoreDataChatStore(container: container)
        try! CoreDataContactStore(container: container).insert(.new(id: peer, isContact: true, addedAt: nil))
    }

    override func tearDown() {
        messages = nil
        chats = nil
        container = nil
        super.tearDown()
    }

    private func chatId() throws -> String { try chats.openChat(withPeer: peer, now: nil).chat.id }

    private func row(orderKey: String? = nil) throws -> MessageRecord {
        UnsupportedMessageRow.row(id: id, chatId: try chatId(), peerId: peer, ownUserId: me, timestamp: at, orderKey: orderKey)
    }

    /// Mutation: mark it ours, give it a body, or another type — this reddens.
    func testTheRowIsTheirsEmptyAndOfItsOwnType() throws {
        let row = try row()
        XCTAssertFalse(row.isSentByMe)
        XCTAssertEqual(row.fromUserId, peer)
        XCTAssertEqual(row.toUserId, me)
        XCTAssertEqual(row.contentType, .unsupported)
        XCTAssertEqual(MessageContentType.unsupported.rawValue, 4, "the same number on Android")
        XCTAssertTrue(row.body.isEmpty, "nothing of the message is kept: the core hands none over")
    }

    /// The server's order when the envelope has one, else the message's own time.
    func testTheRowStandsInTheServerOrderElseAtItsTime() throws {
        XCTAssertEqual(try row(orderKey: "srv-key").orderKey, "srv-key")
        XCTAssertEqual(try row().orderKey, ServerMessageOrder.local(timestamp: at, messageId: id))
    }

    /// Every part of a split message repeats its id: one row. Mutation: write per part — this reddens.
    func testASecondPartAddsNothing() throws {
        XCTAssertTrue(try UnsupportedMessageRow.write(try row(), messages: messages))
        XCTAssertFalse(try UnsupportedMessageRow.write(try row(), messages: messages))
    }

    /// Listed, and the chat list says the words. Mutation: leave `.unsupported` out of `isListed`, or
    /// out of the preview — this reddens.
    @MainActor
    func testTheRowIsListedAndTheChatListSaysWhatItIs() throws {
        try UnsupportedMessageRow.write(try row(), messages: messages)
        let stored = try XCTUnwrap(messages.message(id))
        XCTAssertTrue(stored.isListed)
        XCTAssertEqual(TranscriptWindow.visible([stored]).map(\.id), [id])

        let chat = try XCTUnwrap(chats.chat(withPeer: peer))
        XCTAssertTrue(MessagePersistenceService.reconcilePreview(ofChat: chat, store: messages, chats: chats))
        XCTAssertEqual(try chats.chat(withPeer: peer)?.lastMessageText, Chat.formatPreviewText(UnsupportedMessageRow.label))
        XCTAssertNotEqual(UnsupportedMessageRow.label, UnsupportedMessageRow.labelKey, "the key has its words")
    }
}
