//
//  ChatContinuationTests.swift
//  ConstructMessengerTests
//
//  A chat goes on with a contact's new account and is taken apart again (todo 459), over
//  `construct.db`: what the contact's card offers, what becomes of the chat, and what the messages
//  of the past account still allow. The joining itself is the store's and is tested there.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class ChatContinuationTests: XCTestCase {

    private var session: LocalStoreSession!
    private var messages: LocalStoreMessageStore!
    private var chats: LocalStoreChatStore!
    private var contacts: LocalStoreContactStore!
    private var chatId = ""
    private let moved = Date(timeIntervalSince1970: 1_000)

    override func setUp() async throws {
        session = .inMemoryForTesting()
        LocalRepositories.useLocalStoreForTesting(session)
        messages = LocalStoreMessageStore(session: session)
        chats = LocalStoreChatStore(session: session)
        contacts = LocalStoreContactStore(session: session)
        for id in ["old", "new"] { _ = try contacts.insert(.new(id: id, isContact: true, addedAt: nil)) }
        chatId = try chats.openChat(withPeer: "old", now: nil).chat.id
    }

    override func tearDown() async throws {
        LocalRepositories.useLocalStoreForTesting(nil)
        MessageDisplayCache.shared.evictAll()
        session = nil
        messages = nil
        chats = nil
        contacts = nil
    }

    private func record(_ id: String, peer: String, at n: Int, mine: Bool, status: DeliveryStatus) -> MessageRecord {
        MessageRecord(
            id: id, chatId: chatId, fromUserId: mine ? "me" : peer, toUserId: mine ? peer : "me",
            isSentByMe: mine, timestamp: Date(timeIntervalSince1970: TimeInterval(n)),
            orderKey: ServerMessageOrder.key(serverTimestampMilliseconds: Int64(n) * 1000, sequence: UInt64(n)) ?? "",
            body: LocalMessagePayload.encodeText(id), contentType: .regular,
            deliveryStatus: status, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
            replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil,
            transcriptGeneratedAt: nil
        )
    }

    private func say(
        _ id: String, with peer: String, at n: Int, mine: Bool = false, status: DeliveryStatus = .delivered
    ) throws {
        XCTAssertTrue(try messages.insert(record(id, peer: peer, at: n, mine: mine, status: status), searchText: id))
    }

    private func moveOn() throws {
        XCTAssertTrue(try chats.continueChat(chatId, with: "new", at: moved))
    }

    // MARK: - What the card offers

    /// Mutations: say `canContinue` for any account; leave out `continuesWith`; drop the filter of
    /// `past`.
    func testTheCardOffersWhatItsAccountCanDo() throws {
        XCTAssertNil(try ChatContinuation.offer(for: "new", chats: chats), "no chat, nothing to go on with")
        XCTAssertEqual(
            try ChatContinuation.offer(for: "old", chats: chats),
            .init(chatId: chatId, canContinue: true, past: [], continuesWith: nil)
        )
        try moveOn()
        let past = ChatContinuation.Past(accountId: "old", until: moved)
        XCTAssertEqual(
            try ChatContinuation.offer(for: "new", chats: chats),
            .init(chatId: chatId, canContinue: true, past: [past], continuesWith: nil, canShare: true)
        )
        XCTAssertEqual(
            try ChatContinuation.offer(for: "old", chats: chats),
            .init(chatId: chatId, canContinue: false, past: [past], continuesWith: "new"),
            "the past account's card can only take itself out"
        )

        _ = try contacts.insert(.new(id: "third", isContact: true, addedAt: nil))
        XCTAssertTrue(try chats.continueChat(chatId, with: "third", at: moved.addingTimeInterval(1)))
        XCTAssertEqual(try ChatContinuation.offer(for: "third", chats: chats)?.past.map(\.accountId), ["old", "new"])
        XCTAssertEqual(try ChatContinuation.offer(for: "old", chats: chats)?.past.map(\.accountId), ["old"])
    }

    /// One person is shown once, and again once the old account has a chat of its own.
    /// Mutations: keep an account that has its own chat; hide a blocked one.
    func testAnOldAccountIsLeftUntilItHasAChatAgain() throws {
        XCTAssertEqual(try ChatContinuation.leftAccounts(chats: chats), [])
        try moveOn()
        XCTAssertEqual(try ChatContinuation.leftAccounts(chats: chats), ["old"])
        var people = try contacts.contacts()
        XCTAssertEqual(ChatContinuation.eachOnce(people, left: ["old"]).map(\.id), ["new"])
        for i in people.indices { people[i].isBlocked = true }
        XCTAssertEqual(Set(ChatContinuation.eachOnce(people, left: ["old"]).map(\.id)), ["new", "old"])
        XCTAssertTrue(try chats.insert(ChatRecord(id: "again", peerId: "old", lastMessageText: nil, lastMessageTime: nil, isPinned: false, unreadCount: 0)))
        XCTAssertEqual(try ChatContinuation.leftAccounts(chats: chats), [])
    }

    /// Mutation: leave either condition out.
    func testAChatGoesOnWithAnotherContactNotBlocked() {
        var blocked = ContactRecord.new(id: "blocked", isContact: true, addedAt: nil)
        blocked.isBlocked = true
        let all = [ContactRecord.new(id: "old", isContact: true, addedAt: nil), blocked,
                   .new(id: "new", isContact: true, addedAt: nil)]
        XCTAssertEqual(ChatContinuation.candidates(insteadOf: "old", among: all).map(\.id), ["new"])
    }

    // MARK: - The chat

    /// Mutations: look the chat up by its peer; refresh one preview of the two.
    func testTakenApartEachChatShowsItsOwnLastMessage() throws {
        try say("to the old one", with: "old", at: 10)
        try moveOn()
        try say("to the new one", with: "new", at: 20)
        XCTAssertEqual(try chats.chat(ofAccount: "old")?.id, chatId)
        XCTAssertNil(try chats.chat(withPeer: "old"))
        XCTAssertEqual(try chats.chat(chatId)?.peerId, "new")

        XCTAssertFalse(try ChatContinuation.separate("nobody", from: chatId, chats: chats, messages: messages))
        XCTAssertTrue(try ChatContinuation.separate("old", from: chatId, chats: chats, messages: messages))
        XCTAssertEqual(try chats.chat(withPeer: "old")?.lastMessageText, "to the old one")
        XCTAssertEqual(try chats.chat(withPeer: "new")?.lastMessageText, "to the new one")
        XCTAssertEqual(try chats.chat(withPeer: "old")?.lastMessageTime, Date(timeIntervalSince1970: 10))
    }

    /// The transcript says where the next account begins, also when its first message comes while
    /// the chat is open. Mutation: read the places only once.
    func testTheOpenChatKnowsWhereTheNextAccountBegins() async throws {
        try say("m1", with: "old", at: 10)
        try moveOn()
        let window = TranscriptWindow(chatId: chatId, store: messages, chats: chats, debounce: .zero)
        window.start(unreadFrom: nil, at: nil)
        XCTAssertEqual(window.continuations, [nil])

        try say("m2", with: "new", at: 20)
        for _ in 0..<200 where window.continuations == [nil] { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(window.continuations.map { $0?.messageId }, ["m2"])
    }

    // MARK: - The past account's messages

    /// A message the lost phone never got is not sent to the new account by itself or by a tap.
    /// Mutations: drop `pastAccount` from the record; let `canRetry` ignore it.
    func testAnUnsentMessageToThePastAccountIsNotRetried() throws {
        try say("unsent", with: "old", at: 10, mine: true, status: .failed)
        let before = try XCTUnwrap(messages.message("unsent"))
        XCTAssertNil(before.pastAccount)
        XCTAssertTrue(TranscriptRow(before, revision: 0).canRetry)
        try moveOn()
        let after = try XCTUnwrap(messages.message("unsent"))
        XCTAssertEqual(after.pastAccount, "old")
        XCTAssertFalse(TranscriptRow(after, revision: 0).canRetry)
    }

    /// A recording that goes to nobody does not ask to be sent again. Mutation: always the arrow.
    func testARecordingThatCannotGoOffersNoArrow() {
        XCTAssertEqual(VoiceMessageBubbleView.failedSymbol(canRetry: true), "arrow.clockwise")
        XCTAssertNotEqual(VoiceMessageBubbleView.failedSymbol(canRetry: false), "arrow.clockwise")
    }

    /// An answer goes to the chat's peer with the quoted words: the past account's words are not
    /// quoted to the new one. Reading, copying, forwarding and deleting stay.
    /// Mutation: pass any of the five through.
    func testAPastAccountsMessageIsNotAnswered() {
        func bubble(_ pastAccount: String?, copiedFrom: String? = nil) -> MessageBubble {
            var said = record("m", peer: "old", at: 1, mine: false, status: .delivered)
            said.pastAccount = pastAccount
            said.copiedFrom = copiedFrom
            return MessageBubble(
                message: TranscriptRow(said, revision: 0), showsStatusLine: true,
                onRetry: { _ in }, onReply: { _ in }, onDelete: { _ in },
                onEdit: { _ in }, onReplyWithQuote: { _, _ in }, onReact: { _, _ in }, onForward: { _ in }
            )
        }
        let past = bubble("old"), own = bubble(nil)
        XCTAssertNil(past.onRetry)
        XCTAssertNil(past.onReply)
        XCTAssertNil(past.onEdit)
        XCTAssertNil(past.onReplyWithQuote)
        XCTAssertNil(past.onReact)
        let copy = bubble(nil, copiedFrom: "contact")
        XCTAssertNil(copy.onReply, "nobody but the contact has a copy they handed over")
        XCTAssertNil(copy.onRetry)
        XCTAssertNotNil(copy.onDelete)
        XCTAssertNotNil(past.onDelete)
        XCTAssertNotNil(past.onForward)
        XCTAssertNotNil(own.onRetry)
        XCTAssertNotNil(own.onReply)
        XCTAssertNotNil(own.onEdit)
        XCTAssertNotNil(own.onReplyWithQuote)
        XCTAssertNotNil(own.onReact)
    }
}
