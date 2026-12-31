//
//  MessageSearchTests.swift
//  ConstructMessengerTests
//
//  Search over messages (todo 454): in one chat, over all of them, and by a photo's caption.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class MessageSearchTests: XCTestCase {

    private var session: LocalStoreSession!
    private var messages: LocalStoreMessageStore!
    private var chats: LocalStoreChatStore!
    private var chatA = "", chatB = ""

    override func setUp() async throws {
        session = .inMemoryForTesting()
        messages = LocalStoreMessageStore(session: session)
        chats = LocalStoreChatStore(session: session)
        let contacts = LocalStoreContactStore(session: session)
        try contacts.insert(.new(id: "a", isContact: true, addedAt: nil))
        try contacts.insert(.new(id: "b", isContact: true, addedAt: nil))
        chatA = try chats.openChat(withPeer: "a").chat.id
        chatB = try chats.openChat(withPeer: "b").chat.id
    }

    override func tearDown() async throws {
        session = nil
        messages = nil
        chats = nil
    }

    private func caption(_ text: String) -> Data {
        var item = Shared_Proto_Messaging_V1_MediaMessage()
        item.mediaID = "m1"
        item.mimeType = "image/jpeg"
        var album = Shared_Proto_Messaging_V1_MediaAlbumMessage()
        album.items = [item]
        album.caption = text
        return LocalMessagePayload.encodeMediaAlbum(album)
    }

    private func add(_ id: String, _ chat: String, _ n: Int, _ body: Data, words: String?) throws {
        try messages.insert(MessageRecord(
            id: id, chatId: chat, fromUserId: "a", toUserId: "me", isSentByMe: false,
            timestamp: Date(timeIntervalSince1970: TimeInterval(n)), orderKey: String(format: "k%05d", n),
            body: body, contentType: .regular, deliveryStatus: .delivered, retryCount: 0, suiteId: 4,
            isEdited: false, editedAt: nil, replyToMessageId: nil, replyQuote: nil, transcript: nil,
            transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), searchText: words)
    }

    private func say(_ id: String, _ chat: String, _ n: Int, _ text: String) throws {
        try add(id, chat, n, LocalMessagePayload.encodeText(text), words: text)
    }

    /// Newest first, a step at a time, not past either end.
    func testTheMatchesOfAChatAreSteppedThrough() async throws {
        try say("m1", chatA, 1, "the Harbour at noon")
        try say("m2", chatA, 2, "nothing")
        try say("m3", chatA, 3, "back at the harbour")
        try say("m4", chatB, 4, "another harbour")
        let search = TranscriptSearch()
        XCTAssertNil(search.status)
        await search.look(for: " harbour ", inChat: chatA, store: messages)
        XCTAssertEqual(search.hits, ["m3", "m1"])
        XCTAssertEqual(search.current, "m3")
        XCTAssertFalse(search.canGoNewer)
        search.newer()
        XCTAssertEqual(search.current, "m3")
        search.older()
        XCTAssertEqual(search.current, "m1")
        XCTAssertFalse(search.canGoOlder)
        search.older()
        XCTAssertEqual(search.current, "m1")
        await search.look(for: "zeppelin", inChat: chatA, store: messages)
        XCTAssertNil(search.current)
        XCTAssertEqual(search.status, NSLocalizedString("chat_search_none", comment: ""))
        await search.look(for: "", inChat: chatA, store: messages)
        XCTAssertNil(search.answered)
    }

    /// The next letter cancels the question before it: its late answer must not replace the new one.
    func testACancelledQuestionAnswersNothing() async throws {
        try say("m1", chatA, 1, "harbour")
        let search = TranscriptSearch()
        let store = messages!, chat = chatA
        let typed = Task { await search.look(for: "har", inChat: chat, store: store) }
        typed.cancel()
        await typed.value
        XCTAssertNil(search.answered)
    }

    func testEveryChatIsSearchedAndNamesItsPerson() async throws {
        try say("m1", chatA, 1, "the harbour at noon")
        try say("m2", chatB, 2, "Harbour lights")
        let search = MessageSearch()
        await search.look(for: "harbour", messages: messages, chats: chats)
        XCTAssertEqual(search.matches.map(\.id), ["m2", "m1"])
        XCTAssertEqual(search.matches.map(\.peerId), ["b", "a"])
        XCTAssertEqual(search.matches.first?.excerpt, "Harbour lights")
        XCTAssertEqual(search.answered, "harbour")
        await search.look(for: " ", messages: messages, chats: chats)
        XCTAssertTrue(search.matches.isEmpty)
    }

    /// The row has two lines, and the match has to be on them.
    func testAnExcerptStartsNearTheMatch() {
        let long = "It rained all morning and we stayed in.\nThen we walked to the harbour, and it cleared"
        let text = MessageSearch.excerpt(of: long, around: "HARBOUR")
        XCTAssertEqual(text, "…Then we walked to the harbour, and it cleared")
        XCTAssertEqual(MessageSearch.excerpt(of: "to the harbour", around: "harbour"), "to the harbour")
        XCTAssertEqual(MessageSearch.excerpt(of: "no such word", around: "harbour"), "no such word")
    }

    /// Every place, whatever the case, and nothing for an empty question (it would never end).
    func testTheWordsAreMarkedWhereTheyStand() {
        let text = AttributedString("Да, да и ДА")
        let found = TranscriptHighlight(query: "да").ranges(in: text).map { String(text[$0].characters) }
        XCTAssertEqual(found, ["Да", "да", "ДА"])
        XCTAssertTrue(TranscriptHighlight(query: "").ranges(in: text).isEmpty)
        XCTAssertTrue(TranscriptHighlight(query: "нет").ranges(in: text).isEmpty)
    }

    /// The list of chats leaves its own preview out where the messages found are listed below it.
    func testAChatIsNotFoundTwiceByItsLastMessage() throws {
        try chats.setPreview(chatA, text: "to the harbour", time: Date(timeIntervalSince1970: 1))
        let chat = try XCTUnwrap(try chats.chat(chatA))
        XCTAssertTrue(ChatsLive.matches(chat, query: "harbour"))
        XCTAssertFalse(ChatsLive.matches(chat, query: "harbour", inPreview: false))
    }

    // MARK: - Captions

    func testAMessageIsFoundByItsWordsAlone() {
        XCTAssertEqual(LocalMessagePayload.decode(caption("sunset")).searchText, "sunset")
        XCTAssertNil(LocalMessagePayload.decode(caption("")).searchText)
        XCTAssertEqual(LocalMessagePayload.decode(LocalMessagePayload.encodeText("hello")).searchText, "hello")
    }

    /// Captions an older build stored are indexed once; the message is not touched otherwise.
    func testOldCaptionsAreIndexedOnce() throws {
        let body = caption("sunset over Sevan")
        try add("photo", chatA, 1, body, words: nil)
        try add("bare", chatA, 2, caption(""), words: nil)
        try say("text", chatA, 3, "good morning")
        let keyValue = LocalStoreKeyValueStore(session: session)
        XCTAssertTrue(try messages.search("sevan", limit: 5).isEmpty)
        XCTAssertEqual(try CaptionIndexUpgrade.runIfDue(messages: messages, keyValue: keyValue), 1)
        XCTAssertEqual(try messages.search("sevan", limit: 5).map(\.messageId), ["photo"])
        XCTAssertEqual(try messages.message("photo")?.body, body)
        XCTAssertEqual(try messages.message("photo")?.isEdited, false)
        XCTAssertNil(try CaptionIndexUpgrade.runIfDue(messages: messages, keyValue: keyValue))
        // The end date in `CaptionIndexUpgrade`.
        XCTAssertLessThan(
            Date(), ISO8601DateFormatter().date(from: "2027-06-23T00:00:00Z")!,
            "six months have passed: remove CaptionIndexUpgrade"
        )
    }
}
